import Foundation
import SwiftData
import WebKit

/// Syncs a user's Substack newsletter subscriptions from their signed-in WKWebView session
/// (`WKWebsiteDataStore.default()`) directly into Montaigne's SwiftData `Publication` list.
@MainActor
final class SubstackSyncService: ObservableObject {
    static let shared = SubstackSyncService()

    @Published var isSyncing = false
    @Published var progressMessage: String = ""
    @Published var debugSummary: String = ""
    @Published var lastSyncedAt: Date?

    nonisolated static let signInURL = URL(string: "https://substack.com/sign-in?redirect=%2Fhome")!
    nonisolated static let homeURL = URL(string: "https://substack.com/home")!

    struct SubstackSyncResult {
        var totalFound: Int = 0
        var added: Int = 0
        var alreadyPresent: Int = 0
        var requiresSignIn: Bool = false
    }

    private struct ScrapedSubstack: Decodable {
        let name: String
        let homeURL: String
        let feedURL: String
        let isPaid: Bool
        let accentHex: String?
        let logoURL: String?
    }

    private struct ScrapePayload: Decodable {
        let signedIn: Bool
        let publications: [ScrapedSubstack]
        let debug: String?
        let error: String?
    }

    /// Runs inside the user's authenticated substack.com WKWebView via `callAsyncJavaScript`.
    /// Uses relative same-origin fetches + a recursive JSON extractor so it handles Array,
    /// Dictionary/Map, and nested payload shapes across Substack's web APIs and `_preloads`.
    static let fetchSubscriptionsBodyJS = """
        const normalizeHex = (raw) => {
            if (!raw || typeof raw !== 'string') return null;
            const trimmed = raw.trim();
            return /^#[0-9a-fA-F]{6}$/.test(trimmed) ? trimmed : null;
        };

        const buildHomeURL = (pub) => {
            if (!pub || typeof pub !== 'object') return null;
            const base = (pub.base_url || pub.publication_url || '').trim();
            if (base.startsWith('http://') || base.startsWith('https://')) {
                return base.replace(/\\/+$/, '');
            }
            const custom = (pub.custom_domain || pub.domain || pub.hostname || '').trim();
            if (custom && pub.custom_domain_optional !== true) {
                const cleaned = custom.replace(/^https?:\\/\\//i, '').replace(/\\/+$/, '');
                if (cleaned.includes('.') && cleaned.toLowerCase() !== 'substack.com') {
                    return 'https://' + cleaned;
                }
            }
            const sub = (pub.subdomain || pub.publication_subdomain || '').trim();
            if (sub && /^[a-z0-9-]+$/i.test(sub)) {
                return 'https://' + sub.toLowerCase() + '.substack.com';
            }
            return null;
        };

        const byHost = new Map();
        const paidByPubId = new Map();

        const isPaidSubscription = (sub) => {
            if (!sub || typeof sub !== 'object') return false;
            const state = String(sub.membership_state || sub.status || sub.tier || sub.type || '').toLowerCase();
            return state.includes('paid') || state === 'subscribed' || Boolean(sub.is_founding) || Boolean(sub.is_paid);
        };

        const addPub = (pub, isPaidHint) => {
            const homeURL = buildHomeURL(pub);
            if (!homeURL) return;
            let host = '';
            try {
                host = new URL(homeURL).hostname.toLowerCase().replace(/^www\\./, '');
            } catch (_) {
                return;
            }
            if (!host || host === 'substack.com' || host === 'www.substack.com') return;

            const rawName = (pub.name || pub.title || pub.publication_name || pub.subdomain || host) + '';
            const name = rawName.trim();
            if (!name) return;

            const existing = byHost.get(host);
            const idKey = pub.id != null ? String(pub.id) : (pub.publication_id != null ? String(pub.publication_id) : null);
            const isPaid = Boolean(
                isPaidHint
                || (idKey && paidByPubId.get(idKey) === true)
                || (existing && existing.isPaid)
            );
            const accentHex = normalizeHex(pub.theme_var_background_pop || pub.accent_color || pub.primary_color)
                || (existing ? existing.accentHex : null);
            const rawLogo = (pub.logo_url || pub.apple_touch_icon_url || pub.cover_photo_url || '').trim();
            const logoURL = (rawLogo.startsWith('http://') || rawLogo.startsWith('https://'))
                ? rawLogo
                : (existing ? existing.logoURL : null);

            byHost.set(host, {
                name: name,
                homeURL: homeURL,
                feedURL: homeURL + '/feed',
                isPaid: isPaid,
                accentHex: accentHex,
                logoURL: logoURL
            });
        };

        const walkForPublications = (node, depth, seen) => {
            if (!node || typeof node !== 'object' || depth > 8 || seen.has(node)) return;
            seen.add(node);

            if (Array.isArray(node)) {
                for (const item of node) {
                    walkForPublications(item, depth + 1, seen);
                }
                return;
            }

            // Record paid status if this object looks like a subscription row
            const subPubId = node.publication_id || (node.publication && node.publication.id);
            if (subPubId != null && isPaidSubscription(node)) {
                paidByPubId.set(String(subPubId), true);
            }

            // If this object itself has publication fields (subdomain, custom_domain, or base_url)
            if ((typeof node.subdomain === 'string' && node.subdomain.length > 0)
                || (typeof node.custom_domain === 'string' && node.custom_domain.length > 0)
                || (typeof node.base_url === 'string' && node.base_url.startsWith('http'))) {
                // Skip user profile objects that happen to have unrelated URLs; require a publication-like field
                if (node.subdomain || node.custom_domain || node.name || node.copyright || node.hero_text || node.logo_url) {
                    addPub(node, isPaidSubscription(node));
                }
            }

            // Recurse into child properties (skip giant post body/comment arrays)
            const skipKeys = new Set(['posts', 'comments', 'body_html', 'truncated_body_text', 'reactions', 'feedItems']);
            for (const key of Object.keys(node)) {
                if (skipKeys.has(key)) continue;
                const val = node[key];
                if (val && typeof val === 'object') {
                    walkForPublications(val, depth + 1, seen);
                }
            }
        };

        let signedIn = false;
        let lastError = null;
        const debugNotes = [];

        const tryJSON = async (path) => {
            try {
                const resp = await fetch(path, {
                    credentials: 'include',
                    headers: { 'Accept': 'application/json' }
                });
                if (!resp.ok) {
                    debugNotes.push(path + ':' + resp.status);
                    return null;
                }
                const text = await resp.text();
                let json = null;
                try {
                    json = JSON.parse(text);
                } catch (_) {
                    debugNotes.push(path + ':nonjson');
                    return null;
                }
                const keys = Array.isArray(json)
                    ? ('arr:' + json.length)
                    : (json && typeof json === 'object'
                        ? Object.keys(json).slice(0, 8).map(k => {
                            const v = json[k];
                            return Array.isArray(v) ? (k + '[' + v.length + ']') : k;
                        }).join(',')
                        : typeof json);
                debugNotes.push(path + ':200{' + keys + '}');
                return json;
            } catch (err) {
                lastError = String(err);
                debugNotes.push(path + ':err');
                return null;
            }
        };

        // 1. Inspect window._preloads if present on the current page
        try {
            if (window._preloads) {
                if (window._preloads.user && (window._preloads.user.id || window._preloads.user.email)) {
                    signedIn = true;
                }
                for (const key of ['subscriptions', 'publications', 'userSubscriptions', 'follows', 'feeds']) {
                    if (window._preloads[key]) {
                        walkForPublications(window._preloads[key], 0, new Set());
                    }
                }
            }
        } catch (err) {
            lastError = String(err);
        }

        // 2. Query ALL Substack subscription & reader endpoints (merge everything instead of stopping early)
        const endpoints = [
            '/api/v1/subscriptions?limit=250',
            '/api/v1/subscriptions?tvOnly=false&limit=250',
            '/api/v1/reader/subscriptions',
            '/api/v1/reader/feeds'
        ];

        for (const endpoint of endpoints) {
            const json = await tryJSON(endpoint);
            if (!json) continue;
            signedIn = true;
            const before = byHost.size;
            walkForPublications(json, 0, new Set());

            // Follow cursor/offset pagination if the endpoint signals more pages
            let cursor = json.nextCursor || json.next_cursor || null;
            let hasMore = Boolean(json.more || json.hasMore || cursor);
            let offset = Array.isArray(json.subscriptions) ? json.subscriptions.length : (Array.isArray(json) ? json.length : 0);
            let page = 0;
            while (hasMore && page < 8) {
                page += 1;
                const sep = endpoint.includes('?') ? '&' : '?';
                const nextURL = cursor
                    ? (endpoint + sep + 'cursor=' + encodeURIComponent(cursor))
                    : (endpoint + sep + 'offset=' + offset);
                const nextJSON = await tryJSON(nextURL);
                if (!nextJSON) break;
                const prevSize = byHost.size;
                walkForPublications(nextJSON, 0, new Set());
                cursor = nextJSON.nextCursor || nextJSON.next_cursor || null;
                hasMore = Boolean((nextJSON.more || nextJSON.hasMore || cursor) && byHost.size > prevSize);
                const batchLen = Array.isArray(nextJSON.subscriptions) ? nextJSON.subscriptions.length : (Array.isArray(nextJSON) ? nextJSON.length : 0);
                if (batchLen === 0) break;
                offset += batchLen;
            }
            if (byHost.size > before) {
                debugNotes.push('+' + (byHost.size - before));
            }
        }

        // 3. Also check user profile & following endpoints
        const me = await tryJSON('/api/v1/user/self');
        if (me && (me.id || me.email || me.handle)) {
            signedIn = true;
            walkForPublications(me, 0, new Set());
            if (me.id) {
                const profilePaths = [
                    '/api/v1/user/' + me.id + '/public_profile',
                    '/api/v1/user/' + me.id + '/public_profile/self',
                    '/api/v1/user/' + me.id + '/following?limit=250',
                    '/api/v1/reader/following?limit=250'
                ];
                if (me.handle) {
                    profilePaths.push('/api/v1/user/' + me.id + '-' + encodeURIComponent(me.handle) + '/public_profile');
                }
                for (const p of profilePaths) {
                    const profile = await tryJSON(p);
                    if (profile) {
                        walkForPublications(profile, 0, new Set());
                    }
                }
            }
        }

        // 4. Also fetch /settings HTML and parse its embedded window._preloads JSON (the authoritative
        //    list shown on Substack's Subscriptions management page)
        try {
            const resp = await fetch('/settings', { credentials: 'include' });
            if (resp.ok) {
                const html = await resp.text();
                const match = html.match(/window\\._preloads\\s*=\\s*JSON\\.parse\\("([\\s\\S]*?)"\\)/);
                if (match && match[1]) {
                    const unescaped = JSON.parse('"' + match[1] + '"');
                    const preloads = JSON.parse(unescaped);
                    if (preloads && preloads.user && preloads.user.id) signedIn = true;
                    const targetedKeys = ['subscriptions', 'publications', 'userSubscriptions', 'follows', 'feeds'];
                    let matchedKey = false;
                    for (const k of targetedKeys) {
                        if (preloads && preloads[k]) {
                            matchedKey = true;
                            walkForPublications(preloads[k], 0, new Set());
                        }
                    }
                    if (!matchedKey && preloads) {
                        walkForPublications(preloads, 0, new Set());
                    }
                    debugNotes.push('/settings:total(' + byHost.size + ')');
                }
            }
        } catch (err) {
            lastError = String(err);
        }

        return JSON.stringify({
            signedIn: signedIn,
            publications: Array.from(byHost.values()),
            debug: debugNotes.join(' | '),
            error: lastError
        });
    """

    private static let paletteHexes: [String] = [
        "#D96A32",
        "#B85337",
        "#4C5E54",
        "#3D5A80",
        "#6B4E71",
        "#8C5A3C",
        "#4F5D3A",
        "#7A4E48"
    ]

    func syncSubscriptions(from webView: WKWebView, in context: ModelContext) async -> SubstackSyncResult {
        guard !isSyncing else { return SubstackSyncResult() }
        isSyncing = true
        progressMessage = "Checking Substack account…"
        defer { isSyncing = false }

        var result = SubstackSyncResult()

        // Ensure the WKWebView is on substack.com so same-origin fetch carries Substack cookies
        let currentHost = webView.url?.host?.lowercased() ?? ""
        if !currentHost.hasSuffix("substack.com") {
            progressMessage = "Please open substack.com and sign in first."
            result.requiresSignIn = true
            return result
        }

        do {
            let raw = try await webView.callAsyncJavaScript(
                Self.fetchSubscriptionsBodyJS,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )

            guard let jsonStr = raw as? String,
                  let data = jsonStr.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(ScrapePayload.self, from: data) else {
                progressMessage = "Could not read Substack subscriptions. Try refreshing the page and syncing again."
                return result
            }

            if !payload.signedIn && payload.publications.isEmpty {
                result.requiresSignIn = true
                progressMessage = "Finish signing into Substack below, then tap Sync Subscriptions."
                return result
            }

            debugSummary = payload.debug ?? ""
            result.totalFound = payload.publications.count
            guard !payload.publications.isEmpty else {
                let diag = (payload.debug ?? "").isEmpty ? "" : " (\(payload.debug!))"
                progressMessage = "Signed in, but no Substack subscriptions were found\(diag)."
                lastSyncedAt = Date()
                return result
            }

            let existingPubs = (try? context.fetch(FetchDescriptor<Publication>())) ?? []
            var existingByHost: [String: Publication] = [:]
            for p in existingPubs {
                if let h = Self.normalizedHost(from: p.homeURL) ?? Self.normalizedHost(from: p.feedURL) {
                    existingByHost[h] = p
                }
            }
            var nextSortOrder = (existingPubs.map(\.sortOrder).max() ?? 10) + 1

            var newlyAdded: [Publication] = []

            for (idx, item) in payload.publications.enumerated() {
                let host = Self.normalizedHost(from: item.homeURL) ?? Self.normalizedHost(from: item.feedURL)
                if let host, let existingPub = existingByHost[host] {
                    if (existingPub.logoImageURL?.isEmpty ?? true), let logo = item.logoURL, !logo.isEmpty {
                        existingPub.logoImageURL = logo
                    }
                    result.alreadyPresent += 1
                    continue
                }

                let accent = item.accentHex ?? Self.paletteHexes[idx % Self.paletteHexes.count]
                let pub = Publication(
                    name: item.name,
                    shortName: String(item.name.prefix(11)),
                    category: .substack,
                    feedURL: item.feedURL,
                    homeURL: item.homeURL,
                    loginURL: "https://substack.com/sign-in",
                    accentHex: accent,
                    iconSystemName: "envelope.open.fill",
                    logoImageURL: item.logoURL,
                    requiresSubscription: item.isPaid,
                    hasUnviewedIssue: true,
                    sortOrder: nextSortOrder
                )
                nextSortOrder += 1
                context.insert(pub)
                newlyAdded.append(pub)
                if let host {
                    existingByHost[host] = pub
                }
                result.added += 1
            }

            try? context.save()

            if !newlyAdded.isEmpty {
                for (index, pub) in newlyAdded.enumerated() {
                    progressMessage = "Added \(result.added) Substacks · Loading posts (\(index + 1)/\(newlyAdded.count))…"
                    await FeedService.shared.refresh(publication: pub, in: context)
                }
            }

            lastSyncedAt = Date()
            if result.added > 0 {
                let existingNote = result.alreadyPresent > 0 ? " (\(result.alreadyPresent) already in library)" : ""
                progressMessage = "Synced \(result.added) new Substack\(result.added == 1 ? "" : "s")\(existingNote)."
            } else {
                progressMessage = "All \(result.totalFound) Substack subscriptions are already in Montaigne."
            }
        } catch {
            progressMessage = "Substack sync failed: \(error.localizedDescription)"
        }

        return result
    }

    private static func normalizedHost(from urlString: String) -> String? {
        guard let url = URL(string: urlString), let host = url.host?.lowercased() else {
            return nil
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
