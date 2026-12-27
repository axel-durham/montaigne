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
                let wordCount = plainText?.split(whereSeparator: \.isWhitespace).count ?? 0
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

    /// Normalizes a user-entered Substack handle or URL (e.g. "personalcanon", "astralcodexten.substack.com",
    /// or custom domain "https://www.personalcanon.com") into a feed URL + display name.
    static func normalizeSubstackInput(_ raw: String) -> (name: String, homeURL: String, feedURL: String)? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        if cleaned.hasPrefix("@") {
            cleaned.removeFirst()
        }

        if !cleaned.contains(".") && !cleaned.contains("/") {
            let slug = cleaned.lowercased()
            return (
                name: slug.capitalized,
                homeURL: "https://\(slug).substack.com",
                feedURL: "https://\(slug).substack.com/feed"
            )
        }

        if !cleaned.hasPrefix("http://") && !cleaned.hasPrefix("https://") {
            cleaned = "https://" + cleaned
        }

        guard let url = URL(string: cleaned), let host = url.host else { return nil }
        let base = "https://\(host)"
        let feed = cleaned.hasSuffix("/feed") ? cleaned : "\(base)/feed"
        let displayName = host
            .replacingOccurrences(of: "www.", with: "")
            .replacingOccurrences(of: ".substack.com", with: "")
            .replacingOccurrences(of: ".com", with: "")
            .capitalized
        return (name: displayName, homeURL: base, feedURL: feed)
    }

    nonisolated static func stripHTML(_ html: String) -> String {
        var text = html
            .replacingOccurrences(of: "(?i)<script[\\s\\S]*?</script>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)<style[\\s\\S]*?</style>", with: "", options: .regularExpression)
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
            let cleanExcerpt = String(FeedService.stripHTML(summary.isEmpty ? rawBody : summary).prefix(220))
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
