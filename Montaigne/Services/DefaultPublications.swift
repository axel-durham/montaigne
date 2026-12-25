import Foundation
import SwiftData

/// Pre-configured curated publications matching the user's selected reading sources:
/// Substack, The Atlantic, The New York Times, and literary magazines.
@MainActor
enum DefaultPublications {

    static func seedIfNeeded(in context: ModelContext) {
        let existingCount = (try? context.fetchCount(FetchDescriptor<Publication>())) ?? 0
        guard existingCount == 0 else { return }

        let defaults: [Publication] = [
            Publication(
                name: "personal canon",
                shortName: "Canon",
                category: .substack,
                feedURL: "https://www.personalcanon.com/feed",
                homeURL: "https://www.personalcanon.com",
                loginURL: "https://substack.com/sign-in",
                accentHex: "#B85337",
                iconSystemName: "sparkles",
                requiresSubscription: false,
                sortOrder: 0
            ),
            Publication(
                name: "The Atlantic",
                shortName: "Atlantic",
                category: .magazine,
                feedURL: "https://www.theatlantic.com/feed/all/",
                homeURL: "https://www.theatlantic.com/magazine/",
                loginURL: "https://accounts.theatlantic.com/login/",
                accentHex: "#B52B27",
                iconSystemName: "text.book.closed",
                requiresSubscription: true,
                sortOrder: 1
            ),
            Publication(
                name: "NYT Magazine",
                shortName: "NYT Mag",
                category: .newspaper,
                feedURL: "https://rss.nytimes.com/services/xml/rss/nyt/Magazine.xml",
                homeURL: "https://www.nytimes.com/section/magazine",
                loginURL: "https://myaccount.nytimes.com/auth/login",
                accentHex: "#2A2B2E",
                iconSystemName: "newspaper",
                requiresSubscription: true,
                sortOrder: 2
            ),
            Publication(
                name: "NYT Books & Opinion",
                shortName: "NYT Books",
                category: .newspaper,
                feedURL: "https://rss.nytimes.com/services/xml/rss/nyt/Books.xml",
                homeURL: "https://www.nytimes.com/section/books/review",
                loginURL: "https://myaccount.nytimes.com/auth/login",
                accentHex: "#3C4B5C",
                iconSystemName: "books.vertical",
                requiresSubscription: true,
                sortOrder: 3
            ),
            Publication(
                name: "The New Yorker",
                shortName: "New Yorker",
                category: .literary,
                feedURL: "https://www.newyorker.com/feed/magazine",
                homeURL: "https://www.newyorker.com/magazine",
                loginURL: "https://www.newyorker.com/auth/login",
                accentHex: "#5C4033",
                iconSystemName: "eyeglasses",
                requiresSubscription: true,
                sortOrder: 4
            ),
            Publication(
                name: "The Paris Review",
                shortName: "Paris Rev",
                category: .literary,
                feedURL: "https://www.theparisreview.org/blog/feed/",
                homeURL: "https://www.theparisreview.org/current-issue",
                loginURL: "https://www.theparisreview.org/account",
                accentHex: "#3D5A80",
                iconSystemName: "pencil.and.outline",
                requiresSubscription: true,
                sortOrder: 5
            ),
            Publication(
                name: "Bookforum",
                shortName: "Bookforum",
                category: .literary,
                feedURL: "https://www.bookforum.com/rss",
                homeURL: "https://www.bookforum.com/print",
                loginURL: "https://www.bookforum.com/login",
                accentHex: "#6B4E71",
                iconSystemName: "book",
                requiresSubscription: true,
                sortOrder: 6
            ),
            Publication(
                name: "NY Review of Books",
                shortName: "NYRB",
                category: .literary,
                feedURL: "https://www.nybooks.com/feed/",
                homeURL: "https://www.nybooks.com/issues/",
                loginURL: "https://www.nybooks.com/account/login/",
                accentHex: "#4F5D3A",
                iconSystemName: "scroll",
                requiresSubscription: true,
                sortOrder: 7
            )
        ]

        for pub in defaults {
            context.insert(pub)
        }
        try? context.save()
    }
}
