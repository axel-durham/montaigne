import SwiftData
import SwiftUI

/// Celine's Apple-Music-inspired Magazine Issue Playlist view:
/// - Full-bleed luminous k-means color wash derived from the issue's cover palette
/// - Floating glass `<` and merged `(↓ | ✓ | •••)` controls at top
/// - Centered fanned 3-cover artwork stack with circular publication emblem
/// - Borderless article rows directly on the tinted canvas with checkmarked read thumbnails & quote counts
struct IssuePlaylistView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \ReadingList.updatedAt, order: .reverse) private var readingLists: [ReadingList]
    @State private var issue: IssuePlaylist
    @ObservedObject private var downloader = OfflineDownloader.shared
    @ObservedObject private var flipsterImporter = FlipsterImportService.shared

    @State private var showingSignInSheet = false
    @State private var showingSFPLSheet = false
    @State private var showingPickIssueArticles = false
    @State private var isLoadingBackIssues = false
    @State private var washHex: String = "#C97D82"
    @State private var addToListArticle: Article?
    @State private var editingNoteArticle: Article?
    @State private var listToast: ListQuickActionToast?
    @State private var toastDismissTask: Task<Void, Never>?

    init(issue: IssuePlaylist) {
        _issue = State(initialValue: issue)
    }

    private var isSFPLIssue: Bool {
        issue.issueKey.hasPrefix("sfpl-pdf-")
    }

    private var isAsterisk: Bool {
        guard let pub = issue.publication else { return false }
        return FeedService.isAsteriskPublication(pub)
    }

    private var sortedPublicationIssues: [IssuePlaylist] {
        (issue.publication?.issues ?? [])
            .filter { !$0.articles.isEmpty }
            .sorted { $0.publishedAt > $1.publishedAt }
    }

    private func formattedIssueLabel(for target: IssuePlaylist) -> String {
        let stripped = target.title
            .replacingOccurrences(of: target.publication?.name ?? "", with: "")
            .replacingOccurrences(of: "·", with: "")
            .replacingOccurrences(of: "(SFPL)", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty && stripped.count <= 40 {
            return stripped
        }
        return DateFormatters.monthDay.string(from: target.publishedAt)
    }

    private var issueDateDisplay: String {
        formattedIssueLabel(for: issue)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.emergenceBackdrop(primaryHex: washHex, secondaryHex: issue.accentHex)
                .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    // Centered fanned 3-cover hero
                    HStack {
                        Spacer()
                        FannedIssueCoverStack(issue: issue, size: 118)
                        Spacer()
                    }
                    .padding(.top, 64)
                    .padding(.bottom, 22)

                    // Editorial publication title + date + link count
                    VStack(alignment: .leading, spacing: 4) {
                        Text(issue.publication?.name ?? issue.title)
                            .font(AppTheme.uiTitle(32, weight: .bold))
                            .foregroundStyle(AppTheme.primaryInk)
                            .fixedSize(horizontal: false, vertical: true)

                        if sortedPublicationIssues.count > 1 || isAsterisk {
                            Menu {
                                ForEach(sortedPublicationIssues) { candidate in
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.28)) {
                                            issue = candidate
                                        }
                                    } label: {
                                        if candidate.id == issue.id {
                                            Label(formattedIssueLabel(for: candidate), systemImage: "checkmark")
                                        } else {
                                            Text(formattedIssueLabel(for: candidate))
                                        }
                                    }
                                }

                                if isAsterisk, let pub = issue.publication, sortedPublicationIssues.count < 16 {
                                    Divider()
                                    Button {
                                        loadAllAsteriskBackIssues(for: pub)
                                    } label: {
                                        Label("Load All Back Issues", systemImage: "books.vertical")
                                    }
                                    .disabled(isLoadingBackIssues)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(issueDateDisplay)
                                        .font(AppTheme.uiTitle(26, weight: .semibold))
                                        .foregroundStyle(AppTheme.secondaryInk)
                                        .multilineTextAlignment(.leading)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(AppTheme.tertiaryInk)
                                    if isLoadingBackIssues {
                                        ProgressView()
                                            .scaleEffect(0.75)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(issueDateDisplay)
                                .font(AppTheme.uiTitle(26, weight: .semibold))
                                .foregroundStyle(AppTheme.secondaryInk)
                        }

                        HStack(spacing: 8) {
                            Text("\(issue.articles.count) link\(issue.articles.count == 1 ? "" : "s")")
                            if issue.offlineCount > 0 {
                                Text("· \(issue.offlineCount) offline")
                            }
                        }
                        .font(.system(size: 14))
                        .foregroundStyle(AppTheme.secondaryInk)
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 18)

                    statusBannerIfNeeded

                    // Borderless article rows on the tinted canvas
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(issue.sortedArticles) { article in
                            let articleLists = ReadingListManager.listsContaining(article.id, in: readingLists)
                            let isInToRead = articleLists.contains(where: \.isDefaultToRead)

                            HStack(alignment: .top, spacing: 6) {
                                NavigationLink {
                                    ArticleReaderView(
                                        article: article,
                                        queue: issue.sortedArticles,
                                        queueName: issue.publication?.name ?? issue.title
                                    )
                                } label: {
                                    playlistArticleRow(article, lists: articleLists)
                                }
                                .buttonStyle(.plain)

                                ArticleQuickListButton(
                                    article: article,
                                    lists: readingLists,
                                    style: .row,
                                    onQuickToggled: { outcome in
                                        showListToast(article: article, outcome: outcome)
                                    },
                                    onOpenListPicker: {
                                        addToListArticle = article
                                    }
                                )
                                .padding(.top, 2)
                            }
                            .contextMenu {
                                Button {
                                    let outcome = ReadingListManager.toggleToRead(for: article, in: modelContext)
                                    showListToast(article: article, outcome: outcome)
                                } label: {
                                    Label(
                                        isInToRead ? "Remove from \"To read\"" : "Add to \"To read\"",
                                        systemImage: isInToRead ? "bookmark.slash" : "bookmark"
                                    )
                                }

                                Button {
                                    addToListArticle = article
                                } label: {
                                    Label("Add to List…", systemImage: "list.bullet.rectangle.portrait")
                                }

                                Button {
                                    editingNoteArticle = article
                                } label: {
                                    Label(
                                        (article.userNote?.isEmpty == false) ? "Edit Note" : "Add Note",
                                        systemImage: "note.text"
                                    )
                                }

                                Divider()

                                Button {
                                    toggleRead(article)
                                } label: {
                                    Label(
                                        article.isRead ? "Mark Unread" : "Mark Read",
                                        systemImage: article.isRead ? "circle" : "checkmark.circle.fill"
                                    )
                                }

                                Button {
                                    article.isSaved.toggle()
                                    if article.isSaved {
                                        article.savedAt = Date()
                                        DiaryManager.recordArticleSaved(article, in: modelContext)
                                    }
                                    try? modelContext.save()
                                } label: {
                                    Label(
                                        article.isSaved ? "Remove from Library" : "Save to Library",
                                        systemImage: article.isSaved ? "bookmark.slash" : "bookmark"
                                    )
                                }

                                if article.isAvailableOffline {
                                    Button(role: .destructive) {
                                        downloader.deleteOfflineCache(for: article, in: modelContext)
                                    } label: {
                                        Label("Remove Offline Copy", systemImage: "trash")
                                    }
                                } else {
                                    Button {
                                        downloader.enqueue(articles: [article], in: modelContext)
                                    } label: {
                                        Label("Download Offline", systemImage: "arrow.down.circle")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.top, 8)
                    .padding(.bottom, 110)
                }
            }

            // Floating top glass bar
            topFloatingControls

            // Floating one-tap "To read" confirmation toast
            if let toast = listToast {
                VStack {
                    Spacer()
                    ListActionToastBanner(toast: toast) {
                        dismissListToast()
                        addToListArticle = toast.article
                    }
                    .padding(.bottom, 92)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .enableSwipeBack()
        .onAppear {
            washHex = issue.sortedArticles.first?.keyColorHex ?? issue.accentHex
        }
        .task(id: issue.id) {
            washHex = issue.sortedArticles.first?.keyColorHex ?? issue.accentHex
            if let cover = issue.coverImageURL ?? issue.sortedArticles.first?.coverImageURL {
                let palette = await ColorExtractor.shared.palette(forImageURL: cover, fallbackHex: issue.accentHex)
                await MainActor.run {
                    withAnimation(.easeInOut(duration: 0.45)) {
                        washHex = palette.primaryHex
                    }
                }
            }
        }
        .sheet(isPresented: $showingSignInSheet) {
            if let loginStr = issue.publication?.loginURL, let url = URL(string: loginStr) {
                PublicationSignInSheet(
                    title: issue.publication?.name ?? "Sign In",
                    url: url
                )
            }
        }
        .sheet(isPresented: $showingSFPLSheet) {
            SFPLLibrarySheet(initialMode: .autoSync)
        }
        .sheet(isPresented: $showingPickIssueArticles) {
            PickIssueArticlesForListSheet(issue: issue)
        }
        .sheet(item: $addToListArticle) { article in
            AddToListSheet(article: article)
        }
        .sheet(item: $editingNoteArticle) { article in
            EditArticleNoteSheet(article: article)
        }
    }

    // MARK: - Floating Glass Top Bar

    private var topFloatingControls: some View {
        HStack {
            GlassCircleButton(systemName: "chevron.left", size: 42, iconSize: 16) {
                dismiss()
            }

            Spacer()

            // Merged glass pill: Download (↓) + Saved/Subscribe (✓) + Options (•••)
            HStack(spacing: 14) {
                Button {
                    handleDownloadTap()
                } label: {
                    Image(systemName: downloadSymbolName)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(AppTheme.primaryInk)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Download Issue Offline")

                let allIssueArticlesListed = !issue.articles.isEmpty
                    && issue.articles.allSatisfy { art in readingLists.contains { $0.contains(art.id) } }
                Button {
                    showingPickIssueArticles = true
                } label: {
                    Image(systemName: allIssueArticlesListed ? "checkmark" : "plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryInk)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add Issue Articles to List")
                .accessibilityIdentifier("issue_add_articles_to_list")

                Menu {
                    Button {
                        showingPickIssueArticles = true
                    } label: {
                        Label("Add Articles to List…", systemImage: "list.bullet.rectangle.portrait")
                    }

                    Divider()

                    if isSFPLIssue {
                        Button {
                            pullViaSFPL(forceRedownload: false)
                        } label: {
                            Label("Check Latest via SFPL", systemImage: "arrow.down.circle")
                        }
                        .disabled(flipsterImporter.isImporting)

                        Button {
                            pullViaSFPL(forceRedownload: true)
                        } label: {
                            Label("Re-pull Issue via SFPL", systemImage: "arrow.clockwise.circle")
                        }
                        .disabled(flipsterImporter.isImporting)
                    } else {
                        Button {
                            downloader.enqueue(issue: issue, forceRedownload: false, in: modelContext)
                        } label: {
                            Label("Download Missing Offline", systemImage: "arrow.down.circle")
                        }

                        Button {
                            downloader.enqueue(issue: issue, forceRedownload: true, in: modelContext)
                        } label: {
                            Label("Re-download Full Issue", systemImage: "arrow.clockwise.circle")
                        }

                        if issue.offlineCount > 0 {
                            Button(role: .destructive) {
                                downloader.deleteOfflineCache(for: issue, in: modelContext)
                            } label: {
                                Label("Delete Offline Copies", systemImage: "trash")
                            }
                        }

                        if issue.publication?.loginURL != nil {
                            Divider()
                            Button {
                                showingSignInSheet = true
                            } label: {
                                Label("Sign Into \(issue.publication?.name ?? "Publication")", systemImage: "key")
                            }
                        }

                        if isAsterisk, let pub = issue.publication {
                            Divider()
                            Button {
                                loadAllAsteriskBackIssues(for: pub)
                            } label: {
                                Label("Load All Back Issues", systemImage: "books.vertical")
                            }
                            .disabled(isLoadingBackIssues)
                        }
                    }

                    Divider()
                    Button(role: .destructive) {
                        DefaultPublications.deleteIssue(issue, in: modelContext)
                        try? modelContext.save()
                        dismiss()
                    } label: {
                        Label("Remove Issue", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(AppTheme.primaryInk)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 42)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.65), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
    }

    private var downloadSymbolName: String {
        if isSFPLIssue {
            return flipsterImporter.isImporting ? "xmark.circle" : "arrow.down.circle"
        }
        if downloader.isDownloading { return "pause.circle" }
        if downloader.isPaused { return "play.circle" }
        if issue.offlineCount > 0 && issue.offlineCount == issue.articles.count {
            return "arrow.down.circle.fill"
        }
        return "arrow.down.circle"
    }

    private func handleDownloadTap() {
        if isSFPLIssue {
            if flipsterImporter.isImporting {
                flipsterImporter.cancelPull()
            } else {
                pullViaSFPL(forceRedownload: false)
            }
        } else if downloader.isDownloading {
            downloader.pause()
        } else if downloader.isPaused {
            downloader.resume()
        } else {
            downloader.enqueue(issue: issue, in: modelContext)
        }
    }

    @ViewBuilder
    private var statusBannerIfNeeded: some View {
        if isSFPLIssue && (
            (flipsterImporter.isImporting && (flipsterImporter.activeMagazineName == nil || flipsterImporter.activeMagazineName == issue.publication?.name))
            || (!flipsterImporter.statusMessage.isEmpty && flipsterImporter.lastStatusMagazineName == issue.publication?.name)
        ) {
            HStack(spacing: 8) {
                if flipsterImporter.isImporting { ProgressView().scaleEffect(0.8) }
                Text(flipsterImporter.statusMessage.isEmpty ? "Checking SFPL Flipster…" : flipsterImporter.statusMessage)
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryInk)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 12)
        } else if downloader.isDownloading || downloader.isPaused {
            HStack(spacing: 8) {
                Image(systemName: downloader.isPaused ? "pause.circle" : "arrow.down.circle")
                    .font(.caption)
                Text(downloader.currentArticleTitle ?? "\(downloader.queueCount) pieces queued for offline")
                    .font(.caption)
                    .lineLimit(1)
            }
            .foregroundStyle(AppTheme.secondaryInk)
            .padding(.horizontal, 22)
            .padding(.bottom, 12)
        }
    }

    // MARK: - Borderless Article Row (matching Celine's NYRB Issue Playlist)

    private func playlistArticleRow(_ article: Article, lists: [ReadingList]) -> some View {
        HStack(alignment: .top, spacing: 14) {
            // Square thumbnail with read checkmark overlay & book badge
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    MontaigneCoverImage(urlString: article.coverImageURL ?? issue.coverImageURL) {
                        LinearGradient(
                            colors: [
                                Color(hex: article.keyColorHex).opacity(0.75),
                                Color(hex: article.keyColorHex).opacity(0.45)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .opacity(article.isRead ? 0.62 : 1.0)

                    if article.isRead {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color(hex: washHex).opacity(0.32))
                            .frame(width: 56, height: 56)
                        Image(systemName: "checkmark")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
                    }
                }

                if article.isSaved || article.isRead {
                    Image(systemName: "book.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(AppTheme.secondaryInk)
                        .padding(4)
                        .background(AppTheme.paperBackground.opacity(0.92), in: RoundedRectangle(cornerRadius: 5))
                        .offset(x: 4, y: 4)
                }
            }
            .onTapGesture {
                toggleRead(article)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(article.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(article.isRead ? AppTheme.secondaryInk : AppTheme.primaryInk)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                let authorDateLine: String = {
                    let dateStr = article.publishedAt.map { DateFormatters.shortDate.string(from: $0) } ?? ""
                    if !article.author.isEmpty && !dateStr.isEmpty {
                        return "\(article.author), \(dateStr)"
                    }
                    return !article.author.isEmpty ? article.author : dateStr
                }()
                if !authorDateLine.isEmpty {
                    Text(authorDateLine)
                        .font(.system(size: 14))
                        .foregroundStyle(AppTheme.secondaryInk)
                        .lineLimit(1)
                }

                FormattedSourceURLLine(urlString: article.url)

                if !article.quotes.isEmpty || !lists.isEmpty {
                    HStack(spacing: 10) {
                        ArticleListMembershipBadge(lists: lists)

                        if !article.quotes.isEmpty {
                            HStack(spacing: 5) {
                                Image(systemName: "quote.opening")
                                    .font(.system(size: 10))
                                Text("\(article.quotes.count) quote\(article.quotes.count == 1 ? "" : "s")")
                                    .font(.system(size: 13))
                            }
                            .foregroundStyle(AppTheme.primaryInk.opacity(0.72))
                        }
                    }
                    .padding(.top, 4)
                }
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private func showListToast(article: Article, outcome: ReadingListManager.QuickToggleOutcome) {
        toastDismissTask?.cancel()
        withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
            listToast = ListQuickActionToast(article: article, outcome: outcome)
        }
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: 3_400_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) {
                    listToast = nil
                }
            }
        }
    }

    private func dismissListToast() {
        toastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) {
            listToast = nil
        }
    }

    private func toggleRead(_ article: Article) {
        withAnimation(.easeInOut(duration: 0.2)) {
            article.isRead.toggle()
            if article.isRead {
                article.readProgress = 1.0
                DiaryManager.recordArticleSaved(article, in: modelContext)
            } else {
                article.readProgress = 0
            }
            try? modelContext.save()
        }
    }

    private func pullViaSFPL(forceRedownload: Bool) {
        guard SFPLKeychainStore.hasCredentials else {
            showingSFPLSheet = true
            return
        }
        let targetName = issue.publication?.name ?? "The New Yorker"
        flipsterImporter.startPull(magazineName: targetName, forceRedownload: forceRedownload, in: modelContext)
    }

    private func loadAllAsteriskBackIssues(for publication: Publication) {
        guard !isLoadingBackIssues else { return }
        isLoadingBackIssues = true
        Task {
            await FeedService.shared.loadAllAsteriskBackIssues(for: publication, in: modelContext)
            await MainActor.run {
                isLoadingBackIssues = false
            }
        }
    }
}
