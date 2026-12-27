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

    @Relationship(deleteRule: .cascade, inverse: \IssuePlaylist.publication)
    var issues: [IssuePlaylist]

    var category: PublicationCategory {
        get { PublicationCategory(rawValue: categoryRaw) ?? .magazine }
        set { categoryRaw = newValue.rawValue }
    }

    /// Best available avatar URL for the publication: prefers the publication's own logo
    /// (from Substack API or RSS `<image><url>`), falling back to a crisp 128px favicon.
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
        sortOrder: Int = 0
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
        self.issues = []
    }
}
