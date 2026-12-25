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
        self.requiresSubscription = requiresSubscription
        self.hasUnviewedIssue = hasUnviewedIssue
        self.sortOrder = sortOrder
        self.issues = []
    }
}
