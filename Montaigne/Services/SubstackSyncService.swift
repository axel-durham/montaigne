import Foundation
import SwiftData
import WebKit

/// Syncs BOTH Substack publication newsletters AND individual Substack writers (`substack.com/@handle`)
/// you subscribe to or follow from your signed-in WKWebView session (`WKWebsiteDataStore.default()`),
/// pulling posts directly from Substack's authenticated Inbox, Following, and Profile feeds so
/// non-publication personal writers show up in Explore Stories alongside newsletters and magazines.
@MainActor
final class SubstackSyncService: ObservableObject {
    static let shared = SubstackSyncService()

    @Published var isSyncing = false
    @Published var progressMessage: String = ""
    @Published var debugSummary: String = ""
    @Published var lastSyncedAt: Date?

    nonisolated static let signInURL = URL(string: "https://substack.com/sign-in?redirect=%2Fhome")!
    nonisolated static let homeURL = URL(string: "https://substack.com/home")!

    private static let hasEverSignedInKey = "montaigne_substack_signed_in_v1"
    private var backgroundWebView: WKWebView?
    private var backgroundDelegate: BackgroundSyncDelegate?

    struct SubstackSyncResult {
        var totalFound: Int = 0
        var added: Int = 0
        var alreadyPresent: Int = 0
        var postsImported: Int = 0
        var requiresSignIn: Bool = false
    }

    private struct ScrapedSubstack: Decodable {
        let key: String
        let name: String
        let homeURL: String
        let feedURL: String
        let handle: String?
        let isPaid: Bool
        let accentHex: String?
        let logoURL: String?
    }

    private struct ScrapedInboxPost: Decodable {
        let pubKey: String
        let pubName: String
        let pubHomeURL: String
        let pubHandle: String?
        let pubLogoURL: String?
        let title: String
        let url: String
        let author: String
        let excerpt: String
        let coverImageURL: String?
        let publishedAtISO: String?
    }

    private struct ScrapePayload: Decodable {
        let signedIn: Bool
        let publications: [ScrapedSubstack]
        let inboxPosts: [ScrapedInboxPost]
        let debug: String?
        let error: String?
    }

    /// Runs inside the user's authenticated substack.com WKWebView via `callAsyncJavaScript`.
    /// Collects:
    /// 1. Subscribed Substack publications (`*.substack.com` & custom domains)
    /// 2. Individual Substack writers you subscribe to or follow (`substack.com/@handle`)
    /// 3. Recent posts from Substack's authenticated Inbox, Following feed, and personal profile feeds
    static let fetchSubscriptionsBodyJS = """
        const normalizeHex = (raw) => {
            if (!raw || typeof raw !== 'string') return null;
            const trimmed = raw.trim();
            return /^#[0-9a-fA-F]{6}$/.test(trimmed) ? trimmed : null;
        };

        const cleanHandle = (raw) => {
            if (!raw || typeof raw !== 'string') return null;
            const h = raw.trim().replace(/^@+/, '').toLowerCase();
            return /^[a-z0-9._-]{2,64}$/i.test(h) ? h : null;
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

        const byKey = new Map();
        const personalWriterUserIds = new Map(); // handle -> numeric user_id for profile feed lookup
        const paidByPubId = new Map();
        const inboxPostsByURL = new Map();
        let myUserId = null;
        let myHandle = null;

        const isPaidSubscription = (sub) => {
            if (!sub || typeof sub !== 'object') return false;
            const state = String(sub.membership_state || sub.status || sub.tier || sub.type || '').toLowerCase();
            return state.includes('paid') || state === 'subscribed' || Boolean(sub.is_founding) || Boolean(sub.is_paid);
        };

        const addPub = (pub, isPaidHint) => {
            const homeURL = buildHomeURL(pub);
            if (!homeURL) return null;
            let host = '';
            let pathname = '';
            try {
                const u = new URL(homeURL);
                host = u.hostname.toLowerCase().replace(/^www\\./, '');
                pathname = u.pathname || '';
            } catch (_) {
                return null;
            }

            if (host === 'substack.com') {
                const hm = pathname.match(/^\\/@([a-z0-9._-]+)/i);
                if (!hm) return null;
                return addPersonalWriter({
                    id: pub.user_id || pub.author_id || null,
                    handle: hm[1],
                    name: pub.name || pub.title || pub.publication_name || hm[1],
                    photo_url: pub.logo_url || pub.photo_url || pub.avatar_url
                }, isPaidHint);
            }
            if (!host) return null;

            const rawName = (pub.name || pub.title || pub.publication_name || pub.subdomain || host) + '';
            const name = rawName.trim();
            if (!name) return null;

            const key = 'host:' + host;
            const existing = byKey.get(key);
            const idKey = pub.id != null ? String(pub.id) : (pub.publication_id != null ? String(pub.publication_id) : null);
            const isPaid = Boolean(
                isPaidHint
                || (idKey && paidByPubId.get(idKey) === true)
                || (existing && existing.isPaid)
            );
            const accentHex = normalizeHex(pub.theme_var_background_pop || pub.accent_color || pub.primary_color)
                || (existing ? existing.accentHex : null);
            const rawLogo = (pub.logo_url || pub.apple_touch_icon_url || pub.cover_photo_url || pub.photo_url || '').trim();
            const logoURL = (rawLogo.startsWith('http://') || rawLogo.startsWith('https://'))
                ? rawLogo
                : (existing ? existing.logoURL : null);
            const handle = cleanHandle(pub.handle || pub.subdomain) || (existing ? existing.handle : null);

            const entry = {
                key: key,
                name: name,
                homeURL: homeURL,
                feedURL: homeURL + '/feed',
                handle: handle,
                isPaid: isPaid,
                accentHex: accentHex,
                logoURL: logoURL
            };
            byKey.set(key, entry);
            return entry;
        };

        const addPersonalWriter = (userObj, isPaidHint) => {
            if (!userObj || typeof userObj !== 'object') return null;
            const handle = cleanHandle(userObj.handle || userObj.username || userObj.slug);
            if (!handle) return null;
            if (myHandle && handle === myHandle) return null;
            const uid = userObj.user_id || (typeof userObj.body === 'string' ? null : userObj.id) || null;
            if (myUserId != null && uid != null && String(uid) === String(myUserId)) return null;

            if (uid != null && /^\\d+$/.test(String(uid)) && !personalWriterUserIds.has(handle)) {
                personalWriterUserIds.set(handle, String(uid));
            }

            const subdomainKey = 'host:' + handle + '.substack.com';
            if (byKey.has(subdomainKey)) {
                const ex = byKey.get(subdomainKey);
                if (!ex.handle) ex.handle = handle;
                const rawPhoto = (userObj.photo_url || userObj.avatar_url || '').trim();
                if (!ex.logoURL && rawPhoto.startsWith('http')) ex.logoURL = rawPhoto;
                return ex;
            }

            const name = String(userObj.name || userObj.display_name || ('@' + handle)).trim();
            if (!name) return null;

            const key = 'handle:' + handle;
            const existing = byKey.get(key);
            const rawPhoto = (userObj.photo_url || userObj.avatar_url || userObj.logo_url || '').trim();
            const logoURL = (rawPhoto.startsWith('http://') || rawPhoto.startsWith('https://'))
                ? rawPhoto
                : (existing ? existing.logoURL : null);

            const entry = {
                key: key,
                name: name,
                homeURL: 'https://substack.com/@' + handle,
                feedURL: 'https://' + handle + '.substack.com/feed',
                handle: handle,
                isPaid: Boolean(isPaidHint || (existing && existing.isPaid)),
                accentHex: existing ? existing.accentHex : null,
                logoURL: logoURL
            };
            byKey.set(key, entry);
            return entry;
        };

        const walkForPublications = (node, depth, seen, allowPersonalWriters) => {
            if (!node || typeof node !== 'object' || depth > 8 || seen.has(node)) return;
            seen.add(node);

            if (Array.isArray(node)) {
                for (const item of node) {
                    walkForPublications(item, depth + 1, seen, allowPersonalWriters);
                }
                return;
            }

            const subPubId = node.publication_id || (node.publication && node.publication.id);
            if (subPubId != null && isPaidSubscription(node)) {
                paidByPubId.set(String(subPubId), true);
            }

            let capturedAsPub = false;
            if ((typeof node.subdomain === 'string' && node.subdomain.length > 0)
                || (typeof node.custom_domain === 'string' && node.custom_domain.length > 0)
                || (typeof node.base_url === 'string' && node.base_url.startsWith('http'))) {
                if (node.subdomain || node.custom_domain || node.name || node.copyright || node.hero_text || node.logo_url) {
                    if (addPub(node, isPaidSubscription(node))) {
                        capturedAsPub = true;
                    }
                }
            }

            if (!capturedAsPub && allowPersonalWriters && typeof node.handle === 'string' && node.handle.length >= 2) {
                const looksLikeUser = Boolean(
                    node.photo_url || node.name || node.user_id || node.id
                    || node.is_subscribed || node.is_following || node.primaryPublication || node.primary_publication
                );
                if (looksLikeUser) {
                    const primaryPub = node.primaryPublication || node.primary_publication;
                    if (primaryPub && typeof primaryPub === 'object') {
                        const added = addPub(primaryPub, isPaidSubscription(node));
                        if (added) {
                            if (!added.logoURL && node.photo_url) added.logoURL = node.photo_url;
                            if (!added.handle) added.handle = cleanHandle(node.handle);
                        }
                    } else {
                        addPersonalWriter(node, isPaidSubscription(node));
                    }
                }
            }

            const skipKeys = new Set(['posts', 'comments', 'body_html', 'truncated_body_text', 'reactions', 'feedItems']);
            for (const key of Object.keys(node)) {
                if (skipKeys.has(key)) continue;
                const val = node[key];
                if (val && typeof val === 'object') {
                    const childAllowsWriters = allowPersonalWriters
                        || key === 'following'
                        || key === 'follows'
                        || key === 'subscriptions'
                        || key === 'userSubscriptions'
                        || key === 'users'
                        || key === 'profiles'
                        || key === 'publicationUsers';
                    walkForPublications(val, depth + 1, seen, childAllowsWriters);
                }
            }
        };

        const resolvePostURL = (postObj, pubObj, authorObj) => {
            const direct = (postObj.canonical_url || postObj.web_url || postObj.url || '').trim();
            if (direct.startsWith('http://') || direct.startsWith('https://')) return direct;
            if (postObj.slug) {
                const home = buildHomeURL(pubObj);
                if (home) return home + '/p/' + postObj.slug;
                const h = cleanHandle(authorObj && authorObj.handle);
                if (h) return 'https://substack.com/@' + h + '/p/' + postObj.slug;
            }
            if (postObj.id != null) {
                return 'https://substack.com/home/post/p-' + String(postObj.id);
            }
            return '';
        };

        const collectInboxPosts = (node, depth, seen, fallbackWriter) => {
            if (!node || typeof node !== 'object' || depth > 7 || seen.has(node)) return;
            seen.add(node);

            if (Array.isArray(node)) {
                for (const item of node) collectInboxPosts(item, depth + 1, seen, fallbackWriter);
                return;
            }

            const contextUsers = (node.context && Array.isArray(node.context.users)) ? node.context.users : [];
            const postObj = (node.post && typeof node.post === 'object') ? node.post : node;
            const postType = String(postObj.type || node.type || '').toLowerCase();
            const isNoteOrComment = postType === 'note' || postType === 'comment' || postType === 'restack';

            // 1. Standard or personal-profile longform post
            const title = (postObj.title || '').trim();
            const pubObj = node.publication || postObj.publication || (Array.isArray(node.publications) ? node.publications[0] : null);
            const bylines = Array.isArray(postObj.publishedBylines) ? postObj.publishedBylines : [];
            const firstAuthor = bylines[0] || node.user || postObj.user || contextUsers[0] || fallbackWriter || null;
            const canonicalURL = resolvePostURL(postObj, pubObj, firstAuthor);

            if (title.length >= 2 && canonicalURL.startsWith('http') && !isNoteOrComment) {
                if (!inboxPostsByURL.has(canonicalURL)) {
                    let resolvedPub = pubObj ? addPub(pubObj, false) : null;
                    if (!resolvedPub && firstAuthor && firstAuthor.handle) {
                        resolvedPub = addPersonalWriter(firstAuthor, false);
                    }
                    if (!resolvedPub && fallbackWriter) {
                        resolvedPub = fallbackWriter;
                    }
                    if (!resolvedPub) {
                        try {
                            const u = new URL(canonicalURL);
                            const h = u.hostname.toLowerCase().replace(/^www\\./, '');
                            if (h === 'substack.com') {
                                const m = u.pathname.match(/^\\/@([a-z0-9._-]+)/i);
                                if (m) {
                                    resolvedPub = addPersonalWriter({
                                        handle: m[1],
                                        name: (firstAuthor && firstAuthor.name) || m[1],
                                        photo_url: firstAuthor && firstAuthor.photo_url
                                    }, false);
                                }
                            } else {
                                resolvedPub = addPub({
                                    base_url: 'https://' + h,
                                    name: (pubObj && pubObj.name) || (firstAuthor && firstAuthor.name) || h
                                }, false);
                            }
                        } catch (_) {}
                    }

                    if (resolvedPub) {
                        const authorNames = bylines.map(b => b && b.name).filter(Boolean).join(', ');
                        const author = authorNames || (firstAuthor && firstAuthor.name) || resolvedPub.name;
                        const cover = (postObj.cover_image || postObj.social_title_image || (firstAuthor && firstAuthor.photo_url) || '').trim();
                        const excerpt = (postObj.subtitle || postObj.description || postObj.truncated_body_text || '').trim().slice(0, 220);
                        inboxPostsByURL.set(canonicalURL, {
                            pubKey: resolvedPub.key,
                            pubName: resolvedPub.name,
                            pubHomeURL: resolvedPub.homeURL,
                            pubHandle: resolvedPub.handle || null,
                            pubLogoURL: resolvedPub.logoURL || null,
                            title: title,
                            url: canonicalURL,
                            author: author,
                            excerpt: excerpt,
                            coverImageURL: cover.startsWith('http') ? cover : null,
                            publishedAtISO: postObj.post_date || postObj.published_at || node.date || null
                        });
                    }
                }
            }

            // 2. Substantial personal user posts/notes published directly from a user profile (when no `title`)
            const commentObj = (node.comment && typeof node.comment === 'object') ? node.comment : (isNoteOrComment ? node : null);
            if (commentObj && typeof commentObj.body === 'string') {
                const bodyText = commentObj.body.trim();
                const commentId = commentObj.id || node.id;
                const writerObj = (commentObj.handle ? commentObj : null)
                    || contextUsers[0]
                    || node.user
                    || commentObj.user
                    || fallbackWriter
                    || null;
                const writerHandle = cleanHandle(writerObj && writerObj.handle);
                // Capture personal user posts (avoid tiny 1-word replies)
                if (bodyText.length >= 25 && commentId != null && writerHandle) {
                    const noteURL = 'https://substack.com/@' + writerHandle + '/note/c-' + String(commentId);
                    if (!inboxPostsByURL.has(noteURL)) {
                        const resolvedWriter = addPersonalWriter(writerObj, false) || fallbackWriter;
                        if (resolvedWriter) {
                            const firstLine = bodyText.split(/\\r?\\n/).map(s => s.trim()).find(Boolean) || bodyText;
                            const noteTitle = firstLine.length > 96 ? (firstLine.slice(0, 95) + '…') : firstLine;
                            const attachImg = Array.isArray(commentObj.attachments)
                                ? (commentObj.attachments.find(a => a && (a.image || a.image2 || a.url)) || null)
                                : null;
                            const cover = (attachImg && (attachImg.image || attachImg.image2)) || resolvedWriter.logoURL || '';
                            inboxPostsByURL.set(noteURL, {
                                pubKey: resolvedWriter.key,
                                pubName: resolvedWriter.name,
                                pubHomeURL: resolvedWriter.homeURL,
                                pubHandle: resolvedWriter.handle || writerHandle,
                                pubLogoURL: resolvedWriter.logoURL || null,
                                title: noteTitle,
                                url: noteURL,
                                author: resolvedWriter.name,
                                excerpt: bodyText.slice(0, 220),
                                coverImageURL: (typeof cover === 'string' && cover.startsWith('http')) ? cover : null,
                                publishedAtISO: commentObj.date || node.date || null
                            });
                        }
                    }
                }
            }

            const skipKeys = new Set(['body_html', 'reactions', 'audio_items']);
            for (const key of Object.keys(node)) {
                if (skipKeys.has(key)) continue;
                const val = node[key];
                if (val && typeof val === 'object') {
                    collectInboxPosts(val, depth + 1, seen, fallbackWriter);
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
                    debugNotes.push(path.split('?')[0] + ':' + resp.status);
                    return null;
                }
                const text = await resp.text();
                let json = null;
                try {
                    json = JSON.parse(text);
                } catch (_) {
                    debugNotes.push(path.split('?')[0] + ':nonjson');
                    return null;
                }
                return json;
            } catch (err) {
                lastError = String(err);
                return null;
            }
        };

        // 0. Identify the signed-in user (try both known Substack self-profile endpoints)
        const me = (await tryJSON('/api/v1/user/profile/self')) || (await tryJSON('/api/v1/user/self'));
        if (me && (me.id || me.user_id || me.email || me.handle)) {
            signedIn = true;
            myUserId = me.id || me.user_id || null;
            myHandle = cleanHandle(me.handle);
        }

        // 1. Inspect window._preloads on the current page
        try {
            if (window._preloads) {
                if (window._preloads.user && (window._preloads.user.id || window._preloads.user.email)) {
                    signedIn = true;
                    if (!myUserId) myUserId = window._preloads.user.id;
                    if (!myHandle) myHandle = cleanHandle(window._preloads.user.handle);
                }
                for (const key of ['subscriptions', 'publications', 'userSubscriptions', 'follows', 'feeds']) {
                    if (window._preloads[key]) {
                        walkForPublications(window._preloads[key], 0, new Set(), true);
                    }
                }
                collectInboxPosts(window._preloads, 0, new Set(), null);
            }
        } catch (err) {
            lastError = String(err);
        }

        // 2. Query Substack subscription & reader endpoints
        const endpoints = [
            '/api/v1/subscriptions?limit=250',
            '/api/v1/reader/subscriptions',
            '/api/v1/reader/feeds'
        ];

        for (const endpoint of endpoints) {
            const json = await tryJSON(endpoint);
            if (!json) continue;
            signedIn = true;
            walkForPublications(json, 0, new Set(), true);
        }

        // 3. Query followed users / personal profiles
        if (myUserId) {
            const profilePaths = [
                '/api/v1/user/' + myUserId + '/following?limit=250',
                '/api/v1/reader/following?limit=250',
                '/api/v1/user/' + myUserId + '/public_profile/self'
            ];
            for (const p of profilePaths) {
                const data = await tryJSON(p);
                if (data) walkForPublications(data, 0, new Set(), true);
            }
        }

        // 4. Query ALL Inbox & Following feed endpoints (never break early so both newsletters & personal writers populate!)
        const feedEndpoints = [
            '/api/v1/inbox/top?limit=50',
            '/api/v1/inbox/top?inboxType=all&limit=50',
            '/api/v1/reader/posts?limit=50',
            '/api/v1/reader/feed?tab=following&type=base&limit=40',
            '/api/v1/reader/feed?tab=following&type=posts&limit=40',
            '/api/v1/reader/feed?tab=subscribed&type=base&limit=40',
            '/api/v1/reader/feed?tab=subscriptions&limit=40',
            '/api/v1/reader/feed?tab=following&limit=40'
        ];
        for (const ep of feedEndpoints) {
            const data = await tryJSON(ep);
            if (!data) continue;
            signedIn = true;
            collectInboxPosts(data, 0, new Set(), null);
        }

        // 5. For personal-profile writers (no publication subdomain) that we know a numeric user_id for,
        //    fetch their profile feed directly so their posts appear even if older than the top 40 global feed
        let profileFetches = 0;
        for (const [handle, uid] of personalWriterUserIds.entries()) {
            const entry = byKey.get('handle:' + handle);
            if (!entry) continue;
            if (profileFetches >= 12) break;
            profileFetches += 1;
            const pFeed = await tryJSON('/api/v1/reader/feed/profile/' + uid + '?limit=10');
            if (pFeed) {
                collectInboxPosts(pFeed, 0, new Set(), entry);
            }
        }

        // 6. Fallback: inspect /settings preloads for authoritative subscription list
        try {
            const resp = await fetch('/settings', { credentials: 'include' });
            if (resp.ok) {
                const html = await resp.text();
                const match = html.match(/window\\._preloads\\s*=\\s*JSON\\.parse\\("([\\s\\S]*?)"\\)/);
                if (match && match[1]) {
                    const unescaped = JSON.parse('"' + match[1] + '"');
                    const preloads = JSON.parse(unescaped);
                    if (preloads && preloads.user && preloads.user.id) signedIn = true;
                    for (const k of ['subscriptions', 'publications', 'userSubscriptions', 'follows', 'feeds']) {
                        if (preloads && preloads[k]) {
                            walkForPublications(preloads[k], 0, new Set(), true);
                        }
                    }
                }
            }
        } catch (err) {
            lastError = String(err);
        }

        debugNotes.push('pubs=' + byKey.size + ',posts=' + inboxPostsByURL.size + ',writers=' + personalWriterUserIds.size);

        return JSON.stringify({
            signedIn: signedIn,
            publications: Array.from(byKey.values()),
            inboxPosts: Array.from(inboxPostsByURL.values()),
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

    /// Quietly refreshes Substack subscriptions, followed personal writers, and inbox posts in a hidden
    /// WKWebView using the user's existing signed-in Substack cookies (called on Explore pull-to-refresh).
    func refreshInBackgroundIfSignedIn(in context: ModelContext) async {
        guard UserDefaults.standard.bool(forKey: Self.hasEverSignedInKey) else { return }
        guard !isSyncing, backgroundWebView == nil else { return }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .default()
            config.defaultWebpagePreferences.allowsContentJavaScript = true
            let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
            wv.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
            self.backgroundWebView = wv

            var resumed = false
            let finish: () -> Void = { [weak self] in
                guard !resumed else { return }
                resumed = true
                self?.backgroundWebView = nil
                self?.backgroundDelegate = nil
                continuation.resume()
            }

            let delegate = BackgroundSyncDelegate { [weak self] loadedWV in
                Task { @MainActor [weak self] in
                    guard let self else { finish(); return }
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    _ = await self.syncSubscriptions(from: loadedWV, in: context, refreshRSSForNewOnly: true)
                    finish()
                }
            }
            wv.navigationDelegate = delegate
            self.backgroundDelegate = delegate
            wv.load(URLRequest(url: Self.homeURL))

            // Safety timeout so pull-to-refresh never hangs
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 18_000_000_000)
                finish()
            }
        }
    }

    func syncSubscriptions(
        from webView: WKWebView,
        in context: ModelContext,
        refreshRSSForNewOnly: Bool = false
    ) async -> SubstackSyncResult {
        guard !isSyncing else { return SubstackSyncResult() }
        isSyncing = true
        progressMessage = "Checking Substack account…"
        defer { isSyncing = false }

        var result = SubstackSyncResult()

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

            if !payload.signedIn && payload.publications.isEmpty && payload.inboxPosts.isEmpty {
                result.requiresSignIn = true
                progressMessage = "Finish signing into Substack below, then tap Sync Subscriptions."
                return result
            }

            UserDefaults.standard.set(true, forKey: Self.hasEverSignedInKey)
            debugSummary = payload.debug ?? ""
            result.totalFound = payload.publications.count

            let existingPubs = (try? context.fetch(FetchDescriptor<Publication>())) ?? []
            var existingByKey: [String: Publication] = [:]
            for p in existingPubs {
                for key in Self.lookupKeys(for: p) {
                    existingByKey[key] = p
                }
            }
            var nextSortOrder = (existingPubs.map(\.sortOrder).max() ?? 10) + 1
            var newlyAdded: [Publication] = []

            for (idx, item) in payload.publications.enumerated() {
                let candidateKeys = Self.lookupKeys(homeURL: item.homeURL, feedURL: item.feedURL, handle: item.handle)
                if let existingPub = candidateKeys.compactMap({ existingByKey[$0] }).first {
                    if (existingPub.logoImageURL?.isEmpty ?? true), let logo = item.logoURL, !logo.isEmpty {
                        existingPub.logoImageURL = logo
                    }
                    if existingPub.substackHandle == nil, let h = item.handle, !h.isEmpty {
                        existingPub.substackHandle = h
                    }
                    for k in candidateKeys { existingByKey[k] = existingPub }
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
                    sortOrder: nextSortOrder,
                    substackHandle: item.handle
                )
                nextSortOrder += 1
                context.insert(pub)
                newlyAdded.append(pub)
                for k in candidateKeys { existingByKey[k] = pub }
                result.added += 1
            }

            // Ingest authenticated Inbox / Following / Profile posts directly onto their matching writer or publication
            let isoFormatter = ISO8601DateFormatter()
            isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let isoFallback = ISO8601DateFormatter()

            for post in payload.inboxPosts {
                let candidateKeys = Self.lookupKeys(homeURL: post.pubHomeURL, feedURL: "", handle: post.pubHandle)
                let targetPub: Publication
                if let matched = candidateKeys.compactMap({ existingByKey[$0] }).first {
                    targetPub = matched
                } else {
                    let accent = Self.paletteHexes[nextSortOrder % Self.paletteHexes.count]
                    let feedURL = post.pubHandle.map { "https://\($0).substack.com/feed" }
                        ?? (post.pubHomeURL.hasSuffix("/") ? "\(post.pubHomeURL)feed" : "\(post.pubHomeURL)/feed")
                    let created = Publication(
                        name: post.pubName,
                        shortName: String(post.pubName.prefix(11)),
                        category: .substack,
                        feedURL: feedURL,
                        homeURL: post.pubHomeURL,
                        loginURL: "https://substack.com/sign-in",
                        accentHex: accent,
                        iconSystemName: "person.fill",
                        logoImageURL: post.pubLogoURL,
                        requiresSubscription: false,
                        hasUnviewedIssue: true,
                        sortOrder: nextSortOrder,
                        substackHandle: post.pubHandle
                    )
                    nextSortOrder += 1
                    context.insert(created)
                    for k in candidateKeys { existingByKey[k] = created }
                    targetPub = created
                    result.added += 1
                }

                let pubDate: Date = {
                    guard let rawISO = post.publishedAtISO else { return Date() }
                    return isoFormatter.date(from: rawISO) ?? isoFallback.date(from: rawISO) ?? Date()
                }()

                let issueKey = "\(targetPub.id.uuidString)-substack-posts"
                let issue: IssuePlaylist
                if let existingIssue = targetPub.issues.first(where: { $0.issueKey == issueKey })
                    ?? targetPub.latestIssue {
                    issue = existingIssue
                } else {
                    let createdIssue = IssuePlaylist(
                        title: "\(targetPub.name) · Recent Posts",
                        subtitle: "Posts",
                        issueKey: issueKey,
                        publishedAt: pubDate,
                        coverImageURL: post.coverImageURL,
                        accentHex: targetPub.accentHex,
                        isSavedToLibrary: false,
                        publication: targetPub
                    )
                    context.insert(createdIssue)
                    targetPub.issues.append(createdIssue)
                    issue = createdIssue
                }

                if issue.articles.contains(where: { $0.url == post.url }) {
                    continue
                }

                let article = Article(
                    url: post.url,
                    title: FeedService.decodeHTMLEntities(post.title),
                    author: post.author,
                    publicationName: targetPub.name,
                    excerpt: FeedService.decodeHTMLEntities(post.excerpt),
                    coverImageURL: post.coverImageURL,
                    keyColorHex: targetPub.accentHex,
                    publishedAt: pubDate,
                    orderInIssue: 0,
                    estimatedMinutes: 6,
                    issue: issue
                )
                context.insert(article)
                issue.articles.append(article)
                if pubDate > issue.publishedAt { issue.publishedAt = pubDate }
                if issue.coverImageURL == nil, let cover = post.coverImageURL {
                    issue.coverImageURL = cover
                }
                issue.subtitle = "\(issue.articles.count) links"
                targetPub.hasUnviewedIssue = true
                result.postsImported += 1

                if let cover = post.coverImageURL {
                    Task {
                        let palette = await ColorExtractor.shared.palette(
                            forImageURL: cover,
                            fallbackHex: targetPub.accentHex
                        )
                        await MainActor.run {
                            article.keyColorHex = palette.primaryHex
                            article.secondaryColorHex = palette.secondaryHex
                        }
                    }
                }
            }

            try? context.save()

            if !newlyAdded.isEmpty && !refreshRSSForNewOnly {
                for (index, pub) in newlyAdded.enumerated() {
                    progressMessage = "Synced \(result.added) Substacks & writers · Loading feeds (\(index + 1)/\(newlyAdded.count))…"
                    await FeedService.shared.refresh(publication: pub, in: context)
                }
            }

            lastSyncedAt = Date()
            if result.added > 0 || result.postsImported > 0 {
                let postsNote = result.postsImported > 0 ? " and \(result.postsImported) posts" : ""
                progressMessage = "Synced \(result.added) new Substack\(result.added == 1 ? "" : "s")/writers\(postsNote)."
            } else if result.totalFound > 0 {
                progressMessage = "All \(result.totalFound) Substack newsletters & writers are up to date."
            } else {
                let diag = (payload.debug ?? "").isEmpty ? "" : " (\(payload.debug!))"
                progressMessage = "Signed in, but no Substack subscriptions were found\(diag)."
            }
        } catch {
            progressMessage = "Substack sync failed: \(error.localizedDescription)"
        }

        return result
    }

    private static func lookupKeys(for pub: Publication) -> [String] {
        lookupKeys(homeURL: pub.homeURL, feedURL: pub.feedURL, handle: pub.substackHandle)
    }

    private static func lookupKeys(homeURL: String, feedURL: String, handle: String?) -> [String] {
        var keys: [String] = []
        if let h = handle?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !h.isEmpty {
            keys.append("handle:\(h)")
            keys.append("host:\(h).substack.com")
        }
        for raw in [homeURL, feedURL] {
            guard let url = URL(string: raw), let rawHost = url.host?.lowercased() else { continue }
            let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
            if host == "substack.com" {
                let path = url.path
                if let range = path.range(of: #"^/@([a-z0-9._-]+)"#, options: [.regularExpression, .caseInsensitive]) {
                    let h = String(path[range]).dropFirst(2).lowercased()
                    keys.append("handle:\(h)")
                    keys.append("host:\(h).substack.com")
                }
            } else if !host.isEmpty {
                keys.append("host:\(host)")
            }
        }
        return keys
    }

    private final class BackgroundSyncDelegate: NSObject, WKNavigationDelegate {
        let onFinish: (WKWebView) -> Void
        private var fired = false

        init(onFinish: @escaping (WKWebView) -> Void) {
            self.onFinish = onFinish
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !fired else { return }
            let host = webView.url?.host?.lowercased() ?? ""
            guard host.hasSuffix("substack.com") else { return }
            fired = true
            onFinish(webView)
        }
    }
}
