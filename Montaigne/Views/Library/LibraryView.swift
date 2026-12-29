import SwiftData
import SwiftUI

/// Clean, visual Library of your saved essays, magazine pieces, and Substack posts.
/// Pure white editorial layout matching Celine Nguyen's Montaigne.
struct LibraryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Article.savedAt, order: .reverse) private var allArticles: [Article]

    enum LibraryFilter: String, CaseIterable {
        case all = "All"
        case unread = "Unread"
        case offline = "Offline"
        case finished = "Finished"
    }

    @State private var filter: LibraryFilter = .all
    @State private var searchText = ""
    @State private var showingSearch = false
    @State private var showingAccountsHub = false

    private var libraryArticles: [Article] {
        allArticles.filter { $0.isSaved || $0.isInProgress || $0.isRead || $0.isAvailableOffline }
    }

    private var filteredArticles: [Article] {
        let base: [Article]
        switch filter {
        case .all:
            base = libraryArticles
        case .unread:
            base = libraryArticles.filter { !$0.isRead }
        case .offline:
            base = libraryArticles.filter(\.isAvailableOffline)
        case .finished:
            base = libraryArticles.filter(\.isRead)
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            $0.title.lowercased().contains(q)
                || $0.author.lowercased().contains(q)
                || $0.publicationName.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    headerRow

                    if showingSearch {
                        searchField
                    }

                    filterPills

                    if filteredArticles.isEmpty {
                        emptyLibraryView
                    } else {
                        LazyVStack(spacing: 16) {
                            ForEach(filteredArticles) { article in
                                NavigationLink {
                                    ArticleReaderView(
                                        article: article,
                                        queue: filteredArticles,
                                        queueName: "Your library"
                                    )
                                } label: {
                                    libraryRow(article)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        article.isRead.toggle()
                                        if article.isRead {
                                            article.readProgress = 1.0
                                            DiaryManager.recordArticleSaved(article, in: modelContext)
                                        }
                                        try? modelContext.save()
                                    } label: {
                                        Label(
                                            article.isRead ? "Mark Unread" : "Mark Finished",
                                            systemImage: article.isRead ? "circle" : "checkmark.circle.fill"
                                        )
                                    }

                                    if article.isAvailableOffline {
                                        Button(role: .destructive) {
                                            OfflineDownloader.shared.deleteOfflineCache(for: article, in: modelContext)
                                        } label: {
                                            Label("Remove Offline Copy", systemImage: "trash")
                                        }
                                    } else {
                                        Button {
                                            OfflineDownloader.shared.enqueue(articles: [article], in: modelContext)
                                        } label: {
                                            Label("Download Offline", systemImage: "arrow.down.circle")
                                        }
                                    }

                                    Divider()

                                    Button(role: .destructive) {
                                        article.isSaved = false
                                        article.readProgress = 0
                                        article.lastOpenedAt = nil
                                        try? modelContext.save()
                                    } label: {
                                        Label("Remove from Library", systemImage: "bookmark.slash")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 108)
            }
            .background(AppTheme.paperBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showingAccountsHub) {
                AccountConnectionsView()
            }
        }
    }

    private var headerRow: some View {
        HStack {
            Text("Library")
                .font(AppTheme.uiTitle(32, weight: .bold))
                .foregroundStyle(AppTheme.primaryInk)

            Spacer()

            HStack(spacing: 10) {
                GlassCircleButton(systemName: showingSearch ? "xmark" : "magnifyingglass", size: 38, iconSize: 15) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showingSearch.toggle()
                        if !showingSearch { searchText = "" }
                    }
                }
                GlassCircleButton(systemName: "person.fill", size: 38, iconSize: 15) {
                    showingAccountsHub = true
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(AppTheme.secondaryInk)
            TextField("Search saved pieces or authors", text: $searchText)
                .textInputAutocapitalization(.never)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(AppTheme.tertiaryInk)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(AppTheme.subtleSurface)
        .clipShape(Capsule())
        .padding(.horizontal, 20)
    }

    private var filterPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LibraryFilter.allCases, id: \.self) { f in
                    let isSelected = filter == f
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            filter = f
                        }
                    } label: {
                        Text(f.rawValue)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? AppTheme.paperBackground : AppTheme.primaryInk)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(isSelected ? AppTheme.primaryInk : AppTheme.subtleSurface)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private func libraryRow(_ article: Article) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                MontaigneCoverImage(urlString: article.coverImageURL ?? article.issue?.coverImageURL) {
                    LinearGradient(
                        colors: [
                            Color(hex: article.keyColorHex).opacity(0.75),
                            Color(hex: article.keyColorHex).opacity(0.4)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .overlay {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.white.opacity(0.8))
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .opacity(article.isRead ? 0.6 : 1.0)

                if article.isRead {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.black.opacity(0.22))
                        .frame(width: 56, height: 56)
                    Image(systemName: "checkmark")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(article.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(article.isRead ? AppTheme.secondaryInk : AppTheme.primaryInk)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 4) {
                    Text(!article.author.isEmpty ? article.author : article.publicationName)
                    if let pubDate = article.publishedAt ?? article.savedAt {
                        Text("· \(DateFormatters.shortDate.string(from: pubDate))")
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(AppTheme.secondaryInk)
                .lineLimit(1)

                FormattedSourceURLLine(urlString: article.url)

                HStack(spacing: 10) {
                    if !article.quotes.isEmpty {
                        Label("\(article.quotes.count) quote\(article.quotes.count == 1 ? "" : "s")", systemImage: "quote.opening")
                    }
                    if article.isAvailableOffline {
                        Label("Offline", systemImage: "arrow.down.circle.fill")
                    }
                }
                .font(.caption2)
                .foregroundStyle(AppTheme.secondaryInk)
                .padding(.top, 2)
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var emptyLibraryView: some View {
        VStack(spacing: 12) {
            Image(systemName: "book.closed")
                .font(.system(size: 36))
                .foregroundStyle(AppTheme.tertiaryInk)
            Text("No pieces here yet")
                .font(AppTheme.uiTitle(18, weight: .semibold))
                .foregroundStyle(AppTheme.primaryInk)
            Text("Save essays from a magazine issue or tap + to add a Substack or web link.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.secondaryInk)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 72)
    }
}
