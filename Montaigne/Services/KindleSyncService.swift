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

    struct KindleBookMeta: Codable {
        var title: String
        var author: String
        var coverURL: String?
    }

    struct KindleProgressSnapshot: Codable {
        var asin: String
        var title: String
        var author: String
        var coverURL: String?
        var percentRead: Int
        var lastSeenAt: Date
    }

    private struct ScrapedLibraryBook: Decodable {
        let asin: String
        let title: String
        let author: String
        let coverURL: String?
        let percentRead: Int?
    }

    private struct ScrapedLibraryPayload: Decodable {
        let signedIn: Bool
        let books: [ScrapedLibraryBook]
    }

    private static let asinCatalogKey = "montaigne_kindle_asin_catalog_v1"
    private static let progressSnapshotsKey = "montaigne_kindle_progress_snapshots_v1"
    private static let lastLiveCheckKey = "montaigne_kindle_last_live_check_v1"
    private static let hasEverSignedInKey = "montaigne_kindle_signed_in_v1"

    private var backgroundWebView: WKWebView?
    private var backgroundDelegate: BackgroundProgressDelegate?

    private func loadASINCatalog() -> [String: KindleBookMeta] {
        guard let data = UserDefaults.standard.data(forKey: Self.asinCatalogKey),
              let decoded = try? JSONDecoder().decode([String: KindleBookMeta].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveASINCatalog(_ catalog: [String: KindleBookMeta]) {
        if let data = try? JSONEncoder().encode(catalog) {
            UserDefaults.standard.set(data, forKey: Self.asinCatalogKey)
        }
    }

    private func loadProgressSnapshots() -> [String: KindleProgressSnapshot] {
        guard let data = UserDefaults.standard.data(forKey: Self.progressSnapshotsKey),
              let decoded = try? JSONDecoder().decode([String: KindleProgressSnapshot].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveProgressSnapshots(_ snapshots: [String: KindleProgressSnapshot]) {
        if let data = try? JSONEncoder().encode(snapshots) {
            UserDefaults.standard.set(data, forKey: Self.progressSnapshotsKey)
        }
    }

    nonisolated static let notebookURL = URL(string: "https://read.amazon.com/notebook")!
    nonisolated static let readingInsightsURL = URL(string: "https://www.amazon.com/kindle/reading/insights")!
    nonisolated static let cloudLibraryURL = URL(string: "https://read.amazon.com/kindle-library")!

    /// Runs inside `read.amazon.com/kindle-library` via `callAsyncJavaScript`.
    /// Tries Kindle Cloud Reader's same-origin JSON search API first (sorted by recency),
    /// then falls back to scraping rendered library cards in the DOM.
    static let fetchCloudLibraryBodyJS = """
        const books = [];
        const seen = new Set();
        let signedIn = false;

        const addBook = (asin, title, author, coverURL, percentRead) => {
            const cleanAsin = (asin || '').trim().toUpperCase();
            const cleanTitle = (title || '').trim();
            if (!cleanAsin || !cleanTitle || seen.has(cleanAsin)) return;
            seen.add(cleanAsin);
            books.push({
                asin: cleanAsin,
                title: cleanTitle,
                author: (author || '').trim(),
                coverURL: (coverURL && coverURL.startsWith('http')) ? coverURL : null,
                percentRead: (typeof percentRead === 'number' && !isNaN(percentRead)) ? Math.max(0, Math.min(100, Math.round(percentRead))) : null
            });
        };

        // 1. Primary: Kindle Cloud Reader internal library JSON endpoint (sorted by recency)
        try {
            const resp = await fetch('/kindle-library/search?query=&libraryType=BOOKS&sortType=recency&querySize=50', {
                credentials: 'include',
                headers: { 'Accept': 'application/json' }
            });
            if (resp.ok) {
                const json = await resp.json();
                const items = Array.isArray(json.itemsList) ? json.itemsList : [];
                if (items.length > 0 || json.libraryType) signedIn = true;
                for (const item of items) {
                    const author = Array.isArray(item.authors)
                        ? item.authors.join(', ')
                        : (item.author || '');
                    const pct = typeof item.percentageRead === 'number'
                        ? item.percentageRead
                        : (typeof item.percentRead === 'number' ? item.percentRead : null);
                    addBook(item.asin, item.title, author, item.productUrl || item.coverUrl || '', pct);
                }
            }
        } catch (_) {}

        // 2. Fallback: scrape visible Kindle Cloud Library cards from DOM
        if (books.length === 0) {
            const cards = document.querySelectorAll('[id^="library-item-"], [data-asin], [id^="title-"]');
            if (cards.length > 0) signedIn = true;
            cards.forEach(card => {
                const rawId = card.getAttribute('data-asin') || card.id || '';
                const asinMatch = rawId.match(/([A-Z0-9]{10})/i);
                if (!asinMatch) return;
                const asin = asinMatch[1].toUpperCase();
                const root = card.closest('[id^="library-item-"], li, article') || card;
                const titleEl = root.querySelector('[id^="title-"], h2, h3');
                const authorEl = root.querySelector('[id^="author-"], .author');
                const imgEl = root.querySelector('img');
                const text = (root.innerText || '') + ' ' + (root.getAttribute('aria-label') || '');
                const pctMatch = text.match(/(\\d{1,3})\\s*%/);
                const pct = pctMatch ? parseInt(pctMatch[1], 10) : (text.toLowerCase().includes('read') ? null : null);
                addBook(
                    asin,
                    (titleEl ? titleEl.innerText : '') || (imgEl ? imgEl.alt : ''),
                    authorEl ? authorEl.innerText : '',
                    imgEl ? imgEl.src : '',
                    pct
                );
            });
        }

        return JSON.stringify({ signedIn: signedIn, books: books });
    """

    // MARK: - In-App Kindle Notebook Highlights Scraper (runs inside user's signed-in WKWebView)

    static func highResAmazonCoverURL(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard raw.contains("images-amazon") || raw.contains("media-amazon") || raw.contains("ssl-images-amazon") else {
            return raw
        }
        // Upgrade Amazon thumbnail suffixes like ._SY160_.jpg / ._SX90_.jpg / ._SL150_.jpg to crisp ._SL600_.jpg
        return raw.replacingOccurrences(
            of: #"\._[A-Z]{2,4}\d+[A-Z0-9_,]*_\."#,
            with: "._SL600_.",
            options: .regularExpression
        )
    }

    static let detectBooksJS = """
    (function() {
        const items = Array.from(document.querySelectorAll('.kp-notebook-library-each-book'));
        return JSON.stringify(items.map(el => {
            const asin = el.id || el.getAttribute('data-asin') || '';
            const titleEl = el.querySelector('h2, .kp-notebook-searchable');
            const authorEl = el.querySelector('p.a-spacing-none, .kp-notebook-metadata');
            const imgEl = el.querySelector('img');
            const dateInput = el.querySelector('input[id*="annotated-date"], input[id*="kp-notebook-annotated-date"]')
                || (asin ? document.getElementById('kp-notebook-annotated-date-' + asin) : null);
            const dateText = (dateInput && (dateInput.value || dateInput.textContent)) || '';
            return {
                asin: asin,
                title: titleEl ? titleEl.innerText.trim() : '',
                author: authorEl ? authorEl.innerText.replace(/^By:\\s*/i, '').trim() : '',
                coverURL: imgEl ? (imgEl.src || '') : '',
                lastAccessedDate: dateText.trim()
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

            const dateCandidates = [
                doc.querySelector('#kp-notebook-annotated-date'),
                doc.querySelector('input[id*="annotated-date"]'),
                doc.querySelector('[id*="annotated-date"]')
            ].filter(Boolean);

            let lastAnnotatedDate = '';
            for (const el of dateCandidates) {
                const v = (el.value || el.innerText || el.textContent || '').trim();
                if (v) { lastAnnotatedDate = v; break; }
            }
            if (!lastAnnotatedDate) {
                // Search raw HTML (captures hidden <input value="..."> as well as visible text)
                const m = html.match(/(?:Last\\s+(?:annotated|accessed)\\s+on\\s*:?\\s*|id="kp-notebook-annotated-date"[^>]*value=")([^"<\\n]{6,60})/i);
                if (m && m[1]) lastAnnotatedDate = m[1].trim();
            }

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
            let allQuotes = (try? context.fetch(FetchDescriptor<Quote>())) ?? []
            var existingQuotesByFP: [String: Quote] = Dictionary(uniqueKeysWithValues: allQuotes.map { ($0.dedupFingerprint, $0) })
            let allActivities = (try? context.fetch(FetchDescriptor<BookReadingActivity>())) ?? []
            var existingActivityFPs = Set(allActivities.map(\.dedupFingerprint))
            var asinCatalog = loadASINCatalog()
            var repairedCount = 0

            for (index, book) in books.enumerated() {
                guard let asin = book["asin"], let title = book["title"] else { continue }
                let author = book["author"] ?? ""
                let coverURL = Self.highResAmazonCoverURL((book["coverURL"]?.isEmpty == false) ? book["coverURL"] : nil)
                let sidebarDateStr = book["lastAccessedDate"] ?? ""

                asinCatalog[asin.uppercased()] = KindleBookMeta(title: title, author: author, coverURL: coverURL)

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
                let parsedDate = Self.parseAmazonDate(dateString) ?? Self.parseAmazonDate(sidebarDateStr)
                let quoteTimestamp = parsedDate ?? Date()

                let palette = await ColorExtractor.shared.palette(
                    forImageURL: coverURL,
                    fallbackHex: "#5B4A3E"
                )

                var touchedBook = false
                for hl in highlights {
                    let text = (hl["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }

                    let fp = Quote.makeFingerprint(text: text, sourceTitle: title, sourceKind: .kindle)
                    if let existingQuote = existingQuotesByFP[fp] {
                        // Upgrade cover to high-res Amazon URL if needed
                        if let coverURL, existingQuote.coverImageURL != coverURL {
                            existingQuote.coverImageURL = coverURL
                        }
                        // Repair previously mis-dated Kindle quotes (e.g. stamped on today) when we have a real Kindle date
                        if let realDate = parsedDate, existingQuote.createdAt.diaryDayKey != realDate.diaryDayKey {
                            let oldKey = existingQuote.createdAt.diaryDayKey
                            existingQuote.createdAt = realDate
                            DiaryManager.detachItem(
                                quoteID: existingQuote.id,
                                coverURL: existingQuote.coverImageURL,
                                fromDayKey: oldKey,
                                in: context
                            )
                            DiaryManager.recordQuoteSaved(existingQuote, in: context)
                            repairedCount += 1
                            touchedBook = true
                        }
                        continue
                    }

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
                        createdAt: quoteTimestamp
                    )
                    context.insert(quote)
                    existingQuotesByFP[fp] = quote
                    if parsedDate != nil {
                        DiaryManager.recordQuoteSaved(quote, in: context)
                    }
                    result.quotesAdded += 1
                    touchedBook = true
                }

                // Stamp or repair the book's Reading Diary activity using the real Kindle date (never fake today)
                if let realDate = parsedDate, (touchedBook || !highlights.isEmpty) {
                    // Move any previously mis-dated Kindle highlight activity for this book off its wrong day
                    for existingAct in allActivities where existingAct.source == .kindle && existingAct.kind == .highlight && existingAct.bookTitle == title {
                        if existingAct.activityDate.diaryDayKey != realDate.diaryDayKey {
                            let oldKey = existingAct.activityDate.diaryDayKey
                            existingAct.activityDate = realDate
                            existingAct.dedupFingerprint = BookReadingActivity.makeFingerprint(
                                source: .kindle,
                                kind: .highlight,
                                bookTitle: title,
                                dayKey: realDate.diaryDayKey
                            )
                            existingActivityFPs.insert(existingAct.dedupFingerprint)
                            DiaryManager.detachItem(
                                activityID: existingAct.id,
                                coverURL: existingAct.coverImageURL,
                                fromDayKey: oldKey,
                                in: context
                            )
                            DiaryManager.recordBookActivity(existingAct, in: context)
                        }
                    }

                    let actFP = BookReadingActivity.makeFingerprint(
                        source: .kindle,
                        kind: .highlight,
                        bookTitle: title,
                        dayKey: realDate.diaryDayKey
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
                            activityDate: realDate
                        )
                        context.insert(activity)
                        DiaryManager.recordBookActivity(activity, in: context)
                    }
                }
            }

            saveASINCatalog(asinCatalog)
            UserDefaults.standard.set(true, forKey: Self.hasEverSignedInKey)
            try? context.save()
            lastSyncedAt = Date()
            if result.quotesAdded > 0 {
                progressMessage = "Synced \(result.quotesAdded) new Kindle highlights across \(result.booksScanned) books."
            } else if repairedCount > 0 {
                progressMessage = "Moved \(repairedCount) Kindle highlights onto their real reading dates."
            } else {
                progressMessage = "All \(result.booksScanned) Kindle books are already up to date."
            }
        } catch {
            progressMessage = "Kindle sync failed: \(error.localizedDescription)"
        }

        return result
    }

    /// Removes Kindle quotes & highlight activities that were mistakenly stamped onto today's date
    /// during an earlier import (keeps the quotes safely in Quotes, just clears them from today's Diary
    /// so a clean re-sync can place them on their real dates).
    func clearKindleEntriesFromToday(in context: ModelContext) {
        let todayKey = Date().diaryDayKey
        let allQuotes = (try? context.fetch(FetchDescriptor<Quote>())) ?? []
        let allActivities = (try? context.fetch(FetchDescriptor<BookReadingActivity>())) ?? []

        var removedCount = 0
        for q in allQuotes where q.sourceKind == .kindle && q.diaryDayKey == todayKey {
            DiaryManager.detachItem(quoteID: q.id, coverURL: q.coverImageURL, fromDayKey: todayKey, in: context)
            // Shift createdAt to distantPast-sentinel (or 1 year back? No—delete? Keep quote in Quotes with nil-like old date? Better: delete the mis-dated Kindle quotes so Sync Highlights Now re-imports them cleanly with real dates!)
            context.delete(q)
            removedCount += 1
        }
        for act in allActivities where act.source == .kindle && act.diaryDayKey == todayKey {
            DiaryManager.detachItem(activityID: act.id, coverURL: act.coverImageURL, fromDayKey: todayKey, in: context)
            context.delete(act)
            removedCount += 1
        }

        try? context.save()
        progressMessage = removedCount > 0
            ? "Cleared \(removedCount) mis-dated Kindle items from today. Tap Sync Highlights Now to re-import on their real dates."
            : "No Kindle items found on today’s date."
    }

    private struct DatedKindleBook {
        var title: String
        var author: String
        var coverURL: String?
        var primaryHex: String
        var secondaryHex: String
        var date: Date
    }

    private func buildKnownKindleTimeline(in context: ModelContext) -> [DatedKindleBook] {
        var timeline: [DatedKindleBook] = []
        let activities = (try? context.fetch(FetchDescriptor<BookReadingActivity>())) ?? []
        for act in activities where act.source == .kindle && !Self.isGenericKindleTitle(act.bookTitle) {
            timeline.append(
                DatedKindleBook(
                    title: act.bookTitle,
                    author: act.bookAuthor,
                    coverURL: act.coverImageURL,
                    primaryHex: act.keyColorHex,
                    secondaryHex: act.secondaryColorHex,
                    date: act.activityDate
                )
            )
        }
        let quotes = (try? context.fetch(FetchDescriptor<Quote>())) ?? []
        for q in quotes where q.sourceKind == .kindle && !Self.isGenericKindleTitle(q.sourceTitle) {
            timeline.append(
                DatedKindleBook(
                    title: q.sourceTitle,
                    author: q.sourceAuthor,
                    coverURL: q.coverImageURL,
                    primaryHex: q.keyColorHex,
                    secondaryHex: q.secondaryColorHex,
                    date: q.createdAt
                )
            )
        }
        return timeline
    }

    private static func isGenericKindleTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || trimmed.caseInsensitiveCompare("Kindle Reading Session") == .orderedSame
            || trimmed.hasPrefix("Kindle Book (")
    }

    /// Matches a Kindle Reading Insights calendar day to the most likely Kindle book from the user's
    /// synced Kindle highlights/books (purely Kindle data, no Goodreads). Prefers a book whose
    /// annotation/access date is on or within 45 days after the reading day, then within 30 days before.
    private static func matchKindleBook(
        for day: Date,
        timeline: [DatedKindleBook]
    ) -> DatedKindleBook? {
        guard !timeline.isEmpty else { return nil }
        let cal = Calendar.current
        let targetDay = cal.startOfDay(for: day)

        // 1. Exact same day match
        if let exact = timeline.first(where: { cal.isDate($0.date, inSameDayAs: targetDay) }) {
            return exact
        }

        // 2. Closest Kindle book annotated on or up to 45 days AFTER this reading day
        let futureMatches = timeline.compactMap { item -> (DatedKindleBook, Int)? in
            let itemDay = cal.startOfDay(for: item.date)
            guard let diff = cal.dateComponents([.day], from: targetDay, to: itemDay).day,
                  diff >= 0, diff <= 45 else { return nil }
            return (item, diff)
        }
        if let bestFuture = futureMatches.min(by: { $0.1 < $1.1 }) {
            return bestFuture.0
        }

        // 3. Closest Kindle book annotated up to 30 days BEFORE this reading day
        let pastMatches = timeline.compactMap { item -> (DatedKindleBook, Int)? in
            let itemDay = cal.startOfDay(for: item.date)
            guard let diff = cal.dateComponents([.day], from: itemDay, to: targetDay).day,
                  diff >= 0, diff <= 30 else { return nil }
            return (item, diff)
        }
        if let bestPast = pastMatches.min(by: { $0.1 < $1.1 }) {
            return bestPast.0
        }

        return nil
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
            let fallbackTitle = featuredBook?["title"] ?? "Kindle Reading Session"
            let fallbackCover = featuredBook?["coverURL"]
            let fallbackPalette = await ColorExtractor.shared.palette(
                forImageURL: fallbackCover,
                fallbackHex: "#4E5B52"
            )

            let timeline = buildKnownKindleTimeline(in: context)
            let allActivities = (try? context.fetch(FetchDescriptor<BookReadingActivity>())) ?? []
            var existingFPs = Set(allActivities.map(\.dedupFingerprint))
            var upgradedCount = 0

            for rawDate in dateStrings {
                guard let parsed = Self.parseAmazonDate(rawDate) else { continue }
                let dayKey = parsed.diaryDayKey

                // If we already have a named Kindle book logged on this day, skip adding a duplicate session
                let hasNamedBookOnDay = allActivities.contains {
                    $0.source == .kindle && $0.diaryDayKey == dayKey && !Self.isGenericKindleTitle($0.bookTitle)
                }
                if hasNamedBookOnDay { continue }

                let matched = Self.matchKindleBook(for: parsed, timeline: timeline)
                let chosenTitle = matched?.title ?? fallbackTitle
                let chosenAuthor = matched?.author ?? (matched == nil ? "Kindle" : "")
                let chosenCover = matched?.coverURL ?? fallbackCover
                let chosenPrimary = matched?.primaryHex ?? fallbackPalette.primaryHex
                let chosenSecondary = matched?.secondaryHex ?? fallbackPalette.secondaryHex

                // Upgrade an existing generic "Kindle Reading Session" on this day if we now have a real book title
                if let generic = allActivities.first(where: {
                    $0.source == .kindle && $0.diaryDayKey == dayKey && Self.isGenericKindleTitle($0.bookTitle)
                }) {
                    if !Self.isGenericKindleTitle(chosenTitle) {
                        generic.bookTitle = chosenTitle
                        generic.bookAuthor = chosenAuthor
                        generic.coverImageURL = chosenCover
                        generic.keyColorHex = chosenPrimary
                        generic.secondaryColorHex = chosenSecondary
                        generic.dedupFingerprint = BookReadingActivity.makeFingerprint(
                            source: .kindle,
                            kind: .readingSession,
                            bookTitle: chosenTitle,
                            dayKey: dayKey
                        )
                        existingFPs.insert(generic.dedupFingerprint)
                        DiaryManager.recordBookActivity(generic, in: context)
                        upgradedCount += 1
                    }
                    continue
                }

                let fp = BookReadingActivity.makeFingerprint(
                    source: .kindle,
                    kind: .readingSession,
                    bookTitle: chosenTitle,
                    dayKey: dayKey
                )
                guard !existingFPs.contains(fp) else { continue }
                existingFPs.insert(fp)

                let activity = BookReadingActivity(
                    bookTitle: chosenTitle,
                    bookAuthor: chosenAuthor,
                    coverImageURL: chosenCover,
                    keyColorHex: chosenPrimary,
                    secondaryColorHex: chosenSecondary,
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
            if result.readingDaysAdded > 0 {
                let upgradeNote = upgradedCount > 0 ? " (upgraded \(upgradedCount) with book titles)" : ""
                progressMessage = "Stamped \(result.readingDaysAdded) Kindle reading days\(upgradeNote)."
            } else if upgradedCount > 0 {
                progressMessage = "Matched \(upgradedCount) Kindle reading days with book titles."
            } else {
                progressMessage = "No new Kindle reading days found on this page."
            }
        } catch {
            progressMessage = "Could not read Kindle Insights: \(error.localizedDescription)"
        }

        return result
    }

    // MARK: - Live Progress Tracking (read.amazon.com/kindle-library)

    /// Silently checks Kindle Cloud Reader in the background when the user opens Montaigne
    /// (throttled to once every 2 hours, and only after the user has signed into Kindle once).
    func checkLiveProgressInBackgroundIfNeeded(in context: ModelContext) {
        guard UserDefaults.standard.bool(forKey: Self.hasEverSignedInKey) else { return }
        guard !isSyncing else { return }
        let lastCheck = UserDefaults.standard.object(forKey: Self.lastLiveCheckKey) as? Date
        if let lastCheck, Date().timeIntervalSince(lastCheck) < 2 * 60 * 60 {
            return
        }
        UserDefaults.standard.set(Date(), forKey: Self.lastLiveCheckKey)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        wv.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

        let delegate = BackgroundProgressDelegate { [weak self] loadedWebView in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Wait briefly for Kindle Cloud Reader hydration if needed
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                _ = await self.syncLiveProgress(from: loadedWebView, in: context, silent: true)
                self.backgroundWebView = nil
                self.backgroundDelegate = nil
            }
        }
        wv.navigationDelegate = delegate
        self.backgroundWebView = wv
        self.backgroundDelegate = delegate
        wv.load(URLRequest(url: Self.cloudLibraryURL))
    }

    /// Reads the user's Kindle Cloud Library (`read.amazon.com/kindle-library`), updates the local
    /// ASIN→book catalog, compares reading % against the previous snapshot, and automatically logs
    /// today's Reading Diary entry for any book whose reading progress moved forward.
    func syncLiveProgress(from webView: WKWebView, in context: ModelContext, silent: Bool = false) async -> KindleSyncResult {
        guard !isSyncing else { return KindleSyncResult() }
        isSyncing = true
        if !silent {
            progressMessage = "Checking Kindle Cloud Reader progress…"
        }
        defer { isSyncing = false }

        var result = KindleSyncResult()

        guard let host = webView.url?.host?.lowercased(), host.contains("amazon.") else {
            if !silent {
                progressMessage = "Sign into read.amazon.com/kindle-library below, then tap Check Live Progress."
            }
            return result
        }

        do {
            let raw = try await webView.callAsyncJavaScript(
                Self.fetchCloudLibraryBodyJS,
                arguments: [:],
                in: nil,
                contentWorld: .page
            )
            guard let jsonStr = raw as? String,
                  let data = jsonStr.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(ScrapedLibraryPayload.self, from: data),
                  payload.signedIn,
                  !payload.books.isEmpty else {
                if !silent {
                    progressMessage = "Finish signing into Kindle Cloud Reader below, then tap Check Live Progress."
                }
                return result
            }

            UserDefaults.standard.set(true, forKey: Self.hasEverSignedInKey)
            UserDefaults.standard.set(Date(), forKey: Self.lastLiveCheckKey)
            result.booksScanned = payload.books.count

            var asinCatalog = loadASINCatalog()
            var snapshots = loadProgressSnapshots()
            let isInitialBaseline = snapshots.isEmpty
            let now = Date()
            let todayKey = now.diaryDayKey

            let allActivities = (try? context.fetch(FetchDescriptor<BookReadingActivity>())) ?? []
            var existingFPs = Set(allActivities.map(\.dedupFingerprint))
            var loggedTitles: [String] = []

            for book in payload.books {
                asinCatalog[book.asin] = KindleBookMeta(
                    title: book.title,
                    author: book.author,
                    coverURL: book.coverURL
                )

                guard let currentPct = book.percentRead else { continue }
                let previous = snapshots[book.asin]
                let delta = previous.map { currentPct - $0.percentRead } ?? 0

                // Save updated snapshot
                snapshots[book.asin] = KindleProgressSnapshot(
                    asin: book.asin,
                    title: book.title,
                    author: book.author,
                    coverURL: book.coverURL,
                    percentRead: currentPct,
                    lastSeenAt: now
                )

                // On subsequent checks (not the very first baseline), log any book whose % moved forward
                let isNewActiveBook = !isInitialBaseline && previous == nil && currentPct > 0 && currentPct < 100
                let advanced = !isInitialBaseline && delta > 0
                guard advanced || isNewActiveBook else { continue }

                let kind: BookActivityKind = currentPct >= 99 ? .finishedBook : .readingSession
                let fp = BookReadingActivity.makeFingerprint(
                    source: .kindle,
                    kind: kind,
                    bookTitle: book.title,
                    dayKey: todayKey
                )

                let noteText = delta > 0
                    ? "Kindle progress: \(currentPct)% (+\(delta)%)"
                    : "Kindle progress: \(currentPct)%"

                if let existingToday = allActivities.first(where: {
                    $0.source == .kindle && $0.diaryDayKey == todayKey && $0.bookTitle == book.title
                }) {
                    existingToday.notes = noteText
                    if currentPct >= 99 { existingToday.kind = .finishedBook }
                    loggedTitles.append("\(book.title) (\(currentPct)%)")
                    continue
                }

                guard !existingFPs.contains(fp) else { continue }
                existingFPs.insert(fp)

                let palette = await ColorExtractor.shared.palette(
                    forImageURL: book.coverURL,
                    fallbackHex: "#5B4A3E"
                )
                let activity = BookReadingActivity(
                    bookTitle: book.title,
                    bookAuthor: book.author,
                    coverImageURL: book.coverURL,
                    keyColorHex: palette.primaryHex,
                    secondaryColorHex: palette.secondaryHex,
                    source: .kindle,
                    kind: kind,
                    notes: noteText,
                    activityDate: now
                )
                context.insert(activity)
                DiaryManager.recordBookActivity(activity, in: context)
                result.readingDaysAdded += 1
                loggedTitles.append("\(book.title) (\(currentPct)%)")
            }

            saveASINCatalog(asinCatalog)
            saveProgressSnapshots(snapshots)
            try? context.save()
            lastSyncedAt = now

            if !silent {
                if isInitialBaseline {
                    let topBook = payload.books.first { ($0.percentRead ?? 0) > 0 && ($0.percentRead ?? 0) < 100 }
                    let topNote = topBook.map { " Currently reading: \($0.title) (\($0.percentRead ?? 0)%)." } ?? ""
                    progressMessage = "Saved progress baseline for \(payload.books.count) Kindle books.\(topNote) Future reading progress will auto-log to your Diary."
                } else if !loggedTitles.isEmpty {
                    progressMessage = "Logged today’s Kindle progress: \(loggedTitles.joined(separator: ", "))."
                } else {
                    progressMessage = "Checked \(payload.books.count) Kindle books — no new reading progress since last check."
                }
            }
        } catch {
            if !silent {
                progressMessage = "Live progress check failed: \(error.localizedDescription)"
            }
        }

        return result
    }

    // MARK: - Fallback File Importers (My Clippings.txt, Kindle HTML Export, Amazon ReadingSession CSV)

    func importKindleFile(from url: URL, in context: ModelContext) async -> KindleSyncResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            progressMessage = "Unable to read file."
            return KindleSyncResult()
        }

        let ext = url.pathExtension.lowercased()
        if ext == "csv" {
            return await importKindleReadingSessionsCSV(content, in: context)
        } else if ext == "html" || ext == "htm" {
            return importKindleNotebookHTML(content, in: context)
        } else {
            return importMyClippingsText(content, in: context)
        }
    }

    /// Imports Amazon's official Privacy Data Export Kindle CSV
    /// (`Kindle.Devices.ReadingSession.csv` or `reading-insights-sessions_with_adjustments.csv`).
    /// Resolves ASINs to real book titles & covers using the local Kindle Notebook ASIN catalog.
    func importKindleReadingSessionsCSV(_ content: String, in context: ModelContext) async -> KindleSyncResult {
        var result = KindleSyncResult()
        let rows = CSVParser.parse(content)
        guard rows.count > 1 else {
            progressMessage = "Kindle CSV appears empty."
            return result
        }

        let headers = rows[0].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\u{FEFF}", with: "")
                .lowercased()
        }

        func colIndex(_ candidates: [String]) -> Int? {
            for candidate in candidates {
                if let idx = headers.firstIndex(where: { $0 == candidate || $0.contains(candidate) }) {
                    return idx
                }
            }
            return nil
        }

        guard let dateIdx = colIndex(["start_timestamp", "start_time", "start_date", "reading_date", "timestamp", "date"]) else {
            progressMessage = "Could not find a timestamp/date column in this Kindle CSV."
            return result
        }

        let asinIdx = colIndex(["asin", "content_id", "product_asin"])
        let titleIdx = colIndex(["book_title", "product_name", "product name", "title", "book"])
        let authorIdx = colIndex(["author", "authors"])

        let asinCatalog = loadASINCatalog()
        let allActivities = (try? context.fetch(FetchDescriptor<BookReadingActivity>())) ?? []
        var existingFPs = Set(allActivities.map(\.dedupFingerprint))
        var seenBooks = Set<String>()
        var paletteCache: [String: (String, String)] = [:]

        for row in rows.dropFirst() {
            guard dateIdx < row.count else { continue }
            let rawDate = row[dateIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsedDate = Self.parseAmazonSessionTimestamp(rawDate) else { continue }

            let asin = (asinIdx.flatMap { $0 < row.count ? row[$0] : nil } ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .uppercased()
            let csvTitle = (titleIdx.flatMap { $0 < row.count ? row[$0] : nil } ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let csvAuthor = (authorIdx.flatMap { $0 < row.count ? row[$0] : nil } ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let catalogHit = asin.isEmpty ? nil : asinCatalog[asin]
            let title: String
            if !csvTitle.isEmpty {
                title = csvTitle
            } else if let meta = catalogHit {
                title = meta.title
            } else if !asin.isEmpty {
                title = "Kindle Book (\(asin))"
            } else {
                title = "Kindle Reading Session"
            }

            let author = !csvAuthor.isEmpty ? csvAuthor : (catalogHit?.author ?? "")
            let coverURL = catalogHit?.coverURL
            let dayKey = parsedDate.diaryDayKey
            seenBooks.insert(title)

            let fp = BookReadingActivity.makeFingerprint(
                source: .kindle,
                kind: .readingSession,
                bookTitle: title,
                dayKey: dayKey
            )
            guard !existingFPs.contains(fp) else { continue }
            existingFPs.insert(fp)

            let colors: (String, String)
            if let cached = paletteCache[title] {
                colors = cached
            } else {
                let palette = await ColorExtractor.shared.palette(forImageURL: coverURL, fallbackHex: "#5B4A3E")
                colors = (palette.primaryHex, palette.secondaryHex)
                paletteCache[title] = colors
            }

            // Upgrade any generic "Kindle Reading Session" already on this day
            if let generic = allActivities.first(where: {
                $0.source == .kindle && $0.diaryDayKey == dayKey && Self.isGenericKindleTitle($0.bookTitle)
            }), !Self.isGenericKindleTitle(title) {
                generic.bookTitle = title
                generic.bookAuthor = author
                generic.coverImageURL = coverURL
                generic.keyColorHex = colors.0
                generic.secondaryColorHex = colors.1
                generic.dedupFingerprint = fp
                DiaryManager.recordBookActivity(generic, in: context)
                result.readingDaysAdded += 1
                continue
            }

            let activity = BookReadingActivity(
                bookTitle: title,
                bookAuthor: author,
                coverImageURL: coverURL,
                keyColorHex: colors.0,
                secondaryColorHex: colors.1,
                source: .kindle,
                kind: .readingSession,
                activityDate: parsedDate
            )
            context.insert(activity)
            DiaryManager.recordBookActivity(activity, in: context)
            result.readingDaysAdded += 1
        }

        result.booksScanned = seenBooks.count
        try? context.save()
        lastSyncedAt = Date()
        progressMessage = "Imported \(result.readingDaysAdded) Kindle reading days across \(result.booksScanned) books from CSV."
        return result
    }

    private static func parseAmazonSessionTimestamp(_ raw: String) -> Date? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // Unix epoch seconds or milliseconds
        if let num = Double(cleaned), num > 1_000_000_000 {
            let seconds = num > 10_000_000_000 ? num / 1000.0 : num
            return Date(timeIntervalSince1970: seconds)
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: cleaned) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: cleaned) { return d }

        let extraFormats = [
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss Z",
            "yyyy-MM-dd"
        ]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in extraFormats {
            f.dateFormat = fmt
            if let d = f.date(from: cleaned) { return d }
        }
        return parseAmazonDate(cleaned)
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

            let parsedDate = Self.extractClippingsDate(from: meta)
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
                createdAt: parsedDate ?? Date()
            )
            context.insert(quote)
            if parsedDate != nil {
                DiaryManager.recordQuoteSaved(quote, in: context)
            }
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
        var cleaned = raw
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // Strip common Amazon notebook prefixes like "Last annotated on " or "Last accessed on "
        cleaned = cleaned.replacingOccurrences(
            of: #"^(?:last\s+(?:annotated|accessed|read)\s+on|added\s+on|annotated\s+on|on)\s*:?\s*"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        // Strip ordinal suffixes (1st, 2nd, 3rd, 4th -> 1, 2, 3, 4)
        cleaned = cleaned.replacingOccurrences(
            of: #"(\d)(?:st|nd|rd|th)\b"#,
            with: "$1",
            options: [.regularExpression, .caseInsensitive]
        )

        let formats = [
            "yyyy-MM-dd",
            "EEEE MMMM d, yyyy",
            "EEEE, MMMM d, yyyy",
            "EEEE, MMM d, yyyy",
            "EEEE MMM d, yyyy",
            "EEEE, MMMM d, yyyy h:mm:ss a",
            "EEEE, d MMMM yyyy HH:mm:ss",
            "EEEE, d MMMM yyyy",
            "MMMM d, yyyy",
            "MMM d, yyyy",
            "d MMMM yyyy",
            "d MMM yyyy",
            "M/d/yyyy"
        ]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            f.dateFormat = fmt
            if let d = f.date(from: cleaned) { return d }
        }

        // Fallback to Apple's natural-language date detector for locale/format variants
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) {
            let range = NSRange(cleaned.startIndex..., in: cleaned)
            if let match = detector.firstMatch(in: cleaned, options: [], range: range),
               let detectedDate = match.date {
                return detectedDate
            }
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

private final class BackgroundProgressDelegate: NSObject, WKNavigationDelegate {
    private let onReady: (WKWebView) -> Void
    private var didTrigger = false

    init(onReady: @escaping (WKWebView) -> Void) {
        self.onReady = onReady
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !didTrigger else { return }
        guard let url = webView.url,
              let host = url.host?.lowercased(),
              host.contains("read.amazon.") else { return }
        didTrigger = true
        onReady(webView)
    }
}
