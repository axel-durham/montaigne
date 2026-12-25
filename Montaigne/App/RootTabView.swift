import SwiftData
import SwiftUI

struct RootTabView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView {
            ExploreView()
                .tabItem {
                    Label("Explore", systemImage: "safari")
                }

            LibraryView()
                .tabItem {
                    Label("Library", systemImage: "books.vertical")
                }

            ReadingDiaryView()
                .tabItem {
                    Label("Diary", systemImage: "calendar")
                }

            QuotesBrowserView()
                .tabItem {
                    Label("Quotes", systemImage: "quote.opening")
                }
        }
        .tint(AppTheme.accentTerracotta)
        .task {
            KindleSyncService.shared.checkLiveProgressInBackgroundIfNeeded(in: modelContext)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                KindleSyncService.shared.checkLiveProgressInBackgroundIfNeeded(in: modelContext)
            }
        }
    }
}
