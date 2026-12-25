import Foundation
import SwiftData

@Model
final class IssuePlaylist {
    @Attribute(.unique) var id: UUID
    var title: String
    var subtitle: String
    var issueKey: String
    var publishedAt: Date
    var coverImageURL: String?
    var accentHex: String
    var isSavedToLibrary: Bool
    var publication: Publication?

    @Relationship(deleteRule: .cascade, inverse: \Article.issue)
    var articles: [Article]

    var sortedArticles: [Article] {
        articles.sorted { lhs, rhs in
            if lhs.orderInIssue != rhs.orderInIssue {
                return lhs.orderInIssue < rhs.orderInIssue
            }
            return (lhs.publishedAt ?? .distantPast) > (rhs.publishedAt ?? .distantPast)
        }
    }

    var readCount: Int {
        articles.filter(\.isRead).count
    }

    var offlineCount: Int {
        articles.filter(\.isAvailableOffline).count
    }

    var completionRatio: Double {
        guard !articles.isEmpty else { return 0 }
        return Double(readCount) / Double(articles.count)
    }

    init(
        id: UUID = UUID(),
        title: String,
        subtitle: String = "",
        issueKey: String,
        publishedAt: Date = Date(),
        coverImageURL: String? = nil,
        accentHex: String = "#7D5A4F",
        isSavedToLibrary: Bool = false,
        publication: Publication? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.issueKey = issueKey
        self.publishedAt = publishedAt
        self.coverImageURL = coverImageURL
        self.accentHex = accentHex
        self.isSavedToLibrary = isSavedToLibrary
        self.publication = publication
        self.articles = []
    }
}
