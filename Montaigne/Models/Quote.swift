import Foundation
import SwiftData

enum QuoteSourceKind: String, Codable, CaseIterable {
    case article = "Article"
    case substack = "Substack"
    case kindle = "Kindle"
}

@Model
final class Quote {
    @Attribute(.unique) var id: UUID
    var text: String
    var note: String
    var sourceTitle: String
    var sourceAuthor: String
    var publicationName: String
    var sourceURL: String?
    var coverImageURL: String?
    var keyColorHex: String
    var secondaryColorHex: String
    var sourceKindRaw: String
    var kindleLocation: String?
    var dedupFingerprint: String
    var createdAt: Date
    var diaryDayKey: String

    var article: Article?

    var sourceKind: QuoteSourceKind {
        get { QuoteSourceKind(rawValue: sourceKindRaw) ?? .article }
        set { sourceKindRaw = newValue.rawValue }
    }

    init(
        id: UUID = UUID(),
        text: String,
        note: String = "",
        sourceTitle: String,
        sourceAuthor: String = "",
        publicationName: String,
        sourceURL: String? = nil,
        coverImageURL: String? = nil,
        keyColorHex: String = "#8F5D47",
        secondaryColorHex: String = "#D6BFA9",
        sourceKind: QuoteSourceKind = .article,
        kindleLocation: String? = nil,
        createdAt: Date = Date(),
        article: Article? = nil
    ) {
        self.id = id
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sourceTitle = sourceTitle
        self.sourceAuthor = sourceAuthor
        self.publicationName = publicationName
        self.sourceURL = sourceURL
        self.coverImageURL = coverImageURL
        self.keyColorHex = keyColorHex
        self.secondaryColorHex = secondaryColorHex
        self.sourceKindRaw = sourceKind.rawValue
        self.kindleLocation = kindleLocation
        self.createdAt = createdAt
        self.diaryDayKey = createdAt.diaryDayKey
        self.article = article
        self.dedupFingerprint = Quote.makeFingerprint(
            text: text,
            sourceTitle: sourceTitle,
            sourceKind: sourceKind
        )
    }

    static func makeFingerprint(text: String, sourceTitle: String, sourceKind: QuoteSourceKind) -> String {
        let normalizedText = text
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let normalizedTitle = sourceTitle
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(sourceKind.rawValue)|\(normalizedTitle)|\(normalizedText.prefix(180))"
    }

    var shareableText: String {
        var lines = ["“\(text)”"]
        var attribution: [String] = []
        if !sourceAuthor.isEmpty { attribution.append(sourceAuthor) }
        if !sourceTitle.isEmpty { attribution.append(sourceTitle) }
        if !publicationName.isEmpty && publicationName != sourceTitle {
            attribution.append(publicationName)
        }
        if !attribution.isEmpty {
            lines.append("— " + attribution.joined(separator: ", "))
        }
        if let sourceURL, !sourceURL.isEmpty {
            lines.append(sourceURL)
        }
        return lines.joined(separator: "\n")
    }
}
