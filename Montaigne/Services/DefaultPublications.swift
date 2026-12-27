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
                feedURL: "",
                homeURL: "https://www.newyorker.com/magazine",
                loginURL: nil,
                accentHex: "#5C4033",
                iconSystemName: "eyeglasses",
                requiresSubscription: false,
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

    /// Safely deletes an `IssuePlaylist` while preserving any articles the user attached quotes to.
    static func deleteIssue(_ issue: IssuePlaylist, in context: ModelContext) {
        for article in issue.articles {
            if !article.quotes.isEmpty {
                article.issue = nil
            } else {
                context.delete(article)
            }
        }
        issue.publication?.issues.removeAll { $0.id == issue.id }
        context.delete(issue)
    }

    /// Removes legacy paywalled `newyorker.com` RSS issues, any v1 `flipster-` issues,
    /// stray generic Flipster/EBSCO publications, and duplicate/undated fallback `sfpl-pdf-`
    /// New Yorker issues so only clean dated `sfpl-pdf-` New Yorker issues remain.
    static func migrateLegacyNewYorkerIfNeeded(in context: ModelContext) {
        let allPubs = (try? context.fetch(FetchDescriptor<Publication>())) ?? []
        let allIssues = (try? context.fetch(FetchDescriptor<IssuePlaylist>())) ?? []

        let nyPubs = allPubs.filter { $0.name.lowercased().contains("new yorker") }
        let canonical = nyPubs.first { $0.name.lowercased() == "the new yorker" } ?? nyPubs.first

        var changed = false

        if let canonical {
            if !canonical.feedURL.isEmpty || canonical.loginURL != nil || canonical.requiresSubscription {
                canonical.feedURL = ""
                canonical.loginURL = nil
                canonical.requiresSubscription = false
                changed = true
            }
        }

        let genericFlipsterNames: Set<String> = [
            "flipster", "ebsco", "ebscohost", "viewer", "sfpl", "magazine",
            "document", "print", "pdf", "untitled", "emagazine", "emagazines"
        ]

        // 1. Delete ALL v1 `flipster-` issues (any title/pub) and any non-`sfpl-pdf-` New Yorker issues
        var deletedIssueIDs: Set<UUID> = []
        for issue in allIssues {
            let lowerTitle = issue.title.lowercased()
            let lowerPub = issue.publication?.name.lowercased() ?? ""
            let isV1Flipster = issue.issueKey.hasPrefix("flipster-")
                || issue.subtitle.lowercased().contains("sfpl flipster")
            let isNewYorkerIssue = lowerTitle.contains("new yorker") || lowerPub.contains("new yorker")
            let isGenericFlipsterIssue = genericFlipsterNames.contains(lowerPub)
                || lowerTitle.hasPrefix("flipster ")
                || lowerTitle.hasPrefix("ebsco")
                || lowerTitle.hasPrefix("viewer ")

            if isV1Flipster || isGenericFlipsterIssue || (isNewYorkerIssue && !issue.issueKey.hasPrefix("sfpl-pdf-")) {
                deleteIssue(issue, in: context)
                deletedIssueIDs.insert(issue.id)
                changed = true
            } else if isNewYorkerIssue, let canonical, issue.publication?.id != canonical.id {
                // Re-home valid sfpl-pdf New Yorker issue onto canonical "The New Yorker"
                issue.publication?.issues.removeAll { $0.id == issue.id }
                issue.publication = canonical
                if !canonical.issues.contains(where: { $0.id == issue.id }) {
                    canonical.issues.append(issue)
                }
                changed = true
            }
        }

        // 2. Deduplicate remaining `sfpl-pdf-` New Yorker issues (e.g., old undated manual-print
        //    "December 2026 Issue (SFPL)" or duplicate UUID keys alongside "Dec 28, 2026 (SFPL)")
        let remainingNYIssues = allIssues
            .filter { !deletedIssueIDs.contains($0.id) }
            .filter {
                $0.title.lowercased().contains("new yorker")
                    || ($0.publication?.id == canonical?.id && canonical != nil)
            }
            .sorted { $0.publishedAt > $1.publishedAt }

        let specificDatePattern = #"(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+\d{1,2},?\s+\d{4}"#
        let hasSpecificDatedIssue = remainingNYIssues.contains {
            $0.title.range(of: specificDatePattern, options: [.regularExpression, .caseInsensitive]) != nil
        }

        var seenNormalizedTitles: Set<String> = []
        for issue in remainingNYIssues {
            let normTitle = issue.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hasSpecificDate = issue.title.range(of: specificDatePattern, options: [.regularExpression, .caseInsensitive]) != nil
            let looksLikeOldGenericFallback = !hasSpecificDate
                || normTitle.contains("issue (sfpl)")
                || normTitle.contains("current issue")

            if seenNormalizedTitles.contains(normTitle) || (hasSpecificDatedIssue && looksLikeOldGenericFallback) {
                deleteIssue(issue, in: context)
                deletedIssueIDs.insert(issue.id)
                changed = true
            } else {
                seenNormalizedTitles.insert(normTitle)
                // Normalize canonical issueKey if it still carries an old duplicate publication UUID
                if let canonical,
                   let range = issue.title.range(of: specificDatePattern, options: [.regularExpression, .caseInsensitive]) {
                    let expectedKey = "sfpl-pdf-\(canonical.id.uuidString)-\(issue.title[range].lowercased())"
                    if issue.issueKey != expectedKey {
                        issue.issueKey = expectedKey
                        changed = true
                    }
                }
            }
        }

        // 3. Remove duplicate "New Yorker, ..." or stray generic Flipster/EBSCO publications
        for pub in allPubs {
            if pub.id == canonical?.id { continue }
            let lowerName = pub.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let isDupNY = lowerName.contains("new yorker")
            let isStrayFlipsterPub = genericFlipsterNames.contains(lowerName)
                || ((pub.feedURL.lowercased().contains("flipster") || pub.feedURL.lowercased().contains("ebsco") || pub.homeURL.lowercased().contains("flipster"))
                    && pub.issues.allSatisfy { deletedIssueIDs.contains($0.id) })
            if isDupNY || isStrayFlipsterPub {
                context.delete(pub)
                changed = true
            }
        }

        if changed {
            try? context.save()
        }
    }
}
