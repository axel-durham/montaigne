import Foundation
import SwiftData

enum BookActivitySource: String, Codable, CaseIterable {
    case kindle = "Kindle"
    case goodreads = "Goodreads"
    case margins = "Margins"
}

enum BookActivityKind: String, Codable {
    case readingSession = "Read on Kindle"
    case startedBook = "Started Reading"
    case finishedBook = "Finished Book"
    case highlight = "Book Highlight"
}

@Model
final class BookReadingActivity {
    @Attribute(.unique) var id: UUID
    var dedupFingerprint: String
    var bookTitle: String
    var bookAuthor: String
    var coverImageURL: String?
    var keyColorHex: String
    var secondaryColorHex: String
    var sourceRaw: String
    var kindRaw: String
    var shelfName: String
    var rating: Int?
    var notes: String
    var activityDate: Date
    var diaryDayKey: String

    var source: BookActivitySource {
        get { BookActivitySource(rawValue: sourceRaw) ?? .kindle }
        set { sourceRaw = newValue.rawValue }
    }

    var kind: BookActivityKind {
        get { BookActivityKind(rawValue: kindRaw) ?? .readingSession }
        set { kindRaw = newValue.rawValue }
    }

    init(
        id: UUID = UUID(),
        bookTitle: String,
        bookAuthor: String = "",
        coverImageURL: String? = nil,
        keyColorHex: String = "#7E6248",
        secondaryColorHex: String = "#D5C3B0",
        source: BookActivitySource,
        kind: BookActivityKind,
        shelfName: String = "",
        rating: Int? = nil,
        notes: String = "",
        activityDate: Date = Date()
    ) {
        self.id = id
        self.bookTitle = bookTitle
        self.bookAuthor = bookAuthor
        self.coverImageURL = coverImageURL
        self.keyColorHex = keyColorHex
        self.secondaryColorHex = secondaryColorHex
        self.sourceRaw = source.rawValue
        self.kindRaw = kind.rawValue
        self.shelfName = shelfName
        self.rating = rating
        self.notes = notes
        self.activityDate = activityDate
        self.diaryDayKey = activityDate.diaryDayKey
        self.dedupFingerprint = BookReadingActivity.makeFingerprint(
            source: source,
            kind: kind,
            bookTitle: bookTitle,
            dayKey: activityDate.diaryDayKey
        )
    }

    static func makeFingerprint(
        source: BookActivitySource,
        kind: BookActivityKind,
        bookTitle: String,
        dayKey: String
    ) -> String {
        let cleanTitle = bookTitle.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(source.rawValue)|\(kind.rawValue)|\(cleanTitle)|\(dayKey)"
    }
}
