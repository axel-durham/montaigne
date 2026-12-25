import Foundation
import SwiftData

/// Syncs reading history from Goodreads (live RSS shelf feeds + CSV export) and
/// Margins (Book Tracker CSV export + Margins Markdown highlight exports) into Montaigne's Reading Diary and Quotes.
@MainActor
final class BookTrackerSyncService: ObservableObject {
    static let shared = BookTrackerSyncService()

    @Published var isSyncing = false
    @Published var statusMessage: String?

    struct SyncSummary {
        var activitiesAdded: Int = 0
        var quotesAdded: Int = 0
    }

    // MARK: - Goodreads Live RSS Shelf Sync

    /// Extracts numeric Goodreads user ID from either a raw ID ("12345678")
    /// or a profile URL ("https://www.goodreads.com/user/show/12345678-jane").
    static func extractGoodreadsUserID(from input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.allSatisfy(\.isNumber) {
            return trimmed
        }
        let pattern = #"user/show/(\d+)"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
           let range = Range(match.range(at: 1), in: trimmed) {
            return String(trimmed[range])
        }
        return nil
    }

    func syncGoodreadsRSS(userIDInput: String, in context: ModelContext) async -> SyncSummary {
        guard let userID = Self.extractGoodreadsUserID(from: userIDInput) else {
            statusMessage = "Enter a valid Goodreads User ID or profile URL."
            return SyncSummary()
        }

        isSyncing = true
        statusMessage = "Fetching Goodreads shelves..."
        defer { isSyncing = false }

        var summary = SyncSummary()
        let shelves = ["currently-reading", "read"]
        let existingFingerprints = fetchExistingActivityFingerprints(in: context)
        var seen = existingFingerprints

        for shelf in shelves {
            guard let url = URL(string: "https://www.goodreads.com/review/list_rss/\(userID)?shelf=\(shelf)") else {
                continue
            }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                let books = GoodreadsRSSParser.parse(data: data)

                for book in books {
                    let kind: BookActivityKind = (shelf == "read") ? .finishedBook : .startedBook
                    let date = book.readAt ?? book.dateAdded ?? Date()
                    let fp = BookReadingActivity.makeFingerprint(
                        source: .goodreads,
                        kind: kind,
                        bookTitle: book.title,
                        dayKey: date.diaryDayKey
                    )
                    guard !seen.contains(fp) else { continue }
                    seen.insert(fp)

                    let activity = BookReadingActivity(
                        bookTitle: book.title,
                        bookAuthor: book.author,
                        coverImageURL: book.coverURL,
                        keyColorHex: "#6D5441",
                        source: .goodreads,
                        kind: kind,
                        shelfName: shelf,
                        rating: book.rating,
                        notes: book.review,
                        activityDate: date
                    )
                    context.insert(activity)
                    DiaryManager.recordBookActivity(activity, in: context)
                    summary.activitiesAdded += 1

                    if let cover = book.coverURL {
                        Task {
                            let palette = await ColorExtractor.shared.palette(forImageURL: cover, fallbackHex: "#6D5441")
                            await MainActor.run {
                                activity.keyColorHex = palette.primaryHex
                                activity.secondaryColorHex = palette.secondaryHex
                            }
                        }
                    }
                }
            } catch {
                statusMessage = "Goodreads error (\(shelf)): \(error.localizedDescription)"
            }
        }

        try? context.save()
        statusMessage = summary.activitiesAdded > 0
            ? "Synced \(summary.activitiesAdded) Goodreads books to your Reading Diary."
            : "Goodreads is up to date."
        return summary
    }

    // MARK: - Goodreads & Margins CSV Export Import

    func importBookTrackerCSV(
        from fileURL: URL,
        source: BookActivitySource,
        in context: ModelContext
    ) async -> SyncSummary {
        var summary = SyncSummary()
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }

        guard let raw = try? String(contentsOf: fileURL, encoding: .utf8) else {
            statusMessage = "Could not read CSV file."
            return summary
        }

        let rows = CSVParser.parse(raw)
        guard let header = rows.first else { return summary }
        let normalizedHeaders = header.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }

        func columnIndex(_ names: [String]) -> Int? {
            for candidate in names {
                if let idx = normalizedHeaders.firstIndex(of: candidate) {
                    return idx
                }
            }
            return nil
        }

        guard let titleIdx = columnIndex(["title", "book title", "name"]) else {
            statusMessage = "CSV is missing a Title column."
            return summary
        }
        let authorIdx = columnIndex(["author", "authors", "author l-f"])
        let dateReadIdx = columnIndex(["date read", "finished at", "date finished", "read date"])
        let dateAddedIdx = columnIndex(["date added", "started at", "date started", "created at"])
        let shelfIdx = columnIndex(["exclusive shelf", "shelf", "status", "reading status"])
        let ratingIdx = columnIndex(["my rating", "rating"])
        let reviewIdx = columnIndex(["my review", "notes", "review"])
        let coverIdx = columnIndex(["cover", "cover url", "image url", "thumbnail"])

        var seen = fetchExistingActivityFingerprints(in: context)

        for row in rows.dropFirst() {
            guard titleIdx < row.count else { continue }
            let title = row[titleIdx].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }

            let author = authorIdx.flatMap { $0 < row.count ? row[$0] : nil } ?? ""
            let shelf = shelfIdx.flatMap { $0 < row.count ? row[$0].lowercased() : nil } ?? ""
            let dateReadStr = dateReadIdx.flatMap { $0 < row.count ? row[$0] : nil } ?? ""
            let dateAddedStr = dateAddedIdx.flatMap { $0 < row.count ? row[$0] : nil } ?? ""
            let rating = ratingIdx.flatMap { $0 < row.count ? Int(row[$0]) : nil }
            let review = reviewIdx.flatMap { $0 < row.count ? row[$0] : nil } ?? ""
            let cover = coverIdx.flatMap { $0 < row.count ? row[$0] : nil }

            let parsedReadDate = Self.parseFlexibleDate(dateReadStr)
            let parsedAddedDate = Self.parseFlexibleDate(dateAddedStr)
            guard let activityDate = parsedReadDate ?? parsedAddedDate else { continue }

            let kind: BookActivityKind = (parsedReadDate != nil || shelf == "read" || shelf == "finished")
                ? .finishedBook
                : .startedBook

            let fp = BookReadingActivity.makeFingerprint(
                source: source,
                kind: kind,
                bookTitle: title,
                dayKey: activityDate.diaryDayKey
            )
            guard !seen.contains(fp) else { continue }
            seen.insert(fp)

            let activity = BookReadingActivity(
                bookTitle: title,
                bookAuthor: author,
                coverImageURL: (cover?.hasPrefix("http") == true) ? cover : nil,
                keyColorHex: source == .margins ? "#5A6B5C" : "#6D5441",
                source: source,
                kind: kind,
                shelfName: shelf,
                rating: (rating ?? 0) > 0 ? rating : nil,
                notes: review,
                activityDate: activityDate
            )
            context.insert(activity)
            DiaryManager.recordBookActivity(activity, in: context)
            summary.activitiesAdded += 1
        }

        try? context.save()
        statusMessage = "Imported \(summary.activitiesAdded) books from \(source.rawValue) CSV."
        return summary
    }

    // MARK: - Margins Markdown Highlights Import (.md)

    func importMarginsMarkdown(from fileURL: URL, in context: ModelContext) async -> SyncSummary {
        var summary = SyncSummary()
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }

        guard let markdown = try? String(contentsOf: fileURL, encoding: .utf8) else {
            statusMessage = "Could not read Markdown file."
            return summary
        }

        let lines = markdown.components(separatedBy: .newlines)
        var currentTitle = fileURL.deletingPathExtension().lastPathComponent
        var currentAuthor = ""
        var existingQuoteFPs = Set((try? context.fetch(FetchDescriptor<Quote>()))?.map(\.dedupFingerprint) ?? [])

        var bufferQuote = ""
        var bufferNote = ""

        func flushQuote() {
            let trimmed = bufferQuote.trimmingCharacters(in: .whitespacesAndNewlines)
            defer {
                bufferQuote = ""
                bufferNote = ""
            }
            guard trimmed.count >= 8 else { return }

            let fp = Quote.makeFingerprint(text: trimmed, sourceTitle: currentTitle, sourceKind: .kindle)
            guard !existingQuoteFPs.contains(fp) else { return }
            existingQuoteFPs.insert(fp)

            let quote = Quote(
                text: trimmed,
                note: bufferNote,
                sourceTitle: currentTitle,
                sourceAuthor: currentAuthor,
                publicationName: "Margins",
                keyColorHex: "#4F6B5D",
                secondaryColorHex: "#C9D6CE",
                sourceKind: .kindle,
                createdAt: Date()
            )
            context.insert(quote)
            DiaryManager.recordQuoteSaved(quote, in: context)
            summary.quotesAdded += 1
        }

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("# ") {
                flushQuote()
                currentTitle = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if line.lowercased().hasPrefix("author:") || line.hasPrefix("## ") {
                currentAuthor = line
                    .replacingOccurrences(of: "## ", with: "")
                    .replacingOccurrences(of: "Author:", with: "", options: .caseInsensitive)
                    .trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("> ") {
                if !bufferQuote.isEmpty { bufferQuote += " " }
                bufferQuote += String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if line.lowercased().hasPrefix("note:") || line.hasPrefix("- ") {
                if !bufferQuote.isEmpty {
                    bufferNote += line
                        .replacingOccurrences(of: "Note:", with: "", options: .caseInsensitive)
                        .replacingOccurrences(of: "- ", with: "")
                        .trimmingCharacters(in: .whitespaces)
                }
            } else if line.isEmpty && !bufferQuote.isEmpty {
                flushQuote()
            }
        }
        flushQuote()

        try? context.save()
        statusMessage = "Imported \(summary.quotesAdded) highlights from Margins Markdown."
        return summary
    }

    private func fetchExistingActivityFingerprints(in context: ModelContext) -> Set<String> {
        let all = (try? context.fetch(FetchDescriptor<BookReadingActivity>())) ?? []
        return Set(all.map(\.dedupFingerprint))
    }

    nonisolated static func parseFlexibleDate(_ raw: String) -> Date? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let formats = [
            "yyyy/MM/dd",
            "yyyy-MM-dd",
            "MM/dd/yyyy",
            "MMM d, yyyy",
            "MMMM d, yyyy",
            "EEE, dd MMM yyyy HH:mm:ss Z"
        ]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in formats {
            f.dateFormat = fmt
            if let d = f.date(from: cleaned) { return d }
        }
        return ISO8601DateFormatter().date(from: cleaned)
    }
}

// MARK: - Goodreads RSS Parser

private struct GoodreadsRSSBook {
    var title: String
    var author: String
    var coverURL: String?
    var readAt: Date?
    var dateAdded: Date?
    var rating: Int?
    var review: String
}

private final class GoodreadsRSSParser: NSObject, XMLParserDelegate {
    private var books: [GoodreadsRSSBook] = []
    private var insideItem = false
    private var currentTag = ""

    private var title = ""
    private var author = ""
    private var coverURL = ""
    private var readAtStr = ""
    private var dateAddedStr = ""
    private var ratingStr = ""
    private var review = ""

    static func parse(data: Data) -> [GoodreadsRSSBook] {
        let delegate = GoodreadsRSSParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.books
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentTag = elementName.lowercased()
        if currentTag == "item" {
            insideItem = true
            title = ""
            author = ""
            coverURL = ""
            readAtStr = ""
            dateAddedStr = ""
            ratingStr = ""
            review = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideItem else { return }
        append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard insideItem, let s = String(data: CDATABlock, encoding: .utf8) else { return }
        append(s)
    }

    private func append(_ str: String) {
        switch currentTag {
        case "title": title += str
        case "author_name": author += str
        case "book_large_image_url", "book_medium_image_url", "book_image_url":
            if coverURL.isEmpty { coverURL += str }
        case "user_read_at": readAtStr += str
        case "user_date_added": dateAddedStr += str
        case "user_rating": ratingStr += str
        case "user_review": review += str
        default: break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elementName.lowercased() == "item" {
            insideItem = false
            let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty {
                let cleanCover = coverURL.trimmingCharacters(in: .whitespacesAndNewlines)
                let parsedRating = Int(ratingStr.trimmingCharacters(in: .whitespacesAndNewlines))
                books.append(
                    GoodreadsRSSBook(
                        title: cleanTitle,
                        author: author.trimmingCharacters(in: .whitespacesAndNewlines),
                        coverURL: cleanCover.hasPrefix("http") ? cleanCover : nil,
                        readAt: BookTrackerSyncService.parseFlexibleDate(readAtStr),
                        dateAdded: BookTrackerSyncService.parseFlexibleDate(dateAddedStr),
                        rating: (parsedRating ?? 0) > 0 ? parsedRating : nil,
                        review: FeedService.stripHTML(review)
                    )
                )
            }
        }
        currentTag = ""
    }
}

// MARK: - RFC 4180 CSV Parser

enum CSVParser {
    static func parse(_ content: String) -> [[String]] {
        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false

        let chars = Array(content)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        currentField.append("\"")
                        i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    currentField.append(c)
                }
            } else {
                if c == "\"" {
                    inQuotes = true
                } else if c == "," {
                    currentRow.append(currentField)
                    currentField = ""
                } else if c == "\n" || c == "\r" {
                    if c == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" {
                        i += 1
                    }
                    currentRow.append(currentField)
                    if !currentRow.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                        rows.append(currentRow)
                    }
                    currentRow = []
                    currentField = ""
                } else {
                    currentField.append(c)
                }
            }
            i += 1
        }
        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField)
            rows.append(currentRow)
        }
        return rows
    }
}
