import SwiftData
import SwiftUI

@main
struct MontaigneApp: App {
    let modelContainer: ModelContainer

    init() {
        let schema = Schema([
            Publication.self,
            IssuePlaylist.self,
            Article.self,
            Quote.self,
            DiaryEntry.self,
            ReadingList.self
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            self.modelContainer = container
            Task { @MainActor in
                DefaultPublications.seedIfNeeded(in: container.mainContext)
                DefaultPublications.migrateLegacyNewYorkerIfNeeded(in: container.mainContext)
                DefaultPublications.ensureAsteriskPublicationIfNeeded(in: container.mainContext)
                DefaultPublications.ensureEmptySetPublicationIfNeeded(in: container.mainContext)
                ReadingListManager.seedDefaultListIfNeeded(in: container.mainContext)
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--uitest-seed-substack-writer") {
                    Self.seedUITestSubstackWriterIfNeeded(in: container.mainContext)
                }
                if ProcessInfo.processInfo.arguments.contains("--uitest-reparse-all-sfpl") {
                    await Self.reparseAllCachedSFPLForUITest(in: container.mainContext)
                } else if let magArg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--reparse-sfpl=") }) {
                    let targetMag = String(magArg.dropFirst("--reparse-sfpl=".count)).lowercased()
                    for item in FlipsterImportService.shared.cachedFlipsterPDFs()
                    where item.name.lowercased().contains(targetMag) {
                        _ = await FlipsterImportService.shared.reparseCachedPDF(
                            at: item.url,
                            magazineName: item.name,
                            in: container.mainContext
                        )
                    }
                }
                #endif
            }
        } catch {
            fatalError("Failed to initialize Montaigne SwiftData container: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootTabView()
        }
        .modelContainer(modelContainer)
    }

    #if DEBUG
    @MainActor
    private static func seedUITestSubstackWriterIfNeeded(in context: ModelContext) {
        let allPubs = (try? context.fetch(FetchDescriptor<Publication>())) ?? []
        for pub in allPubs {
            pub.hasUnviewedIssue = true
        }
        if let existing = allPubs.first(where: { $0.substackHandle == "coreyrobin" }) {
            for issue in existing.issues {
                for art in issue.articles {
                    art.isRead = false
                    art.readProgress = 0
                }
            }
            try? context.save()
            return
        }
        let writer = Publication(
            name: "Corey Robin",
            shortName: "Corey",
            category: .substack,
            feedURL: "https://coreyrobin.substack.com/feed",
            homeURL: "https://substack.com/@coreyrobin",
            loginURL: "https://substack.com/sign-in",
            accentHex: "#D96A32",
            iconSystemName: "person.fill",
            requiresSubscription: false,
            hasUnviewedIssue: true,
            sortOrder: 99,
            substackHandle: "coreyrobin"
        )
        let issue = IssuePlaylist(
            title: "Corey Robin · Recent Posts",
            subtitle: "1 link",
            issueKey: "\(writer.id.uuidString)-substack-posts",
            publishedAt: Date(),
            accentHex: "#D96A32",
            publication: writer
        )
        let post = Article(
            url: "https://substack.com/@coreyrobin/note/c-380479296",
            title: "Notes on Political Economy and Personal Software",
            author: "Corey Robin",
            publicationName: "Corey Robin",
            excerpt: "A reflection on independent publishing and reading habits.",
            keyColorHex: "#D96A32",
            publishedAt: Date(),
            orderInIssue: 0,
            estimatedMinutes: 4,
            offlineState: .downloaded,
            cachedPlainText: "A reflection on independent publishing and reading habits.\n\nWhen writers publish directly from personal profiles on Substack, readers should be able to read them right alongside magazines.",
            issue: issue
        )
        context.insert(writer)
        context.insert(issue)
        context.insert(post)
        writer.issues.append(issue)
        issue.articles.append(post)
        try? context.save()
    }

    @MainActor
    private static func reparseAllCachedSFPLForUITest(in context: ModelContext) async {
        // Remove any accidental UUID-named publication from earlier test runs
        let allPubs = (try? context.fetch(FetchDescriptor<Publication>())) ?? []
        for pub in allPubs where pub.name.lowercased().hasPrefix("sfpl pdf ") {
            for issue in pub.issues {
                DefaultPublications.deleteIssue(issue, in: context)
            }
            context.delete(pub)
        }

        // Re-strip cached Substack/RSS HTML so MentionToDOM & <figure> improvements take effect immediately
        let allArticles = (try? context.fetch(FetchDescriptor<Article>())) ?? []
        for art in allArticles {
            if !FlipsterImportService.isSFPLArticle(art),
               let html = art.cachedReaderHTML, html.count > 200 {
                let updated = FeedService.stripHTML(html)
                if !updated.isEmpty {
                    art.cachedPlainText = updated
                }
            }
        }
        try? context.save()

        // Re-parse every canonical cached SFPL magazine PDF (National Review, Atlantic, New Yorker, NYRB)
        let cached = FlipsterImportService.shared.cachedFlipsterPDFs()
        for item in cached {
            _ = await FlipsterImportService.shared.reparseCachedPDF(
                at: item.url,
                magazineName: item.name,
                in: context
            )
        }
    }
    #endif
}
