import Foundation
import SwiftData

enum OfflineDownloadState: String, Codable {
    case notDownloaded
    case queued
    case downloading
    case paused
    case downloaded
    case failed
}

@Model
final class Article {
    @Attribute(.unique) var id: UUID
    var url: String
    var title: String
    var author: String
    var publicationName: String
    var excerpt: String
    var coverImageURL: String?
    var keyColorHex: String
    var secondaryColorHex: String
    var publishedAt: Date?
    var savedAt: Date?
    var lastOpenedAt: Date?
    var readProgress: Double
    var isRead: Bool
    var isSaved: Bool
    var orderInIssue: Int
    var estimatedMinutes: Int
    var userNote: String?

    // Offline cache payload
    var offlineStateRaw: String
    var cachedReaderHTML: String?
    var cachedPlainText: String?
    var downloadedAt: Date?
    var downloadErrorMessage: String?

    var issue: IssuePlaylist?

    @Relationship(deleteRule: .nullify, inverse: \Quote.article)
    var quotes: [Quote]

    var offlineState: OfflineDownloadState {
        get { OfflineDownloadState(rawValue: offlineStateRaw) ?? .notDownloaded }
        set { offlineStateRaw = newValue.rawValue }
    }

    var isAvailableOffline: Bool {
        offlineState == .downloaded && !(cachedPlainText?.isEmpty ?? true)
    }

    var isInProgress: Bool {
        !isRead && (readProgress > 0.02 || lastOpenedAt != nil)
    }

    init(
        id: UUID = UUID(),
        url: String,
        title: String,
        author: String = "",
        publicationName: String,
        excerpt: String = "",
        coverImageURL: String? = nil,
        keyColorHex: String = "#9A6D53",
        secondaryColorHex: String = "#D6C3B3",
        publishedAt: Date? = nil,
        savedAt: Date? = nil,
        lastOpenedAt: Date? = nil,
        readProgress: Double = 0.0,
        isRead: Bool = false,
        isSaved: Bool = false,
        orderInIssue: Int = 0,
        estimatedMinutes: Int = 8,
        userNote: String? = nil,
        offlineState: OfflineDownloadState = .notDownloaded,
        cachedReaderHTML: String? = nil,
        cachedPlainText: String? = nil,
        issue: IssuePlaylist? = nil
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.author = author
        self.publicationName = publicationName
        self.excerpt = excerpt
        self.coverImageURL = coverImageURL
        self.keyColorHex = keyColorHex
        self.secondaryColorHex = secondaryColorHex
        self.publishedAt = publishedAt
        self.savedAt = savedAt
        self.lastOpenedAt = lastOpenedAt
        self.readProgress = readProgress
        self.isRead = isRead
        self.isSaved = isSaved
        self.orderInIssue = orderInIssue
        self.estimatedMinutes = estimatedMinutes
        self.userNote = userNote
        self.offlineStateRaw = offlineState.rawValue
        self.cachedReaderHTML = cachedReaderHTML
        self.cachedPlainText = cachedPlainText
        self.issue = issue
        self.quotes = []
    }
}
