import SwiftData
import SwiftUI

/// Montaigne's habit-driven Explore screen:
/// 1. "Continue Reading" hero card at the very top (finish-first design)
/// 2. Instagram-Stories-style Publications strip for discovering new issues
/// 3. Magazine & Substack Issue Playlists below
struct ExploreView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Publication.sortOrder) private var publications: [Publication]
    @Query(sort: \IssuePlaylist.publishedAt, order: .reverse) private var issues: [IssuePlaylist]
    @Query(sort: \Article.lastOpenedAt, order: .reverse) private var recentArticles: [Article]

    @ObservedObject private var feedService = FeedService.shared
    @ObservedObject private var downloader = OfflineDownloader.shared

    @State private var selectedPublication: Publication?
    @State private var showingAddSource = false
    @State private var showingAccountsHub = false

    private var continueReadingArticle: Article? {
        recentArticles.first { $0.isInProgress }
            ?? recentArticles.first { $0.isSaved && !$0.isRead }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    continueReadingSection
                    publicationsStoriesSection
                    downloadBannerIfNeeded
                    recentIssuesSection
                }
                .padding(.vertical, 12)
            }
            .background(AppTheme.paperBackground)
            .navigationTitle("Montaigne")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingAccountsHub = true
                    } label: {
                        Image(systemName: "person.crop.circle.badge.checkmark")
                    }
                    .accessibilityLabel("Accounts and Sync")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Task {
                            await feedService.refreshAll(publications: publications, in: modelContext)
                        }
                    } label: {
                        if feedService.isRefreshing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }

                    Button {
                        showingAddSource = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add Substack or Link")
                }
            }
            .refreshable {
                await feedService.refreshAll(publications: publications, in: modelContext)
            }
            .task(id: publications.count) {
                if issues.isEmpty && !publications.isEmpty && !feedService.isRefreshing {
                    await feedService.refreshAll(publications: publications, in: modelContext)
                }
            }
            .sheet(isPresented: $showingAddSource) {
                AddSourceSheet()
            }
            .sheet(isPresented: $showingAccountsHub) {
                AccountConnectionsView()
            }
            .navigationDestination(item: $selectedPublication) { pub in
                if let latestIssue = pub.issues.sorted(by: { $0.publishedAt > $1.publishedAt }).first {
                    IssuePlaylistView(issue: latestIssue)
                } else {
                    PublicationEmptyIssueView(publication: pub)
                }
            }
        }
    }

    // MARK: - 1. Finish-First "Continue Reading" Card

    @ViewBuilder
    private var continueReadingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CONTINUE READING")
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(AppTheme.secondaryInk)
                .padding(.horizontal, 20)

            if let article = continueReadingArticle {
                NavigationLink {
                    ArticleReaderView(article: article)
                } label: {
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(article.publicationName.uppercased())
                                .font(.caption2.weight(.bold))
                                .tracking(0.9)
                                .foregroundStyle(Color(hex: article.keyColorHex))

                            Text(article.title)
                                .font(AppTheme.serifTitle(20, weight: .semibold))
                                .foregroundStyle(AppTheme.primaryInk)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            if !article.author.isEmpty {
                                Text(article.author)
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }

                            HStack(spacing: 8) {
                                ProgressView(value: max(0.05, article.readProgress))
                                    .tint(Color(hex: article.keyColorHex))
                                    .frame(maxWidth: 110)

                                Text("\(Int(article.readProgress * 100))%")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                        }

                        Spacer(minLength: 4)

                        coverThumbnail(urlString: article.coverImageURL, accentHex: article.keyColorHex)
                            .frame(width: 82, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .padding(16)
                    .background(
                        LinearGradient(
                            colors: [
                                Color(hex: article.keyColorHex).opacity(0.11),
                                AppTheme.cardSurface
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .stroke(AppTheme.subtleBorder, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
            } else {
                HStack(spacing: 14) {
                    Image(systemName: "book.pages")
                        .font(.title2)
                        .foregroundStyle(AppTheme.accentTerracotta)
                        .frame(width: 44, height: 44)
                        .background(AppTheme.accentTerracotta.opacity(0.12))
                        .clipShape(Circle())

                    VStack(alignment: .leading, spacing: 3) {
                        Text("Your reading desk is clear")
                            .font(AppTheme.serifTitle(17, weight: .semibold))
                            .foregroundStyle(AppTheme.primaryInk)
                        Text("Pick a magazine issue below or tap + to add a Substack or essay.")
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryInk)
                    }
                    Spacer()
                }
                .padding(16)
                .background(AppTheme.cardSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(AppTheme.subtleBorder, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 20)
            }
        }
    }

    // MARK: - 2. Instagram-Stories-Style Publications Row

    private var publicationsStoriesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("PUBLICATIONS")
                    .font(.caption.weight(.semibold))
                    .tracking(1.1)
                    .foregroundStyle(AppTheme.secondaryInk)
                Spacer()
                Button("Add Substack") {
                    showingAddSource = true
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.accentTerracotta)
            }
            .padding(.horizontal, 20)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(publications) { pub in
                        Button {
                            pub.hasUnviewedIssue = false
                            try? modelContext.save()
                            selectedPublication = pub
                        } label: {
                            VStack(spacing: 7) {
                                ZStack {
                                    Circle()
                                        .strokeBorder(
                                            pub.hasUnviewedIssue
                                                ? LinearGradient(
                                                    colors: [Color(hex: pub.accentHex), AppTheme.accentTerracotta],
                                                    startPoint: .topLeading,
                                                    endPoint: .bottomTrailing
                                                )
                                                : LinearGradient(
                                                    colors: [AppTheme.subtleBorder, AppTheme.subtleBorder],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                ),
                                            lineWidth: pub.hasUnviewedIssue ? 2.5 : 1.5
                                        )
                                        .frame(width: 68, height: 68)

                                    Circle()
                                        .fill(Color(hex: pub.accentHex).opacity(0.16))
                                        .frame(width: 58, height: 58)
                                        .overlay {
                                            if let avatarURL = pub.resolvedAvatarURL {
                                                AsyncImage(url: avatarURL) { phase in
                                                    switch phase {
                                                    case .success(let image):
                                                        image
                                                            .resizable()
                                                            .scaledToFill()
                                                    default:
                                                        Image(systemName: pub.iconSystemName)
                                                            .font(.title3)
                                                            .foregroundStyle(Color(hex: pub.accentHex))
                                                    }
                                                }
                                            } else {
                                                Image(systemName: pub.iconSystemName)
                                                    .font(.title3)
                                                    .foregroundStyle(Color(hex: pub.accentHex))
                                            }
                                        }
                                        .clipShape(Circle())
                                }

                                Text(pub.shortName)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AppTheme.primaryInk)
                                    .lineLimit(1)
                                    .frame(width: 68)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    // MARK: - Active Offline Download Status Pill

    @ViewBuilder
    private var downloadBannerIfNeeded: some View {
        if downloader.isDownloading || downloader.isPaused {
            HStack(spacing: 12) {
                Image(systemName: downloader.isPaused ? "pause.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(AppTheme.accentTerracotta)
                VStack(alignment: .leading, spacing: 2) {
                    Text(downloader.isPaused ? "Downloads Paused" : "Downloading for Offline")
                        .font(.caption.weight(.semibold))
                    Text(downloader.currentArticleTitle ?? "\(downloader.queueCount) pieces queued")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.secondaryInk)
                        .lineLimit(1)
                }
                Spacer()
                Button(downloader.isPaused ? "Resume" : "Pause") {
                    downloader.isPaused ? downloader.resume() : downloader.pause()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
            }
            .padding(12)
            .background(AppTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(AppTheme.subtleBorder, lineWidth: 1))
            .padding(.horizontal, 20)
        }
    }

    // MARK: - 3. Issue Playlists Feed

    private var recentIssuesSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("ISSUE PLAYLISTS")
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(AppTheme.secondaryInk)
                .padding(.horizontal, 20)

            if issues.isEmpty {
                VStack(spacing: 10) {
                    if feedService.isRefreshing {
                        ProgressView()
                        Text("Fetching latest issues from your publications…")
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryInk)
                    } else {
                        Text("No issues loaded yet.")
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryInk)
                        Button("Refresh Now") {
                            Task {
                                await feedService.refreshAll(publications: publications, in: modelContext)
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
            } else {
                LazyVStack(spacing: 14) {
                    ForEach(issues) { issue in
                        NavigationLink {
                            IssuePlaylistView(issue: issue)
                        } label: {
                            issueCard(issue)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                DefaultPublications.deleteIssue(issue, in: modelContext)
                                try? modelContext.save()
                            } label: {
                                Label("Remove Issue", systemImage: "trash")
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func issueCard(_ issue: IssuePlaylist) -> some View {
        HStack(spacing: 14) {
            coverThumbnail(urlString: issue.coverImageURL, accentHex: issue.accentHex)
                .frame(width: 74, height: 92)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text((issue.publication?.category.rawValue ?? "Issue").uppercased())
                        .font(.caption2.weight(.bold))
                        .tracking(0.8)
                        .foregroundStyle(Color(hex: issue.accentHex))
                    Spacer()
                    if issue.isSavedToLibrary {
                        Image(systemName: "bookmark.fill")
                            .font(.caption)
                            .foregroundStyle(Color(hex: issue.accentHex))
                    }
                }

                Text(issue.title)
                    .font(AppTheme.serifTitle(18, weight: .semibold))
                    .foregroundStyle(AppTheme.primaryInk)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 10) {
                    Text("\(issue.readCount)/\(issue.articles.count) read")
                    if issue.offlineCount > 0 {
                        Label("\(issue.offlineCount) offline", systemImage: "arrow.down.circle.fill")
                    }
                }
                .font(.caption)
                .foregroundStyle(AppTheme.secondaryInk)

                ProgressView(value: issue.completionRatio)
                    .tint(Color(hex: issue.accentHex))
            }
        }
        .padding(14)
        .background(AppTheme.cardSurface)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(AppTheme.subtleBorder, lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func coverThumbnail(urlString: String?, accentHex: String) -> some View {
        MontaigneCoverImage(urlString: urlString) {
            fallbackCover(accentHex: accentHex)
        }
    }

    private func fallbackCover(accentHex: String) -> some View {
        LinearGradient(
            colors: [Color(hex: accentHex).opacity(0.85), Color(hex: accentHex).opacity(0.45)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            Image(systemName: "text.alignleft")
                .foregroundStyle(.white.opacity(0.8))
        }
    }
}

private struct PublicationEmptyIssueView: View {
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var flipsterImporter = FlipsterImportService.shared
    let publication: Publication
    @State private var isLoading = false
    @State private var showingSFPL = false

    private var usesSFPL: Bool {
        publication.feedURL.isEmpty
    }

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: publication.iconSystemName)
                .font(.largeTitle)
                .foregroundStyle(Color(hex: publication.accentHex))
            Text(publication.name)
                .font(AppTheme.serifTitle(24))
            Text(usesSFPL ? "Pull the latest offline issue with your SFPL Flipster card." : "No issue playlist fetched yet.")
                .foregroundStyle(AppTheme.secondaryInk)
                .multilineTextAlignment(.center)

            if usesSFPL && (flipsterImporter.isImporting || !flipsterImporter.statusMessage.isEmpty) {
                Text(flipsterImporter.statusMessage.isEmpty ? "Connecting to SFPL Flipster…" : flipsterImporter.statusMessage)
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryInk)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }

            HStack(spacing: 12) {
                Button {
                    if usesSFPL {
                        if SFPLKeychainStore.hasCredentials {
                            flipsterImporter.startPull(magazineName: publication.name, in: modelContext)
                        } else {
                            showingSFPL = true
                        }
                    } else {
                        Task {
                            isLoading = true
                            await FeedService.shared.refresh(publication: publication, in: modelContext)
                            isLoading = false
                        }
                    }
                } label: {
                    if isLoading || (usesSFPL && flipsterImporter.isImporting) {
                        ProgressView()
                    } else {
                        Text(usesSFPL ? "Pull Latest Issue via SFPL" : "Fetch Latest Issue")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(hex: publication.accentHex))
                .disabled(isLoading || (usesSFPL && flipsterImporter.isImporting))

                if usesSFPL && flipsterImporter.isImporting {
                    Button("Cancel", role: .destructive) {
                        flipsterImporter.cancelPull()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.paperBackground)
        .sheet(isPresented: $showingSFPL) {
            SFPLLibrarySheet(initialMode: .autoSync)
        }
    }
}
