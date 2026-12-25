import SwiftUI

struct RootTabView: View {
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
    }
}
