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
            BookReadingActivity.self
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            self.modelContainer = container
            Task { @MainActor in
                DefaultPublications.seedIfNeeded(in: container.mainContext)
                DefaultPublications.migrateLegacyNewYorkerIfNeeded(in: container.mainContext)
                if KindleSyncService.shared.cleanKindlePartialNotes(in: container.mainContext) > 0 {
                    try? container.mainContext.save()
                }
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
}
