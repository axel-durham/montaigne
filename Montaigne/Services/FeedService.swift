import Foundation
import SwiftData

/// Parsed feed item extracted from RSS 2.0 or Atom XML feeds.
struct ParsedFeedItem: Sendable {
    var title: String
    var url: String
    var author: String
    var excerpt: String
    var fullHTML: String?
    var imageURL: String?
    var publishedAt: Date?
}

/// Fetches RSS/Atom feeds for Substacks, The Atlantic, NYT, and literary magazines,
/// grouping recent articles into issue-style playlists.
@MainActor
final class FeedService: ObservableObject {
    static let shared = FeedService()

    @Published var isRefreshing = false
    @Published var lastErrorMessage: String?

    func refreshAll(publications: [Publication], in context: ModelContext) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        lastErrorMessage = nil
        defer { isRefreshing = false }

        for publication in publications {
            await refresh(publication: publication, in: context)
        }
    }

    func refresh(publication: Publication, in context: ModelContext) async {
        if Self.isAsteriskPublication(publication) {
            let ok = await refreshAsterisk(publication: publication, maxIssues: 4, in: context)
            if ok { return }
        }
        if Self.isEmptySetPublication(publication) {
            let ok = await refreshEmptySet(publication: publication, in: context)
            if ok { return }
        }

        guard let url = URL(string: publication.feedURL) else { return }
        do {
            var request = URLRequest(url: url)
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 18

            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return
            }

            let parsedFeed = RSSFeedParser.parseFeed(data: data)
            // Use RSS channel logos for Substacks (square icons); newspapers often put wide 250x40 mastheads in RSS <image>
            if publication.category == .substack,
               let feedLogo = parsedFeed.logoURL, !feedLogo.isEmpty,
               (publication.logoImageURL?.isEmpty ?? true) {
                publication.logoImageURL = feedLogo
            }
            let items = parsedFeed.items
            guard !items.isEmpty else { return }

            let calendar = Calendar.current
            let now = Date()
            let issueDate = items.first?.publishedAt ?? now
            let comps = calendar.dateComponents([.year, .month], from: issueDate)
            let issueKey = "\(publication.id.uuidString)-\(comps.year ?? 2026)-\(comps.month ?? 1)"

            let issueTitle: String
            switch publication.category {
            case .substack:
                issueTitle = "\(publication.name) · Recent Posts"
            case .newspaper:
                issueTitle = "\(publication.name) · \(DateFormatters.monthYear.string(from: issueDate))"
            case .magazine, .literary:
                issueTitle = "\(publication.name) · \(DateFormatters.monthYear.string(from: issueDate)) Issue"
            }

            let existingIssue = publication.issues.first { $0.issueKey == issueKey }
            let issue: IssuePlaylist
            if let existingIssue {
                issue = existingIssue
            } else {
                issue = IssuePlaylist(
                    title: issueTitle,
                    subtitle: "\(items.count) pieces",
                    issueKey: issueKey,
                    publishedAt: issueDate,
                    coverImageURL: items.compactMap(\.imageURL).first,
                    accentHex: publication.accentHex,
                    isSavedToLibrary: false,
                    publication: publication
                )
                context.insert(issue)
                publication.issues.append(issue)
                publication.hasUnviewedIssue = true
            }

            let existingURLs = Set(issue.articles.map(\.url))
            var addedAny = false

            for (index, item) in items.prefix(25).enumerated() {
                guard !item.url.isEmpty, !existingURLs.contains(item.url) else { continue }

                let plainText = item.fullHTML.map { Self.stripHTML($0) }
                let proseOnly = plainText.map { PDFInlineFigureMarker.stripMarkers(from: $0) }
                let wordCount = proseOnly?.split(whereSeparator: \.isWhitespace).count ?? 0
                let hasSubstantialBody = wordCount > 180
                let estimatedMinutes = max(3, min(45, wordCount > 0 ? wordCount / 220 : 8))

                let article = Article(
                    url: item.url,
                    title: item.title,
                    author: item.author,
                    publicationName: publication.name,
                    excerpt: item.excerpt,
                    coverImageURL: item.imageURL,
                    keyColorHex: publication.accentHex,
                    publishedAt: item.publishedAt,
                    orderInIssue: index,
                    estimatedMinutes: estimatedMinutes,
                    offlineState: hasSubstantialBody ? .downloaded : .notDownloaded,
                    cachedReaderHTML: hasSubstantialBody ? item.fullHTML : nil,
                    cachedPlainText: hasSubstantialBody ? plainText : nil,
                    issue: issue
                )
                if hasSubstantialBody {
                    article.downloadedAt = Date()
                }

                context.insert(article)
                issue.articles.append(article)
                addedAny = true

                if let cover = item.imageURL {
                    if issue.coverImageURL == nil {
                        issue.coverImageURL = cover
                    }
                    Task {
                        let palette = await ColorExtractor.shared.palette(
                            forImageURL: cover,
                            fallbackHex: publication.accentHex
                        )
                        await MainActor.run {
                            article.keyColorHex = palette.primaryHex
                            article.secondaryColorHex = palette.secondaryHex
                        }
                    }
                }
            }

            if addedAny {
                issue.subtitle = "\(issue.articles.count) pieces"
                publication.hasUnviewedIssue = true
            }
            publication.lastRefreshedAt = now
            try? context.save()
        } catch {
            lastErrorMessage = "Could not refresh \(publication.name): \(error.localizedDescription)"
        }
    }

    /// Normalizes a user-entered Substack handle or URL (e.g. "personalcanon", "@coreyrobin",
    /// "https://substack.com/@coreyrobin", "astralcodexten.substack.com", or custom domain)
    /// into a feed URL, home URL, display name, and optional personal handle.
    static func normalizeSubstackInput(_ raw: String) -> (name: String, homeURL: String, feedURL: String, handle: String?)? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        if cleaned.hasPrefix("@") {
            let slug = String(cleaned.dropFirst()).lowercased()
            guard !slug.isEmpty else { return nil }
            return (
                name: slug.capitalized,
                homeURL: "https://substack.com/@\(slug)",
                feedURL: "https://\(slug).substack.com/feed",
                handle: slug
            )
        }

        if !cleaned.contains(".") && !cleaned.contains("/") {
            let slug = cleaned.lowercased()
            return (
                name: slug.capitalized,
                homeURL: "https://\(slug).substack.com",
                feedURL: "https://\(slug).substack.com/feed",
                handle: slug
            )
        }

        if !cleaned.hasPrefix("http://") && !cleaned.hasPrefix("https://") {
            cleaned = "https://" + cleaned
        }

        guard let url = URL(string: cleaned), let rawHost = url.host?.lowercased() else { return nil }
        let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost

        // Handle personal Substack profile URLs like https://substack.com/@handle
        if host == "substack.com" {
            if let range = url.path.range(of: #"^/@([a-z0-9._-]+)"#, options: [.regularExpression, .caseInsensitive]) {
                let handle = String(url.path[range]).dropFirst(2).lowercased()
                return (
                    name: handle.capitalized,
                    homeURL: "https://substack.com/@\(handle)",
                    feedURL: "https://\(handle).substack.com/feed",
                    handle: handle
                )
            }
            return nil
        }

        let base = "https://\(rawHost)"
        let feed = cleaned.hasSuffix("/feed") ? cleaned : "\(base)/feed"
        let subdomainHandle = host.hasSuffix(".substack.com")
            ? host.replacingOccurrences(of: ".substack.com", with: "")
            : nil
        let displayName = host
            .replacingOccurrences(of: ".substack.com", with: "")
            .replacingOccurrences(of: ".com", with: "")
            .capitalized
        return (name: displayName, homeURL: base, feedURL: feed, handle: subdomainHandle)
    }

    struct LinkMetadata: Sendable {
        var title: String?
        var author: String?
        var siteName: String?
        var imageURL: String?
        var excerpt: String?
    }

    /// Lightweight OpenGraph / HTML `<head>` metadata fetcher for any saved Link
    /// (magazines, Substack posts, or longform web essays).
    static func fetchLinkMetadata(for rawURL: String) async -> LinkMetadata? {
        guard let url = URL(string: rawURL), url.host != nil else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")

        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }

        let headChunk = String(data: data.prefix(96_000), encoding: .utf8)
            ?? String(data: data.prefix(96_000), encoding: .isoLatin1)
            ?? ""
        guard !headChunk.isEmpty else { return nil }

        func metaContent(for names: [String]) -> String? {
            for name in names {
                let escaped = NSRegularExpression.escapedPattern(for: name)
                let patterns = [
                    #"<meta[^>]+(?:property|name)=["']"# + escaped + #"["'][^>]+content=["']([^"']+)["']"#,
                    #"<meta[^>]+content=["']([^"']+)["'][^>]+(?:property|name)=["']"# + escaped + #"["']"#
                ]
                for pat in patterns {
                    if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
                       let m = regex.firstMatch(in: headChunk, range: NSRange(headChunk.startIndex..., in: headChunk)),
                       let r = Range(m.range(at: 1), in: headChunk) {
                        let val = decodeHTMLEntities(String(headChunk[r])).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !val.isEmpty { return val }
                    }
                }
            }
            return nil
        }

        var title = metaContent(for: ["og:title", "twitter:title"])
        if title == nil,
           let regex = try? NSRegularExpression(pattern: #"<title[^>]*>([\s\S]*?)</title>"#, options: [.caseInsensitive]),
           let m = regex.firstMatch(in: headChunk, range: NSRange(headChunk.startIndex..., in: headChunk)),
           let r = Range(m.range(at: 1), in: headChunk) {
            let t = decodeHTMLEntities(String(headChunk[r])).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { title = t }
        }

        let author = metaContent(for: ["author", "article:author", "parsely-author", "twitter:creator"])
        let siteName = metaContent(for: ["og:site_name"])
        let imageURL = metaContent(for: ["og:image", "twitter:image"])
        let excerpt = metaContent(for: ["og:description", "description"])

        return LinkMetadata(
            title: title,
            author: author,
            siteName: siteName,
            imageURL: imageURL,
            excerpt: excerpt
        )
    }

    nonisolated static func stripHTML(_ html: String) -> String {
        var text = html
            .replacingOccurrences(of: "(?i)<script[\\s\\S]*?</script>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<style[\\s\\S]*?</style>", with: "", options: .regularExpression)

        // 1. Recover Substack @mention names embedded in empty MentionToDOM spans:
        //    <span ... data-attrs="{&quot;name&quot;:&quot;Wendy&quot;,...}" data-component-name="MentionToDOM"></span>
        if text.contains("MentionToDOM"),
           let mentionRegex = try? NSRegularExpression(
               pattern: #"<span[^>]*data-attrs="([^"]*)"[^>]*data-component-name="MentionToDOM"[^>]*>\s*</span>"#,
               options: [.caseInsensitive]
           ) {
            let ns = text as NSString
            let matches = mentionRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: text),
                      let attrsRange = Range(match.range(at: 1), in: text) else { continue }
                let decodedAttrs = decodeHTMLEntities(String(text[attrsRange]))
                if let data = decodedAttrs.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let name = obj["name"] as? String, !name.isEmpty {
                    text.replaceSubrange(fullRange, with: name)
                }
            }
        }

        // 2. Convert HTML <figure> blocks with <img> + optional <figcaption> into clean inline figure markers
        if text.localizedCaseInsensitiveContains("<figure"),
           let figRegex = try? NSRegularExpression(
               pattern: #"(?i)<figure\b[^>]*>([\s\S]*?)</figure>"#
           ) {
            let capRegex = try? NSRegularExpression(pattern: #"(?i)<figcaption\b[^>]*>([\s\S]*?)</figcaption>"#)
            let ns = text as NSString
            let matches = figRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: text),
                      let innerRange = Range(match.range(at: 1), in: text) else { continue }
                let inner = String(text[innerRange])
                let imgURL = Self.extractBestFigureImageURL(from: inner) ?? ""
                var caption = ""
                if let capRegex,
                   let cm = capRegex.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)),
                   let r = Range(cm.range(at: 1), in: inner) {
                    let rawCap = String(inner[r]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    caption = decodeHTMLEntities(rawCap)
                        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if imgURL.hasPrefix("http") {
                    let marker = "\n\n" + PDFInlineFigureMarker.encode(url: imgURL, caption: caption) + "\n\n"
                    text.replaceSubrange(fullRange, with: marker)
                } else {
                    text.replaceSubrange(fullRange, with: "\n\n")
                }
            }
        }

        // Remove any remaining standalone <figcaption> tags so photo captions never splice into body paragraphs
        text = text
            .replacingOccurrences(of: "(?i)<figcaption[\\s\\S]*?</figcaption>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</p>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</blockquote>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</h[1-6]>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "(?i)</li>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)

        text = decodeHTMLEntities(text)

        let paragraphs = text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return paragraphs.joined(separator: "\n\n")
    }

    /// Decodes decimal (`&#8217;`), hexadecimal (`&#x2019;`), and named (`&mdash;`, `&eacute;`, etc.)
    /// HTML entities, including double-encoded sequences like `&amp;#8217;`.
    nonisolated static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }

        let namedEntities: [String: String] = [
            "nbsp": " ", "ensp": " ", "emsp": " ", "thinsp": " ",
            "quot": "\"", "apos": "'", "lt": "<", "gt": ">", "amp": "&",
            "rsquo": "’", "lsquo": "‘", "ldquo": "“", "rdquo": "”",
            "sbquo": "‚", "bdquo": "„", "laquo": "«", "raquo": "»",
            "lsaquo": "‹", "rsaquo": "›", "prime": "′", "Prime": "″",
            "mdash": "—", "ndash": "–", "minus": "−", "hellip": "…",
            "bull": "•", "middot": "·", "deg": "°", "times": "×", "divide": "÷",
            "plusmn": "±", "copy": "©", "reg": "®", "trade": "™",
            "sect": "§", "para": "¶", "dagger": "†", "Dagger": "‡",
            "permil": "‰", "euro": "€", "pound": "£", "yen": "¥", "cent": "¢",
            "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓", "harr": "↔",
            "frac14": "¼", "frac12": "½", "frac34": "¾",
            "shy": "", "zwnj": "", "zwj": "", "lrm": "", "rlm": "",
            // Common accented Latin characters
            "agrave": "à", "aacute": "á", "acirc": "â", "atilde": "ã", "auml": "ä", "aring": "å", "aelig": "æ",
            "Agrave": "À", "Aacute": "Á", "Acirc": "Â", "Atilde": "Ã", "Auml": "Ä", "Aring": "Å", "AElig": "Æ",
            "ccedil": "ç", "Ccedil": "Ç",
            "egrave": "è", "eacute": "é", "ecirc": "ê", "euml": "ë",
            "Egrave": "È", "Eacute": "É", "Ecirc": "Ê", "Euml": "Ë",
            "igrave": "ì", "iacute": "í", "icirc": "î", "iuml": "ï",
            "Igrave": "Ì", "Iacute": "Í", "Icirc": "Î", "Iuml": "Ï",
            "ntilde": "ñ", "Ntilde": "Ñ",
            "ograve": "ò", "oacute": "ó", "ocirc": "ô", "otilde": "õ", "ouml": "ö", "oslash": "ø", "oelig": "œ",
            "Ograve": "Ò", "Oacute": "Ó", "Ocirc": "Ô", "Otilde": "Õ", "Ouml": "Ö", "Oslash": "Ø", "OElig": "Œ",
            "ugrave": "ù", "uacute": "ú", "ucirc": "û", "uuml": "ü",
            "Ugrave": "Ù", "Uacute": "Ú", "Ucirc": "Û", "Uuml": "Ü",
            "yacute": "ý", "yuml": "ÿ", "Yacute": "Ý", "szlig": "ß",
            "iexcl": "¡", "iquest": "¿"
        ]

        guard let regex = try? NSRegularExpression(pattern: #"&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z][a-zA-Z0-9]+);"#) else {
            return input
        }

        func decodeOnce(_ str: String) -> String {
            let ns = str as NSString
            let matches = regex.matches(in: str, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return str }

            var output = ""
            output.reserveCapacity(str.count)
            var lastLocation = 0

            for match in matches {
                if match.range.location > lastLocation {
                    output += ns.substring(with: NSRange(location: lastLocation, length: match.range.location - lastLocation))
                }
                let token = ns.substring(with: match.range(at: 1))
                var decoded: String?
                if token.hasPrefix("#x") || token.hasPrefix("#X") {
                    if let value = UInt32(token.dropFirst(2), radix: 16), let scalar = UnicodeScalar(value) {
                        decoded = String(scalar)
                    }
                } else if token.hasPrefix("#") {
                    if let value = UInt32(token.dropFirst(1), radix: 10), let scalar = UnicodeScalar(value) {
                        decoded = String(scalar)
                    }
                } else {
                    decoded = namedEntities[token] ?? namedEntities[token.lowercased()]
                }

                output += decoded ?? ns.substring(with: match.range)
                lastLocation = match.range.location + match.range.length
            }

            if lastLocation < ns.length {
                output += ns.substring(from: lastLocation)
            }
            return output
        }

        // Run up to 2 passes so double-encoded entities like &amp;#8217; decode cleanly
        let firstPass = decodeOnce(input)
        let secondPass = firstPass.contains("&") ? decodeOnce(firstPass) : firstPass
        return secondPass.replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    // MARK: - Asterisk Magazine Native Issue & Full-Text Support (Free Online)

    struct ExtractedWebArticle: Sendable {
        var plainText: String
        var html: String
        var author: String
        var imageURL: String?
        var estimatedMinutes: Int
        var issueLabel: String? = nil
    }

    private struct AsteriskIssuePayload: Sendable {
        struct Piece: Sendable {
            var title: String
            var url: String
            var author: String
            var excerpt: String
            var imageURL: String?
            var publishedAt: Date?
        }

        var issueNumber: String
        var headline: String
        var publishedAt: Date
        var coverImageURL: String?
        var pieces: [Piece]
    }

    static func isAsteriskPublication(_ publication: Publication) -> Bool {
        publication.homeURL.lowercased().contains("asteriskmag.com")
            || publication.feedURL.lowercased().contains("asteriskmag.com")
    }

    nonisolated static func isAsteriskArticleURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(),
              host == "asteriskmag.com" || host == "www.asteriskmag.com" else {
            return false
        }
        let comps = url.pathComponents.filter { $0 != "/" }
        return comps.count >= 3 && comps[0] == "issues"
    }

    /// Loads the complete Asterisk Magazine archive (Issues 1 through latest) on demand.
    func loadAllAsteriskBackIssues(for publication: Publication, in context: ModelContext) async {
        guard Self.isAsteriskPublication(publication) else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        _ = await refreshAsterisk(publication: publication, maxIssues: 40, in: context)
    }

    @discardableResult
    private func refreshAsterisk(
        publication: Publication,
        maxIssues: Int,
        in context: ModelContext
    ) async -> Bool {
        guard let indexURL = URL(string: "https://asteriskmag.com/issues") else { return false }

        do {
            var req = URLRequest(url: indexURL)
            req.timeoutInterval = 15
            req.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent"
            )
            let (indexData, indexResp) = try await URLSession.shared.data(for: req)
            guard let http = indexResp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let indexHTML = String(data: indexData, encoding: .utf8) else {
                return false
            }

            let issueURLs = Self.extractAsteriskIssueURLs(from: indexHTML, limit: maxIssues)
            guard !issueURLs.isEmpty else { return false }

            let payloads: [AsteriskIssuePayload] = await withTaskGroup(of: (Int, AsteriskIssuePayload?).self) { group in
                for (idx, issueURL) in issueURLs.enumerated() {
                    group.addTask {
                        let parsed = await Self.fetchAsteriskIssuePage(urlString: issueURL)
                        return (idx, parsed)
                    }
                }
                var results: [(Int, AsteriskIssuePayload)] = []
                for await (idx, payload) in group {
                    if let payload { results.append((idx, payload)) }
                }
                return results.sorted { $0.0 < $1.0 }.map(\.1)
            }

            guard !payloads.isEmpty else { return false }

            // Ensure Asterisk has its crisp mark logo and free status
            if publication.logoImageURL?.isEmpty ?? true {
                publication.logoImageURL = "https://asteriskmag.com/assets/favicon/apple-touch-icon.png"
            }
            publication.requiresSubscription = false
            publication.loginURL = nil

            let now = Date()
            var addedFreshContent = false

            for (payloadIdx, payload) in payloads.enumerated() {
                let issueKey = "\(publication.id.uuidString)-asterisk-issue-\(payload.issueNumber)"
                let issueTitle = "\(publication.name) · \(payload.headline)"

                let issue: IssuePlaylist
                if let existing = publication.issues.first(where: { $0.issueKey == issueKey }) {
                    issue = existing
                    if issue.title != issueTitle { issue.title = issueTitle }
                    if (issue.coverImageURL?.isEmpty ?? true), let cover = payload.coverImageURL {
                        issue.coverImageURL = cover
                    }
                } else {
                    issue = IssuePlaylist(
                        title: issueTitle,
                        subtitle: "\(payload.pieces.count) pieces",
                        issueKey: issueKey,
                        publishedAt: payload.publishedAt,
                        coverImageURL: payload.coverImageURL ?? payload.pieces.compactMap(\.imageURL).first,
                        accentHex: publication.accentHex,
                        isSavedToLibrary: false,
                        publication: publication
                    )
                    context.insert(issue)
                    publication.issues.append(issue)
                    if payloadIdx == 0 {
                        addedFreshContent = true
                    }

                    if let cover = issue.coverImageURL {
                        Task {
                            let palette = await ColorExtractor.shared.palette(
                                forImageURL: cover,
                                fallbackHex: publication.accentHex
                            )
                            await MainActor.run {
                                issue.accentHex = palette.primaryHex
                            }
                        }
                    }
                }

                let existingByURL = Dictionary(uniqueKeysWithValues: issue.articles.map { ($0.url, $0) })
                var addedInThisIssue = false

                for (index, piece) in payload.pieces.enumerated() {
                    if let existingArticle = existingByURL[piece.url] {
                        existingArticle.orderInIssue = index
                        if (existingArticle.coverImageURL?.isEmpty ?? true), let img = piece.imageURL {
                            existingArticle.coverImageURL = img
                        }
                        if existingArticle.author.isEmpty && !piece.author.isEmpty {
                            existingArticle.author = piece.author
                        }
                        continue
                    }

                    let article = Article(
                        url: piece.url,
                        title: piece.title,
                        author: piece.author,
                        publicationName: publication.name,
                        excerpt: piece.excerpt,
                        coverImageURL: piece.imageURL ?? payload.coverImageURL,
                        keyColorHex: publication.accentHex,
                        publishedAt: piece.publishedAt ?? payload.publishedAt,
                        orderInIssue: index,
                        estimatedMinutes: 12,
                        offlineState: .notDownloaded,
                        issue: issue
                    )
                    context.insert(article)
                    issue.articles.append(article)
                    addedInThisIssue = true

                    if let cover = article.coverImageURL {
                        Task {
                            let palette = await ColorExtractor.shared.palette(
                                forImageURL: cover,
                                fallbackHex: publication.accentHex
                            )
                            await MainActor.run {
                                article.keyColorHex = palette.primaryHex
                                article.secondaryColorHex = palette.secondaryHex
                            }
                        }
                    }
                }

                issue.subtitle = "\(issue.articles.count) pieces"
                if addedInThisIssue && payloadIdx == 0 {
                    addedFreshContent = true
                }
            }

            if addedFreshContent {
                publication.hasUnviewedIssue = true
            }
            publication.lastRefreshedAt = now
            try? context.save()
            return true
        } catch {
            lastErrorMessage = "Could not refresh \(publication.name): \(error.localizedDescription)"
            return false
        }
    }

    nonisolated private static func extractAsteriskIssueURLs(from html: String, limit: Int) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"href=["'](https://asteriskmag\.com/issues/[0-9]+)["']"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var seen: Set<String> = []
        var urls: [String] = []
        for m in matches {
            let candidate = ns.substring(with: m.range(at: 1))
            if seen.insert(candidate).inserted {
                urls.append(candidate)
                if urls.count >= limit { break }
            }
        }
        return urls
    }

    nonisolated private static func fetchAsteriskIssuePage(urlString: String) async -> AsteriskIssuePayload? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }

        return parseAsteriskIssueJSONLD(from: html, fallbackURL: urlString)
    }

    nonisolated private static func parseAsteriskIssueJSONLD(
        from html: String,
        fallbackURL: String
    ) -> AsteriskIssuePayload? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<script[^>]*type=["']application/ld\+json["'][^>]*>([\s\S]*?)</script>"#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let ns = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: ns.length))

        let isoWithFrac = ISO8601DateFormatter()
        isoWithFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoBasic = ISO8601DateFormatter()
        isoBasic.formatOptions = [.withInternetDateTime]

        func parseISO(_ raw: String?) -> Date? {
            guard let raw, !raw.isEmpty else { return nil }
            return isoBasic.date(from: raw) ?? isoWithFrac.date(from: raw)
        }

        func extractAuthor(from raw: Any?) -> String {
            if let str = raw as? String {
                return decodeHTMLEntities(str).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let dict = raw as? [String: Any], let name = dict["name"] as? String {
                return decodeHTMLEntities(name).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let arr = raw as? [Any] {
                let names = arr.compactMap { elem -> String? in
                    if let s = elem as? String, !s.isEmpty { return s }
                    if let d = elem as? [String: Any], let n = d["name"] as? String, !n.isEmpty { return n }
                    return nil
                }
                return decodeHTMLEntities(names.joined(separator: ", ")).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return ""
        }

        for m in matches {
            let jsonRaw = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let jsonData = jsonRaw.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  (obj["@type"] as? String) == "PublicationIssue" else {
                continue
            }

            let issueNum = (obj["issueNumber"] as? String)
                ?? URL(string: fallbackURL)?.lastPathComponent
                ?? "0"
            let headline = decodeHTMLEntities((obj["headline"] as? String) ?? "Issue \(issueNum)")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let publishedAt = parseISO(obj["datePublished"] as? String) ?? Date()
            let coverImage = (obj["image"] as? String).flatMap { $0.hasPrefix("http") ? $0 : nil }

            let rawParts = (obj["hasPart"] as? [[String: Any]]) ?? []
            var pieces: [AsteriskIssuePayload.Piece] = []
            for part in rawParts {
                guard let partURL = part["url"] as? String, partURL.hasPrefix("http"),
                      let rawHeadline = part["headline"] as? String, !rawHeadline.isEmpty else {
                    continue
                }
                let title = decodeHTMLEntities(rawHeadline).trimmingCharacters(in: .whitespacesAndNewlines)
                let excerpt = decodeHTMLEntities((part["description"] as? String) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let img = (part["image"] as? String).flatMap { $0.hasPrefix("http") ? $0 : nil }
                let author = extractAuthor(from: part["author"])
                let date = parseISO(part["datePublished"] as? String) ?? publishedAt

                pieces.append(
                    AsteriskIssuePayload.Piece(
                        title: title,
                        url: partURL,
                        author: author,
                        excerpt: excerpt,
                        imageURL: img,
                        publishedAt: date
                    )
                )
            }

            guard !pieces.isEmpty else { continue }
            return AsteriskIssuePayload(
                issueNumber: issueNum,
                headline: headline,
                publishedAt: publishedAt,
                coverImageURL: coverImage,
                pieces: pieces
            )
        }
        return nil
    }

    /// Direct, fast static-HTML extractor for Asterisk Magazine's free online essays and interviews.
    /// Avoids WKWebView overhead, preserves high-res inline figures and footnotes, and excludes
    /// newsletter signups, footers, and related-reading links.
    nonisolated static func fetchAsteriskArticleContent(for urlString: String) async -> ExtractedWebArticle? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }

        // Extract og:image
        var ogImage: String?
        if let ogRegex = try? NSRegularExpression(
            pattern: #"<meta[^>]+property=["']og:image["'][^>]+content=["']([^"']+)["']"#,
            options: [.caseInsensitive]
        ),
           let m = ogRegex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let r = Range(m.range(at: 1), in: html) {
            let candidate = decodeHTMLEntities(String(html[r])).trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.hasPrefix("http") { ogImage = candidate }
        }

        // Extract author from <p class="authors ..."> if populated
        var author = ""
        if let authRegex = try? NSRegularExpression(
            pattern: #"<p[^>]+class=["'][^"']*\bauthors\b[^"']*["'][^>]*>([\s\S]*?)</p>"#,
            options: [.caseInsensitive]
        ),
           let m = authRegex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let r = Range(m.range(at: 1), in: html) {
            author = stripHTML(String(html[r])).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Isolate <section class="content"> ... </section>
        var contentSlice = ""
        if let startRange = html.range(of: #"<section[^>]+class=["'][^"']*\bcontent\b[^"']*["'][^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            let tail = html[startRange.upperBound...]
            if let endRange = tail.range(of: "</section>", options: [.caseInsensitive]) {
                contentSlice = String(tail[..<endRange.lowerBound])
            } else if let footerRange = tail.range(of: "<footer", options: [.caseInsensitive]) {
                contentSlice = String(tail[..<footerRange.lowerBound])
            } else {
                contentSlice = String(tail)
            }
        }
        guard !contentSlice.isEmpty else { return nil }

        // Separate footnotes container (if any) from main prose
        var mainHTML = contentSlice
        var footnotesHTML = ""
        if let notesStart = contentSlice.range(of: #"<div[^>]+class=["'][^"']*\bnotes-container\b[^"']*["'][^>]*>"#, options: [.regularExpression, .caseInsensitive]) {
            mainHTML = String(contentSlice[..<notesStart.lowerBound])
            footnotesHTML = String(contentSlice[notesStart.lowerBound...])
        }

        // Strip mid-article newsletter signup forms and inline <button> controls
        mainHTML = mainHTML
            .replacingOccurrences(of: #"(?i)<aside\b[\s\S]*?</aside>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<form\b[\s\S]*?</form>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<button\b[\s\S]*?</button>"#, with: "", options: .regularExpression)
            .replacingOccurrences(
                of: #"(?i)<sup[^>]*class=["'][^"']*footnote[^"']*["'][^>]*>\s*(?:<a[^>]*>)?\s*([0-9]+)\s*(?:</a>)?\s*</sup>"#,
                with: " [$1]",
                options: .regularExpression
            )

        var plainText = stripHTML(mainHTML)

        // Append cleaned footnotes under a Notes heading when present
        if !footnotesHTML.isEmpty,
           let liRegex = try? NSRegularExpression(
               pattern: #"(?i)<li\b[^>]*>([\s\S]*?)</li>"#
           ) {
            let ns = footnotesHTML as NSString
            let matches = liRegex.matches(in: footnotesHTML, range: NSRange(location: 0, length: ns.length))
            var notes: [String] = []
            for (idx, m) in matches.enumerated() {
                let rawLI = ns.substring(with: m.range(at: 1))
                    .replacingOccurrences(of: #"(?i)<button\b[\s\S]*?</button>"#, with: "", options: .regularExpression)
                let cleaned = stripHTML(rawLI)
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    notes.append("\(idx + 1). \(cleaned)")
                }
            }
            if !notes.isEmpty {
                plainText += "\n\nNotes\n\n" + notes.joined(separator: "\n\n")
            }
        }

        let proseOnly = PDFInlineFigureMarker.stripMarkers(from: plainText)
        guard proseOnly.count >= 150 else { return nil }

        let wordCount = proseOnly.split(whereSeparator: \.isWhitespace).count
        let estimatedMinutes = max(2, wordCount / 220)

        return ExtractedWebArticle(
            plainText: plainText,
            html: mainHTML,
            author: author,
            imageURL: ogImage,
            estimatedMinutes: estimatedMinutes
        )
    }

    /// Picks the crispest non-AVIF image URL inside a `<figure>` block, preferring a Retina
    /// `1200w`/`840w`/`600w` JPEG/PNG from `<img srcset="...">` over tiny `-300x` thumbnails.
    nonisolated private static func extractBestFigureImageURL(from figureInnerHTML: String) -> String? {
        if let imgTagRegex = try? NSRegularExpression(pattern: #"(?i)<img\b[^>]*>"#),
           let tagMatch = imgTagRegex.firstMatch(
               in: figureInnerHTML,
               range: NSRange(figureInnerHTML.startIndex..., in: figureInnerHTML)
           ),
           let tagRange = Range(tagMatch.range, in: figureInnerHTML) {
            let imgTag = String(figureInnerHTML[tagRange])

            if let srcsetRegex = try? NSRegularExpression(pattern: #"(?i)srcset=["']([^"']+)["']"#),
               let sm = srcsetRegex.firstMatch(in: imgTag, range: NSRange(imgTag.startIndex..., in: imgTag)),
               let sr = Range(sm.range(at: 1), in: imgTag) {
                let srcset = decodeHTMLEntities(String(imgTag[sr]))
                var candidates: [(url: String, width: Int)] = []
                for entry in srcset.split(separator: ",") {
                    let parts = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                        .split(whereSeparator: \.isWhitespace)
                    guard let first = parts.first else { continue }
                    let urlStr = String(first)
                    guard urlStr.hasPrefix("http"), !urlStr.lowercased().hasSuffix(".avif") else { continue }
                    var width = 0
                    if parts.count >= 2, parts[1].hasSuffix("w"),
                       let w = Int(parts[1].dropLast()) {
                        width = w
                    }
                    candidates.append((urlStr, width))
                }
                if !candidates.isEmpty {
                    // Prefer the largest width <= 1440w (crisp Retina without huge 4K payloads), else largest available
                    if let ideal = candidates.filter({ $0.width > 0 && $0.width <= 1440 }).max(by: { $0.width < $1.width }) {
                        return ideal.url
                    }
                    if let fallback = candidates.max(by: { $0.width < $1.width }) {
                        return fallback.url
                    }
                }
            }

            if let srcRegex = try? NSRegularExpression(pattern: #"(?i)\bsrc=["']([^"']+)["']"#),
               let m = srcRegex.firstMatch(in: imgTag, range: NSRange(imgTag.startIndex..., in: imgTag)),
               let r = Range(m.range(at: 1), in: imgTag) {
                let urlStr = decodeHTMLEntities(String(imgTag[r]))
                if urlStr.hasPrefix("http") { return urlStr }
            }
        }
        return nil
    }

    // MARK: - Empty Set Magazine Native Issue & Full-Text Support (Free Online)

    private struct EmptySetHomeEntry: Sendable {
        var url: String
        var title: String
        var author: String
        var excerpt: String
        var imageURL: String?
        var publishedAt: Date?
    }

    static func isEmptySetPublication(_ publication: Publication) -> Bool {
        publication.homeURL.lowercased().contains("emptysetmag.com")
            || publication.feedURL.lowercased().contains("emptysetmag.com")
    }

    nonisolated static func isEmptySetArticleURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              let host = url.host?.lowercased(),
              host == "emptysetmag.com" || host == "www.emptysetmag.com" else {
            return false
        }
        let comps = url.pathComponents.filter { $0 != "/" }
        return comps.count >= 2 && comps[0] == "articles" && !comps[1].lowercased().hasSuffix(".xml")
    }

    @discardableResult
    private func refreshEmptySet(
        publication: Publication,
        in context: ModelContext
    ) async -> Bool {
        guard let homeURL = URL(string: "https://www.emptysetmag.com/") else { return false }

        do {
            var req = URLRequest(url: homeURL)
            req.timeoutInterval = 15
            req.setValue(
                "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                forHTTPHeaderField: "User-Agent"
            )
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let html = String(data: data, encoding: .utf8) else {
                return false
            }

            let entries = Self.extractEmptySetHomepageEntries(from: html)
            guard !entries.isEmpty else { return false }

            if publication.logoImageURL?.isEmpty ?? true {
                publication.logoImageURL = "https://cdn.prod.website-files.com/6707dc700ab3e7ecb29e9644/670fe1f2ca525332d9ec06b1_ICO_256.png"
            }
            publication.requiresSubscription = false
            publication.loginURL = nil

            let existingArticlesByURL: [String: Article] = Dictionary(
                publication.issues.flatMap(\.articles).map { ($0.url, $0) },
                uniquingKeysWith: { first, _ in first }
            )

            // Only fetch full article pages for newly discovered essays (or articles not yet offline)
            var entriesToFetch: [(Int, EmptySetHomeEntry)] = []
            for (idx, entry) in entries.enumerated() {
                if let existing = existingArticlesByURL[entry.url] {
                    if existing.author.isEmpty && !entry.author.isEmpty {
                        existing.author = entry.author
                    }
                    if (existing.coverImageURL?.isEmpty ?? true), let img = entry.imageURL {
                        existing.coverImageURL = img
                    }
                    if !existing.isAvailableOffline {
                        entriesToFetch.append((idx, entry))
                    }
                } else {
                    entriesToFetch.append((idx, entry))
                }
            }

            var extractedByURL: [String: ExtractedWebArticle] = [:]
            let batchSize = 6
            var offset = 0
            while offset < entriesToFetch.count {
                let end = min(offset + batchSize, entriesToFetch.count)
                let slice = entriesToFetch[offset..<end]
                let batchResults: [(String, ExtractedWebArticle?)] = await withTaskGroup(of: (String, ExtractedWebArticle?).self) { group in
                    for (_, entry) in slice {
                        group.addTask {
                            let content = await Self.fetchEmptySetArticleContent(for: entry.url)
                            return (entry.url, content)
                        }
                    }
                    var out: [(String, ExtractedWebArticle?)] = []
                    for await pair in group {
                        out.append(pair)
                    }
                    return out
                }
                for (url, content) in batchResults {
                    if let content { extractedByURL[url] = content }
                }
                offset = end
            }

            let now = Date()
            var touchedIssueIDs: Set<UUID> = []
            var addedFreshContent = false

            for (homeIndex, entry) in entries.enumerated() {
                let extracted = extractedByURL[entry.url]

                if let existing = existingArticlesByURL[entry.url] {
                    if let extracted, !existing.isAvailableOffline {
                        existing.cachedPlainText = extracted.plainText
                        existing.cachedReaderHTML = extracted.html
                        existing.downloadedAt = now
                        existing.offlineState = .downloaded
                        existing.downloadErrorMessage = nil
                        existing.estimatedMinutes = extracted.estimatedMinutes
                    }
                    continue
                }

                let issueLabel = (extracted?.issueLabel?.isEmpty == false)
                    ? extracted!.issueLabel!
                    : "Recent Essays"
                let issueSlug = issueLabel.lowercased()
                    .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                let issueKey = "\(publication.id.uuidString)-emptyset-\(issueSlug.isEmpty ? "recent" : issueSlug)"
                let issueTitle = "\(publication.name) · \(issueLabel)"

                let issue: IssuePlaylist
                if let existingIssue = publication.issues.first(where: { $0.issueKey == issueKey }) {
                    issue = existingIssue
                    if issue.title != issueTitle { issue.title = issueTitle }
                    if let artDate = entry.publishedAt, artDate > issue.publishedAt {
                        issue.publishedAt = artDate
                    }
                } else {
                    issue = IssuePlaylist(
                        title: issueTitle,
                        subtitle: "",
                        issueKey: issueKey,
                        publishedAt: entry.publishedAt ?? now,
                        coverImageURL: entry.imageURL ?? extracted?.imageURL,
                        accentHex: publication.accentHex,
                        isSavedToLibrary: false,
                        publication: publication
                    )
                    context.insert(issue)
                    publication.issues.append(issue)
                    addedFreshContent = true

                    if let cover = issue.coverImageURL {
                        Task {
                            let palette = await ColorExtractor.shared.palette(
                                forImageURL: cover,
                                fallbackHex: publication.accentHex
                            )
                            await MainActor.run {
                                issue.accentHex = palette.primaryHex
                            }
                        }
                    }
                }

                let coverURL = entry.imageURL ?? extracted?.imageURL
                let finalAuthor = !entry.author.isEmpty ? entry.author : (extracted?.author ?? "")
                let hasBody = extracted != nil

                let article = Article(
                    url: entry.url,
                    title: entry.title,
                    author: finalAuthor,
                    publicationName: publication.name,
                    excerpt: entry.excerpt,
                    coverImageURL: coverURL,
                    keyColorHex: publication.accentHex,
                    publishedAt: entry.publishedAt,
                    orderInIssue: homeIndex,
                    estimatedMinutes: extracted?.estimatedMinutes ?? 10,
                    offlineState: hasBody ? .downloaded : .notDownloaded,
                    cachedReaderHTML: extracted?.html,
                    cachedPlainText: extracted?.plainText,
                    issue: issue
                )
                if hasBody {
                    article.downloadedAt = now
                }
                context.insert(article)
                issue.articles.append(article)
                touchedIssueIDs.insert(issue.id)
                addedFreshContent = true

                if let cover = coverURL {
                    if issue.coverImageURL == nil {
                        issue.coverImageURL = cover
                    }
                    Task {
                        let palette = await ColorExtractor.shared.palette(
                            forImageURL: cover,
                            fallbackHex: publication.accentHex
                        )
                        await MainActor.run {
                            article.keyColorHex = palette.primaryHex
                            article.secondaryColorHex = palette.secondaryHex
                        }
                    }
                }
            }

            // Re-index article order cleanly (newest first) inside each touched issue
            for issue in publication.issues where touchedIssueIDs.contains(issue.id) {
                let ordered = issue.articles.sorted { lhs, rhs in
                    let lDate = lhs.publishedAt ?? .distantPast
                    let rDate = rhs.publishedAt ?? .distantPast
                    if lDate != rDate { return lDate > rDate }
                    return lhs.orderInIssue < rhs.orderInIssue
                }
                for (idx, art) in ordered.enumerated() {
                    art.orderInIssue = idx
                }
                if let maxDate = ordered.compactMap(\.publishedAt).max() {
                    issue.publishedAt = maxDate
                }
                issue.subtitle = "\(issue.articles.count) pieces"
            }

            if addedFreshContent {
                publication.hasUnviewedIssue = true
            }
            publication.lastRefreshedAt = now
            try? context.save()
            return true
        } catch {
            lastErrorMessage = "Could not refresh \(publication.name): \(error.localizedDescription)"
            return false
        }
    }

    nonisolated private static func extractEmptySetHomepageEntries(from html: String) -> [EmptySetHomeEntry] {
        guard let anchorRegex = try? NSRegularExpression(
            pattern: #"<a[^>]+href=["'](/articles/[^"'#?]+)["'][^>]*>([\s\S]*?)</a>"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }

        let titleRegex = try? NSRegularExpression(
            pattern: #"class=["'][^"']*\b(?:article-title|article-card-title)\b[^"']*["'][^>]*>([\s\S]*?)</div>"#,
            options: [.caseInsensitive]
        )
        let descRegex = try? NSRegularExpression(
            pattern: #"class=["'][^"']*\b(?:hero-article-description|article-card-description)\b[^"']*["'][^>]*>([\s\S]*?)</div>"#,
            options: [.caseInsensitive]
        )
        let monoRegex = try? NSRegularExpression(
            pattern: #"class=["'][^"']*\bdiatype-mono-body\b[^"']*["'][^>]*>([\s\S]*?)</div>"#,
            options: [.caseInsensitive]
        )

        let longDateFormatter = DateFormatter()
        longDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        longDateFormatter.dateFormat = "MMMM d, yyyy"

        let shortDateFormatter = DateFormatter()
        shortDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        shortDateFormatter.dateFormat = "MMM d, yyyy"

        let ns = html as NSString
        let matches = anchorRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var seen: Set<String> = []
        var entries: [EmptySetHomeEntry] = []

        for m in matches {
            let relPath = ns.substring(with: m.range(at: 1))
            let fullURL = "https://www.emptysetmag.com\(relPath)"
            guard seen.insert(fullURL).inserted else { continue }

            let inner = ns.substring(with: m.range(at: 2))
            guard let titleRegex,
                  let tm = titleRegex.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)),
                  let tr = Range(tm.range(at: 1), in: inner) else {
                continue
            }
            let title = stripHTML(String(inner[tr])).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }

            var excerpt = ""
            if let descRegex,
               let dm = descRegex.firstMatch(in: inner, range: NSRange(inner.startIndex..., in: inner)),
               let dr = Range(dm.range(at: 1), in: inner) {
                excerpt = stripHTML(String(inner[dr])).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            var author = ""
            var publishedAt: Date?
            if let monoRegex {
                let monoNS = inner as NSString
                let monoMatches = monoRegex.matches(in: inner, range: NSRange(location: 0, length: monoNS.length))
                let parts = monoMatches
                    .map { stripHTML(monoNS.substring(with: $0.range(at: 1))).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && $0 != "•" && $0 != "·" }
                if let first = parts.first {
                    author = first
                }
                if parts.count >= 2 {
                    let rawDate = parts[1]
                    publishedAt = longDateFormatter.date(from: rawDate) ?? shortDateFormatter.date(from: rawDate)
                }
            }

            let imageURL = extractBestFigureImageURL(from: inner)
            entries.append(
                EmptySetHomeEntry(
                    url: fullURL,
                    title: title,
                    author: author,
                    excerpt: excerpt,
                    imageURL: imageURL,
                    publishedAt: publishedAt
                )
            )
        }
        return entries
    }

    /// Direct, fast static-HTML extractor for Empty Set Magazine's free online essays & poems.
    /// Isolates `.article-text.w-richtext` via balanced `<div>` matching, converts decorative
    /// `Brackets.png` ornaments into crisp `{   }` section dividers, preserves captioned artwork,
    /// and extracts the `<div class="article-issue">` label.
    nonisolated static func fetchEmptySetArticleContent(for urlString: String) async -> ExtractedWebArticle? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }

        // Extract issue label (e.g. "Issue 02 – Oneirocritica", "Issue 01 – Decay")
        var issueLabel: String?
        if let issueRegex = try? NSRegularExpression(
            pattern: #"<div[^>]+class=["'][^"']*\barticle-issue\b[^"']*["'][^>]*>([\s\S]*?)</div>"#,
            options: [.caseInsensitive]
        ),
           let m = issueRegex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let r = Range(m.range(at: 1), in: html) {
            let clean = stripHTML(String(html[r])).trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { issueLabel = clean }
        }

        // Extract og:image (Webflow puts content before property)
        var ogImage: String?
        for pat in [
            #"<meta[^>]+property=["']og:image["'][^>]+content=["']([^"']+)["']"#,
            #"<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:image["']"#
        ] {
            if ogImage == nil,
               let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let m = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let r = Range(m.range(at: 1), in: html) {
                let candidate = decodeHTMLEntities(String(html[r])).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.hasPrefix("http") { ogImage = candidate }
            }
        }

        // Extract author from .author-link-text or header attribution
        var author = ""
        if let authRegex = try? NSRegularExpression(
            pattern: #"<div[^>]+class=["'][^"']*\bauthor-link-text\b[^"']*["'][^>]*>([\s\S]*?)</div>"#,
            options: [.caseInsensitive]
        ),
           let m = authRegex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
           let r = Range(m.range(at: 1), in: html) {
            author = stripHTML(String(html[r])).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Extract balanced <div class="article-text ..."> ... </div>
        guard var bodyHTML = extractBalancedDivInnerHTML(matchingClass: "article-text", in: html),
              !bodyHTML.isEmpty else {
            return nil
        }

        // Replace decorative Brackets.png section-divider figures with crisp typographic braces
        if let figRegex = try? NSRegularExpression(pattern: #"(?i)<figure\b[^>]*>[\s\S]*?</figure>"#) {
            let ns = bodyHTML as NSString
            let matches = figRegex.matches(in: bodyHTML, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                guard let fullRange = Range(m.range, in: bodyHTML) else { continue }
                let snippet = String(bodyHTML[fullRange])
                if snippet.lowercased().contains("brackets.png") {
                    bodyHTML.replaceSubrange(fullRange, with: "<p>{   }</p>")
                }
            }
        }

        // Remove Webflow empty spacer paragraphs (<p>‍<br/></p>) and stray forms/asides
        bodyHTML = bodyHTML
            .replacingOccurrences(of: #"(?i)<aside\b[\s\S]*?</aside>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)<form\b[\s\S]*?</form>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{200D}", with: "")

        let plainText = stripHTML(bodyHTML)
            .replacingOccurrences(of: "\u{200D}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let proseOnly = PDFInlineFigureMarker.stripMarkers(from: plainText)
        guard proseOnly.count >= 120 else { return nil }

        let wordCount = proseOnly.split(whereSeparator: \.isWhitespace).count
        let estimatedMinutes = max(2, wordCount / 220)

        return ExtractedWebArticle(
            plainText: plainText,
            html: bodyHTML,
            author: author,
            imageURL: ogImage,
            estimatedMinutes: estimatedMinutes,
            issueLabel: issueLabel
        )
    }

    /// Extracts the inner HTML of the first `<div class="...<className>...">` handling nested `<div>` tags.
    nonisolated private static func extractBalancedDivInnerHTML(matchingClass className: String, in html: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: className)
        guard let openRegex = try? NSRegularExpression(
            pattern: #"<div\b[^>]*class=["'][^"']*\b"# + escaped + #"\b[^"']*["'][^>]*>"#,
            options: [.caseInsensitive]
        ),
              let openMatch = openRegex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let openRange = Range(openMatch.range, in: html),
              let tagRegex = try? NSRegularExpression(pattern: #"(?i)</?div\b[^>]*>"#) else {
            return nil
        }

        let contentStart = openRange.upperBound
        let searchRange = NSRange(contentStart..<html.endIndex, in: html)
        let tagMatches = tagRegex.matches(in: html, range: searchRange)

        var depth = 1
        for tm in tagMatches {
            guard let r = Range(tm.range, in: html) else { continue }
            let token = html[r].lowercased()
            if token.hasPrefix("</div") {
                depth -= 1
                if depth == 0 {
                    return String(html[contentStart..<r.lowerBound])
                }
            } else {
                depth += 1
            }
        }
        return nil
    }
}

/// Lightweight, dependency-free RSS 2.0 & Atom parser using Foundation's XMLParser.
final class RSSFeedParser: NSObject, XMLParserDelegate {
    struct ParsedFeed: Sendable {
        var logoURL: String?
        var items: [ParsedFeedItem]
    }

    private var items: [ParsedFeedItem] = []
    private var insideItem = false
    private var insideChannelImage = false
    private var channelLogoURL = ""
    private var currentElement = ""

    private var title = ""
    private var link = ""
    private var author = ""
    private var summary = ""
    private var contentEncoded = ""
    private var imageURL = ""
    private var pubDateString = ""

    static func parse(data: Data) -> [ParsedFeedItem] {
        parseFeed(data: data).items
    }

    static func parseFeed(data: Data) -> ParsedFeed {
        let parserDelegate = RSSFeedParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        parser.parse()
        let cleanedLogo = parserDelegate.channelLogoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedFeed(
            logoURL: cleanedLogo.hasPrefix("http") ? cleanedLogo : nil,
            items: parserDelegate.items
        )
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let lower = elementName.lowercased()
        currentElement = lower

        if lower == "item" || lower == "entry" {
            insideItem = true
            title = ""
            link = ""
            author = ""
            summary = ""
            contentEncoded = ""
            imageURL = ""
            pubDateString = ""
        } else if !insideItem {
            if lower == "image" {
                insideChannelImage = true
            } else if lower == "itunes:image", let href = attributeDict["href"], channelLogoURL.isEmpty {
                channelLogoURL = href
            }
        } else if insideItem {
            if lower == "link", let href = attributeDict["href"], link.isEmpty {
                let rel = attributeDict["rel"] ?? "alternate"
                if rel == "alternate" || rel.isEmpty {
                    link = href
                }
            }
            if (lower == "enclosure" || lower == "media:content" || lower == "media:thumbnail"),
               let url = attributeDict["url"], imageURL.isEmpty {
                let type = attributeDict["type"] ?? ""
                if type.isEmpty || type.hasPrefix("image/") || lower.contains("media:") {
                    imageURL = url
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if !insideItem {
            if (insideChannelImage && currentElement == "url") || currentElement == "icon" || currentElement == "logo" {
                if channelLogoURL.isEmpty || !channelLogoURL.hasPrefix("http") || currentElement == "url" {
                    channelLogoURL += string
                }
            }
            return
        }
        switch currentElement {
        case "title":
            title += string
        case "link":
            if link.isEmpty || !link.hasPrefix("http") {
                link += string
            }
        case "dc:creator", "author", "name":
            author += string
        case "description", "summary":
            summary += string
        case "content:encoded", "content":
            contentEncoded += string
        case "pubdate", "published", "updated":
            pubDateString += string
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard insideItem, let str = String(data: CDATABlock, encoding: .utf8) else { return }
        switch currentElement {
        case "title":
            title += str
        case "description", "summary":
            summary += str
        case "content:encoded", "content":
            contentEncoded += str
        case "dc:creator", "author":
            author += str
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let lower = elementName.lowercased()
        if lower == "image" && !insideItem {
            insideChannelImage = false
        }
        if lower == "item" || lower == "entry" {
            insideItem = false

            let cleanTitle = FeedService.stripHTML(title).trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanLink = link.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawBody = contentEncoded.isEmpty ? summary : contentEncoded
            if imageURL.isEmpty {
                imageURL = Self.extractFirstImageURL(from: rawBody) ?? ""
            }
            let cleanExcerpt = String(
                PDFInlineFigureMarker.stripMarkers(
                    from: FeedService.stripHTML(summary.isEmpty ? rawBody : summary)
                ).prefix(220)
            )
            let parsedDate = Self.parseDate(pubDateString.trimmingCharacters(in: .whitespacesAndNewlines))

            if !cleanTitle.isEmpty && !cleanLink.isEmpty {
                items.append(
                    ParsedFeedItem(
                        title: cleanTitle,
                        url: cleanLink,
                        author: author.trimmingCharacters(in: .whitespacesAndNewlines),
                        excerpt: cleanExcerpt,
                        fullHTML: rawBody.isEmpty ? nil : rawBody,
                        imageURL: imageURL.isEmpty ? nil : imageURL,
                        publishedAt: parsedDate
                    )
                )
            }
        }
        currentElement = ""
    }

    private static func extractFirstImageURL(from html: String) -> String? {
        let pattern = #"<img[^>]+src=["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return nil
        }
        let range = NSRange(html.startIndex..., in: html)
        guard let match = regex.firstMatch(in: html, options: [], range: range),
              let urlRange = Range(match.range(at: 1), in: html) else {
            return nil
        }
        let candidate = String(html[urlRange])
        return candidate.hasPrefix("http") ? candidate : nil
    }

    private static func parseDate(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: raw) { return d }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd HH:mm:ss"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            formatter.dateFormat = fmt
            if let d = formatter.date(from: raw) { return d }
        }
        return nil
    }
}
