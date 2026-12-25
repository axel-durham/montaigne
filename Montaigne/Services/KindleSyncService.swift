import Foundation
import SwiftData
import WebKit

/// Syncs Kindle highlights (via read.amazon.com/notebook) AND daily Kindle reading activity
/// (via amazon.com/kindle/reading/insights) using an in-app WKWebView authenticated with the user's
/// own Amazon session. Also supports importing `My Clippings.txt` and Kindle HTML notebook exports.
@MainActor
final class KindleSyncService: ObservableObject {
    static let shared = KindleSyncService()

    @Published var isSyncing = false
    @Published var progressMessage: String = ""
    @Published var lastSyncedAt: Date?

    struct KindleSyncResult {
        var booksScanned: Int = 0
        var quotesAdded: Int = 0
        var readingDaysAdded: Int = 0
    }

    static let notebookURL = URL(string: "https://read.amazon.com/notebook")!
    static let readingInsightsURL = URL(string: "https://www.amazon.com/kindle/reading/insights")!

    // MARK: - In-App Kindle Notebook Highlights Scraper (runs inside user's signed-in WKWebView)

    static let detectBooksJS = """
    (function() {
        const items = Array.from(document.querySelectorAll('.kp-notebook-library-each-book'));
        return JSON.stringify(items.map(el => {
            const asin = el.id || el.getAttribute('data-asin') || '';
            const titleEl = el.querySelector('h2, .kp-notebook-searchable');
            const authorEl = el.querySelector('p.a-spacing-none, .kp-notebook-metadata');
            const imgEl = el.querySelector('img');
            return {
                asin: asin,
                title: titleEl ? titleEl.innerText.trim() : '',
                author: authorEl ? authorEl.innerText.replace(/^By:\\s*/i, '').trim() : '',
                coverURL: imgEl ? (imgEl.src || '') : ''
            };
        }).filter(b => b.asin && b.title));
    })();
    """

    /// Fetches highlights for a single ASIN via same-origin fetch inside the authenticated Amazon Notebook page.
    /// Formatted as an async function body directly compatible with WKWebView.callAsyncJavaScript.
    static let fetchBookAnnotationsBodyJS = """
        try {
            const resp = await fetch('/notebook?asin=' + encodeURIComponent(asin) + '&contentLimitState=&', { credentials: 'include' });
            const html = await resp.text();
            const doc = new DOMParser().parseFromString(html, 'text/html');

            const lastDateEl = doc.querySelector('#kp-notebook-annotated-date');
            const lastAnnotatedDate = lastDateEl ? lastDateEl.innerText.trim() : '';

            const rows = Array.from(doc.querySelectorAll('#kp-notebook-annotations .a-row.a-spacing-base, .kp-notebook-highlight-row'));
            const highlights = [];
            rows.forEach(row => {
                const hlEl = row.querySelector('#highlight, .kp-notebook-highlight');
                const noteEl = row.querySelector('#note, .kp-notebook-note');
                const locEl = row.querySelector('#annotationHighlightHeader, .kp-notebook-metadata');
                const text = hlEl ? hlEl.innerText.trim() : '';
                if (text && text.length > 3) {
                    highlights.push({
                        text: text,
                        note: noteEl ? noteEl.innerText.trim() : '',
                        location: locEl ? locEl.innerText.trim() : ''
                    });
                }
            });

            return JSON.stringify({
                lastAnnotatedDate: lastAnnotatedDate,
                highlights: highlights
            });
        } catch (err) {
            return JSON.stringify({ error: String(err), highlights: [] });
        }
    """

    /// Reads active reading calendar dates & books from Amazon's Kindle Reading Insights page.
    static let extractReadingInsightsJS = """
    (function() {
        const dates = new Set();
        const books = [];

        // Amazon Reading Insights exposes calendar cells with aria-label or data-date attributes
        // and often embeds JSON state in window.__INITIAL_STATE__ or script tags.
        document.querySelectorAll('[data-date], [aria-label]').forEach(el => {
            const cls = (el.className || '').toString().toLowerCase();
            const aria = (el.getAttribute('aria-label') || '').toLowerCase();
            const isReadDay = cls.includes('read') || cls.includes('active') || cls.includes('selected') || aria.includes('read on');
            if (!isReadDay) return;

            const dataDate = el.getAttribute('data-date');
            if (dataDate && /^\\d{4}-\\d{2}-\\d{2}/.test(dataDate)) {
                dates.add(dataDate.slice(0, 10));
            } else if (aria) {
                const match = aria.match(/(january|february|march|april|may|june|july|august|september|october|november|december)\\s+\\d{1,2},?\\s+\\d{4}/i);
                if (match) dates.add(match[0]);
            }
        });

        // Also scan inline JSON blobs for YYYY-MM-DD readingDates arrays if present
        document.querySelectorAll('script').forEach(s => {
            const txt = s.textContent || '';
            if (txt.includes('daysRead') || txt.includes('readingDates') || txt.includes('datesRead')) {
                const matches = txt.match(/20\\d{2}-\\d{2}-\\d{2}/g);
                if (matches) matches.forEach(d => dates.add(d));
            }
        });

        // Extract visible recently read book covers/titles
        document.querySelectorAll('img').forEach(img => {
            const alt = (img.alt || '').trim();
            const src = img.src || '';
            if (alt.length > 2 && src.includes('images-amazon') && !alt.toLowerCase().includes('amazon')) {
                books.push({ title: alt, coverURL: src });
            }
        });

        return JSON.stringify({
            dates: Array.from(dates),
            books: books.slice(0, 20)
        });
    })();
    """

    func syncHighlights(from webView: WKWebView, in context: ModelContext) async -> KindleSyncResult {
        guard !isSyncing else { return KindleSyncResult() }
        isSyncing = true
        progressMessage = "Scanning Kindle library..."
        defer { isSyncing = false }

        var result = KindleSyncResult()

        do {
            let rawBooks = try await webView.evaluateJavaScript(Self.detectBooksJS)
            guard let jsonStr = rawBooks as? String,
                  let data = jsonStr.data(using: .utf8),
                  let books = try? JSONSerialization.jsonObject(with: data) as? [[String: String]],
                  !books.isEmpty else {
                progressMessage = "No Kindle books found on this page. Sign into read.amazon.com/notebook first."
                return result
            }

            result.booksScanned = books.count
            var existingQuoteFPs = Set((try? context.fetch(FetchDescriptor<Quote>()))?.map(\.dedupFingerprint) ?? [])
            var existingActivityFPs = Set((try? context.fetch(FetchDescriptor<BookReadingActivity>()))?.map(\.dedupFingerprint) ?? [])

            for (index, book) in books.enumerated() {
                guard let asin = book["asin"], let title = book["title"] else { continue }
                let author = book["author"] ?? ""
                let coverURL = (book["coverURL"]?.isEmpty == false) ? book["coverURL"] : nil

                progressMessage = "Syncing \(index + 1)/\(books.count): \(title)"

                guard let rawResult = try await webView.callAsyncJavaScript(
                    Self.fetchBookAnnotationsBodyJS,
                    arguments: ["asin": asin],
                    in: nil,
                    contentWorld: .page
                ) as? String,
                      let payloadData = rawResult.data(using: .utf8),
                      let payload = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
                      let highlights = payload["highlights"] as? [[String: String]] else {
                    continue
                }

                let dateString = (payload["lastAnnotatedDate"] as? String) ?? ""
                let annotatedDate = Self.parseAmazonDate(dateString) ?? Date()

                let palette = await ColorExtractor.shared.palette(
                    forImageURL: coverURL,
                    fallbackHex: "#5B4A3E"
                )

                var addedForBook = false
                for hl in highlights {
                    let text = (hl["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }

                    let fp = Quote.makeFingerprint(text: text, sourceTitle: title, sourceKind: .kindle)
                    guard !existingQuoteFPs.contains(fp) else { continue }
                    existingQuoteFPs.insert(fp)

                    let quote = Quote(
                        text: text,
                        note: hl["note"] ?? "",
                        sourceTitle: title,
                        sourceAuthor: author,
                        publicationName: "Kindle",
                        coverImageURL: coverURL,
                        keyColorHex: palette.primaryHex,
                        secondaryColorHex: palette.secondaryHex,
                        sourceKind: .kindle,
                        kindleLocation: hl["location"],
                        createdAt: annotatedDate
                    )
                    context.insert(quote)
                    DiaryManager.recordQuoteSaved(quote, in: context)
                    result.quotesAdded += 1
                    addedForBook = true
                }

                if addedForBook {
                    let actFP = BookReadingActivity.makeFingerprint(
                        source: .kindle,
                        kind: .highlight,
                        bookTitle: title,
                        dayKey: annotatedDate.diaryDayKey
                    )
                    if !existingActivityFPs.contains(actFP) {
                        existingActivityFPs.insert(actFP)
                        let activity = BookReadingActivity(
                            bookTitle: title,
                            bookAuthor: author,
                            coverImageURL: coverURL,
                            keyColorHex: palette.primaryHex,
                            secondaryColorHex: palette.secondaryHex,
                            source: .kindle,
                            kind: .highlight,
                            activityDate: annotatedDate
                        )
                        context.insert(activity)
                        DiaryManager.recordBookActivity(activity, in: context)
                    }
                }
            }

            try? context.save()
            lastSyncedAt = Date()
            progressMessage = result.quotesAdded > 0
                ? "Synced \(result.quotesAdded) new Kindle highlights across \(result.booksScanned) books."
                : "All \(result.booksScanned) Kindle books are already up to date."
        } catch {
            progressMessage = "Kindle sync failed: \(error.localizedDescription)"
        }

        return result
    }

    func syncReadingInsights(from webView: WKWebView, in context: ModelContext) async -> KindleSyncResult {
        guard !isSyncing else { return KindleSyncResult() }
        isSyncing = true
        progressMessage = "Reading Kindle calendar activity..."
        defer { isSyncing = false }

        var result = KindleSyncResult()

        do {
            let raw = try await webView.evaluateJavaScript(Self.extractReadingInsightsJS)
            guard let jsonStr = raw as? String,
                  let data = jsonStr.data(using: .utf8),
                  let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dateStrings = payload["dates"] as? [String] else {
                progressMessage = "Open your Kindle Reading Insights page while signed in, then tap Sync."
                return result
            }

            let books = (payload["books"] as? [[String: String]]) ?? []
            let featuredBook = books.first
            let featuredTitle = featuredBook?["title"] ?? "Kindle Reading Session"
            let featuredCover = featuredBook?["coverURL"]

            let palette = await ColorExtractor.shared.palette(
                forImageURL: featuredCover,
                fallbackHex: "#4E5B52"
            )

            var existingFPs = Set((try? context.fetch(FetchDescriptor<BookReadingActivity>()))?.map(\.dedupFingerprint) ?? [])

            for rawDate in dateStrings {
                guard let parsed = Self.parseAmazonDate(rawDate) else { continue }
                let fp = BookReadingActivity.makeFingerprint(
                    source: .kindle,
                    kind: .readingSession,
                    bookTitle: featuredTitle,
                    dayKey: parsed.diaryDayKey
                )
                guard !existingFPs.contains(fp) else { continue }
                existingFPs.insert(fp)

                let activity = BookReadingActivity(
                    bookTitle: featuredTitle,
                    bookAuthor: "Kindle",
                    coverImageURL: featuredCover,
                    keyColorHex: palette.primaryHex,
                    secondaryColorHex: palette.secondaryHex,
                    source: .kindle,
                    kind: .readingSession,
                    activityDate: parsed
                )
                context.insert(activity)
                DiaryManager.recordBookActivity(activity, in: context)
                result.readingDaysAdded += 1
            }

            try? context.save()
            lastSyncedAt = Date()
            progressMessage = result.readingDaysAdded > 0
                ? "Stamped \(result.readingDaysAdded) Kindle reading days into your Reading Diary."
                : "No new Kindle reading days found on this page."
        } catch {
            progressMessage = "Could not read Kindle Insights: \(error.localizedDescription)"
        }

        return result
    }

    // MARK: - Fallback File Importers (My Clippings.txt & Kindle HTML Export)

    func importKindleFile(from url: URL, in context: ModelContext) async -> KindleSyncResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            progressMessage = "Unable to read file."
            return KindleSyncResult()
        }

        if url.pathExtension.lowercased() == "html" || url.pathExtension.lowercased() == "htm" {
            return importKindleNotebookHTML(content, in: context)
        } else {
            return importMyClippingsText(content, in: context)
        }
    }

    private func importMyClippingsText(_ content: String, in context: ModelContext) -> KindleSyncResult {
        var result = KindleSyncResult()
        let entries = content.components(separatedBy: "==========")
        var existingFPs = Set((try? context.fetch(FetchDescriptor<Quote>()))?.map(\.dedupFingerprint) ?? [])
        var seenBooks = Set<String>()

        for entry in entries {
            let lines = entry
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard lines.count >= 3 else { continue }

            let header = lines[0].replacingOccurrences(of: "\u{FEFF}", with: "")
            let meta = lines[1]
            let body = lines.dropFirst(2).joined(separator: " ")
            guard !body.isEmpty else { continue }

            let (title, author) = Self.splitTitleAndAuthor(header)
            seenBooks.insert(title)

            let date = Self.extractClippingsDate(from: meta) ?? Date()
            let fp = Quote.makeFingerprint(text: body, sourceTitle: title, sourceKind: .kindle)
            guard !existingFPs.contains(fp) else { continue }
            existingFPs.insert(fp)

            let quote = Quote(
                text: body,
                sourceTitle: title,
                sourceAuthor: author,
                publicationName: "Kindle",
                keyColorHex: "#5F4B3B",
                secondaryColorHex: "#D4C4B4",
                sourceKind: .kindle,
                kindleLocation: meta,
                createdAt: date
            )
            context.insert(quote)
            DiaryManager.recordQuoteSaved(quote, in: context)
            result.quotesAdded += 1
        }

        result.booksScanned = seenBooks.count
        try? context.save()
        progressMessage = "Imported \(result.quotesAdded) Kindle highlights from \(result.booksScanned) books."
        return result
    }

    private func importKindleNotebookHTML(_ html: String, in context: ModelContext) -> KindleSyncResult {
        var result = KindleSyncResult()
        let titlePattern = #"<div class=["']bookTitle["'][^>]*>([\s\S]*?)</div>"#
        let authorPattern = #"<div class=["']authors["'][^>]*>([\s\S]*?)</div>"#
        let notePattern = #"<div class=["']noteText["'][^>]*>([\s\S]*?)</div>"#

        let bookTitle = Self.firstMatch(in: html, pattern: titlePattern).map(FeedService.stripHTML) ?? "Kindle Book"
        let bookAuthor = Self.firstMatch(in: html, pattern: authorPattern).map(FeedService.stripHTML) ?? ""
        let matches = Self.allMatches(in: html, pattern: notePattern)

        var existingFPs = Set((try? context.fetch(FetchDescriptor<Quote>()))?.map(\.dedupFingerprint) ?? [])
        for rawNote in matches {
            let text = FeedService.stripHTML(rawNote)
            guard text.count > 3 else { continue }
            let fp = Quote.makeFingerprint(text: text, sourceTitle: bookTitle, sourceKind: .kindle)
            guard !existingFPs.contains(fp) else { continue }
            existingFPs.insert(fp)

            let quote = Quote(
                text: text,
                sourceTitle: bookTitle,
                sourceAuthor: bookAuthor,
                publicationName: "Kindle",
                keyColorHex: "#5F4B3B",
                secondaryColorHex: "#D4C4B4",
                sourceKind: .kindle,
                createdAt: Date()
            )
            context.insert(quote)
            DiaryManager.recordQuoteSaved(quote, in: context)
            result.quotesAdded += 1
        }

        result.booksScanned = 1
        try? context.save()
        progressMessage = "Imported \(result.quotesAdded) highlights from \(bookTitle)."
        return result
    }

    // MARK: - Helpers

    private static func splitTitleAndAuthor(_ header: String) -> (String, String) {
        if let open = header.lastIndex(of: "("), let close = header.lastIndex(of: ")"), open < close {
            let title = String(header[..<open]).trimmingCharacters(in: .whitespaces)
            let author = String(header[header.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
            return (title, author)
        }
        return (header, "")
    }

    private static func extractClippingsDate(from meta: String) -> Date? {
        guard let range = meta.range(of: "Added on ", options: .caseInsensitive) else { return nil }
        let datePart = String(meta[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return parseAmazonDate(datePart)
    }

    static func parseAmazonDate(_ raw: String) -> Date? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let formats = [
            "yyyy-MM-dd",
            "EEEE MMMM d, yyyy",
            "EEEE, MMMM d, yyyy",
            "EEEE, MMMM d, yyyy h:mm:ss a",
            "EEEE, d MMMM yyyy HH:mm:ss",
            "MMMM d, yyyy",
            "MMM d, yyyy"
        ]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            f.dateFormat = fmt
            if let d = f.date(from: cleaned) { return d }
        }
        return nil
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        allMatches(in: text, pattern: pattern).first
    }

    private static func allMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return []
        }
        let nsRange = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: nsRange).compactMap { match in
            guard let r = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }
}
