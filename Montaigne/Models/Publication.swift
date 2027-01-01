import Foundation
import SwiftData

enum PublicationCategory: String, Codable, CaseIterable, Identifiable {
    case substack = "Substack"
    case magazine = "Magazine"
    case newspaper = "Newspaper"
    case literary = "Literary"

    var id: String { rawValue }
}

@Model
final class Publication {
    @Attribute(.unique) var id: UUID
    var name: String
    var shortName: String
    var categoryRaw: String
    var feedURL: String
    var homeURL: String
    var loginURL: String?
    var accentHex: String
    var iconSystemName: String
    var logoImageURL: String?
    var requiresSubscription: Bool
    var lastRefreshedAt: Date?
    var hasUnviewedIssue: Bool
    var sortOrder: Int
    var isPinned: Bool?
    var substackHandle: String?

    @Relationship(deleteRule: .cascade, inverse: \IssuePlaylist.publication)
    var issues: [IssuePlaylist]

    var category: PublicationCategory {
        get { PublicationCategory(rawValue: categoryRaw) ?? .magazine }
        set { categoryRaw = newValue.rawValue }
    }

    var pinned: Bool {
        get { isPinned ?? false }
        set { isPinned = newValue }
    }

    var latestIssue: IssuePlaylist? {
        let sorted = issues.sorted { $0.publishedAt > $1.publishedAt }
        return sorted.first { !$0.articles.isEmpty } ?? sorted.first
    }

    var unreadArticleCount: Int {
        latestIssue?.articles.filter { !$0.isRead }.count ?? 0
    }

    var latestContentDate: Date {
        if let latestArtDate = latestIssue?.articles.compactMap(\.publishedAt).max() {
            return latestArtDate
        }
        return latestIssue?.publishedAt ?? .distantPast
    }

    var isNewMagazineIssue: Bool {
        category != .substack && hasUnviewedIssue && unreadArticleCount > 0
    }

    /// Best available avatar URL for the publication: prefers the publication's own logo
    /// (from Substack API, writer profile photo, or RSS `<image><url>`), falling back to a crisp 128px favicon.
    var resolvedAvatarURL: URL? {
        if let logo = logoImageURL, !logo.isEmpty,
           !logo.lowercased().contains("nyt_logo_rss"),
           !logo.lowercased().contains("250x40"),
           let url = URL(string: logo) {
            return url
        }
        let host = URL(string: homeURL)?.host ?? URL(string: feedURL)?.host
        guard let host, !host.isEmpty else { return nil }
        return URL(string: "https://www.google.com/s2/favicons?domain=\(host)&sz=128")
    }

    init(
        id: UUID = UUID(),
        name: String,
        shortName: String,
        category: PublicationCategory,
        feedURL: String,
        homeURL: String,
        loginURL: String? = nil,
        accentHex: String = "#8C5A3C",
        iconSystemName: String = "book.pages",
        logoImageURL: String? = nil,
        requiresSubscription: Bool = false,
        hasUnviewedIssue: Bool = true,
        sortOrder: Int = 0,
        isPinned: Bool? = nil,
        substackHandle: String? = nil
    ) {
        self.id = id
        self.name = name
        self.shortName = shortName
        self.categoryRaw = category.rawValue
        self.feedURL = feedURL
        self.homeURL = homeURL
        self.loginURL = loginURL
        self.accentHex = accentHex
        self.iconSystemName = iconSystemName
        self.logoImageURL = logoImageURL
        self.requiresSubscription = requiresSubscription
        self.hasUnviewedIssue = hasUnviewedIssue
        self.sortOrder = sortOrder
        self.isPinned = isPinned
        self.substackHandle = substackHandle
        self.issues = []
    }
}
