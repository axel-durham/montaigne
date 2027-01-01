import SwiftData
import SwiftUI

/// Celine Nguyen's habit-first Explore screen:
/// 1. Compact "Continue reading" card (in-progress essay + current magazine issue with fanned covers)
/// 2. Instagram-Stories-style Publications strip with lock badges & tinted "New issue" / "N new" pills
/// 3. Inline Hobonichi Reading Diary strip ("Reading diary →") right on Explore
struct ExploreView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Publication.sortOrder) private var publications: [Publication]
    @Query(sort: \IssuePlaylist.publishedAt, order: .reverse) private var issues: [IssuePlaylist]
    @Query(sort: \Article.lastOpenedAt, order: .reverse) private var recentArticles: [Article]
    @Query(sort: \DiaryEntry.date, order: .reverse) private var diaryEntries: [DiaryEntry]
    @Query(sort: \ReadingList.updatedAt, order: .reverse) private var readingLists: [ReadingList]

    @ObservedObject private var feedService = FeedService.shared
    @ObservedObject private var downloader = OfflineDownloader.shared
    @ObservedObject private var flipster = FlipsterImportService.shared

    @State private var selectedPublication: Publication?
    @State private var selectedDiaryEntry: DiaryEntry?
    @State private var showingAccountsHub = false
    @State private var showingAllPublications = false
    @State private var showingFullDiary = false
    @State private var addToListArticle: Article?
    @State private var pickIssueForList: IssuePlaylist?
    @State private var listToast: ListQuickActionToast?
    @State private var toastDismissTask: Task<Void, Never>?
    #if DEBUG
    @State private var debugOpenedArticle: Article?
    @State private var didHandleDebugOpenArticle = false
    #endif

    private var continueReadingArticles: [Article] {
        let inProgress = recentArticles.filter { $0.isInProgress }
        if !inProgress.isEmpty {
            return Array(inProgress.prefix(2))
        }
        if let saved = recentArticles.first(where: { $0.isSaved && !$0.isRead }) {
            return [saved]
        }
        return []
    }

    private var orderedPublications: [Publication] {
        publications.sorted { lhs, rhs in
            let lTier = storyTier(for: lhs)
            let rTier = storyTier(for: rhs)
            if lTier != rTier { return lTier < rTier }
            if lhs.latestContentDate != rhs.latestContentDate {
                return lhs.latestContentDate > rhs.latestContentDate
            }
            return lhs.sortOrder < rhs.sortOrder
        }
    }

    private func storyTier(for pub: Publication) -> Int {
        // Viewed stories always move to the very end of the strip (grayed out),
        // returning to the front automatically when a new issue or post arrives.
        if !pub.hasUnviewedIssue { return 3 }
        if pub.pinned && pub.unreadArticleCount > 0 { return 0 }
        // All unviewed Magazines, Substacks, and individual writers share the same freshness tier
        // sorted strictly by most recent publish date so active Substacks aren't buried behind magazines.
        if pub.unreadArticleCount > 0 { return 1 }
        return 2
    }

    private var entriesByDayKey: [String: DiaryEntry] {
        Dictionary(uniqueKeysWithValues: diaryEntries.map { ($0.dayKey, $0) })
    }

    private var recentDiaryStripDates: [Date] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        // 5-day trailing window ending today (or tomorrow if today is active so the next quiet day peeks in)
        return (-4...0).compactMap { cal.date(byAdding: .day, value: $0, to: today) }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 26) {
                        headerRow
                        continueReadingCard
                        activityBannerIfNeeded
                        publicationsStripSection
                        readingDiaryStripSection
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 108)
                }
                .background(AppTheme.paperBackground.ignoresSafeArea())

                if let toast = listToast {
                    ListActionToastBanner(toast: toast) {
                        dismissListToast()
                        addToListArticle = toast.article
                    }
                    .padding(.bottom, 92)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .refreshable {
                await feedService.refreshAll(publications: publications, in: modelContext)
                await SubstackSyncService.shared.refreshInBackgroundIfSignedIn(in: modelContext)
            }
            .task(id: publications.count) {
                guard !publications.isEmpty && !feedService.isRefreshing else { return }
                if issues.isEmpty {
                    await feedService.refreshAll(publications: publications, in: modelContext)
                } else {
                    let unfetched = publications.filter {
                        !$0.feedURL.isEmpty && $0.issues.isEmpty && $0.lastRefreshedAt == nil
                    }
                    for pub in unfetched {
                        await feedService.refresh(publication: pub, in: modelContext)
                    }
                }
            }
            .sheet(isPresented: $showingAccountsHub) {
                AccountConnectionsView()
            }
            .sheet(item: $addToListArticle) { article in
                AddToListSheet(article: article)
            }
            .sheet(item: $pickIssueForList) { issue in
                PickIssueArticlesForListSheet(issue: issue)
            }
            .navigationDestination(item: $selectedDiaryEntry) { entry in
                DiaryDayDetailView(entry: entry)
            }
            .navigationDestination(isPresented: $showingFullDiary) {
                ReadingDiaryView()
            }
            .navigationDestination(isPresented: $showingAllPublications) {
                AllPublicationsDirectoryView()
            }
            .navigationDestination(item: $selectedPublication) { pub in
                if let latestIssue = pub.latestIssue {
                    IssuePlaylistView(issue: latestIssue)
                } else {
                    PublicationEmptyIssueView(publication: pub)
                }
            }
            #if DEBUG
            .navigationDestination(item: $debugOpenedArticle) { article in
                ArticleReaderView(
                    article: article,
                    queue: article.issue?.sortedArticles ?? [article],
                    queueName: article.issue?.publication?.name ?? article.publicationName
                )
            }
            .task {
                guard !didHandleDebugOpenArticle,
                      let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("--open-article=") }) else { return }
                didHandleDebugOpenArticle = true
                let needle = String(arg.dropFirst("--open-article=".count)).lowercased()
                // Wait briefly if a debug SFPL re-parse is running on launch
                for _ in 0..<45 {
                    if !FlipsterImportService.shared.isImporting {
                        let all = (try? modelContext.fetch(FetchDescriptor<Article>())) ?? []
                        if let match = all.first(where: { $0.title.lowercased().contains(needle) }) {
                            debugOpenedArticle = match
                            return
                        }
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            #endif
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(alignment: .center) {
            Text("Explore")
                .font(AppTheme.uiTitle(32, weight: .bold))
                .foregroundStyle(AppTheme.primaryInk)

            Spacer()

            if feedService.isRefreshing {
                ProgressView()
                    .padding(.trailing, 8)
            }

            GlassCircleButton(systemName: "person.fill", size: 40, iconSize: 16) {
                showingAccountsHub = true
            }
            .accessibilityLabel("Accounts and Subscriptions")
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
    }

    // MARK: - 1. Compact "Continue reading" Card (Articles Only)

    private var continueReadingCard: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                if !continueReadingArticles.isEmpty {
                    ForEach(Array(continueReadingArticles.enumerated()), id: \.element.id) { idx, article in
                        let articleLists = ReadingListManager.listsContaining(article.id, in: readingLists)
                        let isInToRead = articleLists.contains(where: \.isDefaultToRead)

                        HStack(spacing: 6) {
                            NavigationLink {
                                ArticleReaderView(
                                    article: article,
                                    queue: article.issue?.sortedArticles ?? recentArticles.filter { $0.isSaved || $0.isInProgress },
                                    queueName: article.issue?.publication?.name ?? "Your library"
                                )
                            } label: {
                                continueArticleRow(article)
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
                            .padding(.trailing, 10)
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
                        }

                        if idx < continueReadingArticles.count - 1 {
                            Divider()
                                .padding(.horizontal, 16)
                        }
                    }
                } else {
                    HStack(spacing: 14) {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(AppTheme.subtleSurface)
                            .frame(width: 54, height: 54)
                            .overlay {
                                Image(systemName: "book.pages")
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Your desk is clear")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(AppTheme.primaryInk)
                            Text("Open a publication below or tap + to save an essay.")
                                .font(.caption)
                                .foregroundStyle(AppTheme.secondaryInk)
                        }
                        Spacer()
                    }
                    .padding(16)
                }
            }
            .padding(.top, 6)
            .background(AppTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 20))
            .overlay(
                RoundedRectangle(cornerRadius: 20)
                    .stroke(AppTheme.subtleBorder, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.05), radius: 14, y: 5)

            // Overlapping "Continue reading" pill tag
            Text("Continue reading")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(AppTheme.secondaryInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(AppTheme.cardSurface)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(AppTheme.subtleBorder, lineWidth: 1))
                .offset(x: 12, y: -12)
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
    }

    private func continueArticleRow(_ article: Article) -> some View {
        HStack(spacing: 14) {
            MontaigneCoverImage(urlString: article.coverImageURL ?? article.issue?.coverImageURL) {
                LinearGradient(
                    colors: [Color(hex: article.keyColorHex).opacity(0.7), Color(hex: article.keyColorHex).opacity(0.35)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "doc.text")
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .frame(width: 54, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 3) {
                Text(article.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AppTheme.primaryInk)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    if !article.author.isEmpty {
                        Text(article.author)
                            .foregroundStyle(AppTheme.primaryInk.opacity(0.78))
                    } else {
                        Text(article.publicationName)
                            .foregroundStyle(AppTheme.primaryInk.opacity(0.78))
                    }
                    if let pubDate = article.publishedAt {
                        Text("· \(DateFormatters.shortDate.string(from: pubDate))")
                            .foregroundStyle(AppTheme.secondaryInk)
                    }
                }
                .font(.system(size: 13))
                .lineLimit(1)

                FormattedSourceURLLine(urlString: article.url)
            }

            Spacer(minLength: 0)
        }
        .padding(.leading, 16)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
    }

    // MARK: - Quiet Activity Pill (only shown during active download / SFPL pull)

    @ViewBuilder
    private var activityBannerIfNeeded: some View {
        if downloader.isDownloading || downloader.isPaused {
            HStack(spacing: 10) {
                Image(systemName: downloader.isPaused ? "pause.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(AppTheme.primaryInk)
                VStack(alignment: .leading, spacing: 1) {
                    Text(downloader.isPaused ? "Offline downloads paused" : "Downloading for offline")
                        .font(.caption.weight(.semibold))
                    Text(downloader.currentArticleTitle ?? "\(downloader.queueCount) queued")
                        .font(.caption2)
                        .foregroundStyle(AppTheme.secondaryInk)
                        .lineLimit(1)
                }
                Spacer()
                Button(downloader.isPaused ? "Resume" : "Pause") {
                    downloader.isPaused ? downloader.resume() : downloader.pause()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppTheme.primaryInk)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AppTheme.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 20)
        } else if flipster.isImporting {
            HStack(spacing: 10) {
                ProgressView()
                    .scaleEffect(0.8)
                Text(flipster.statusMessage.isEmpty ? "Pulling issue via SFPL…" : flipster.statusMessage)
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryInk)
                    .lineLimit(1)
                Spacer()
                Button("Cancel") { flipster.cancelPull() }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AppTheme.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 20)
        }
    }

    // MARK: - 2. Instagram-Stories-Style Publications Strip

    private var publicationsStripSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                showingAllPublications = true
            } label: {
                HStack {
                    Text("Publications")
                        .font(AppTheme.uiTitle(20, weight: .bold))
                        .foregroundStyle(AppTheme.primaryInk)
                    Spacer()
                    Image(systemName: "arrow.right")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(AppTheme.secondaryInk)
                }
                .padding(.horizontal, 20)
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(orderedPublications) { pub in
                        publicationStoryBubble(pub)
                            .accessibilityIdentifier("story_\(pub.shortName)")
                            .accessibilityValue(pub.hasUnviewedIssue ? "unviewed" : "viewed")
                            .contextMenu {
                                if let latest = pub.latestIssue, !latest.articles.isEmpty {
                                    Button {
                                        pickIssueForList = latest
                                    } label: {
                                        Label("Add Articles to List…", systemImage: "list.bullet.rectangle.portrait")
                                    }

                                    Divider()
                                }

                                Button {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                                        pub.pinned.toggle()
                                        try? modelContext.save()
                                    }
                                } label: {
                                    Label(pub.pinned ? "Unpin" : "Pin to Front", systemImage: pub.pinned ? "pin.slash" : "pin")
                                }

                                if !pub.hasUnviewedIssue {
                                    Button {
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                                            pub.hasUnviewedIssue = true
                                            try? modelContext.save()
                                        }
                                    } label: {
                                        Label("Mark Unviewed", systemImage: "eye.slash")
                                    }
                                }

                                if !pub.feedURL.isEmpty {
                                    Button {
                                        Task { await feedService.refresh(publication: pub, in: modelContext) }
                                    } label: {
                                        Label("Refresh Now", systemImage: "arrow.clockwise")
                                    }
                                }

                                Divider()

                                Button(role: .destructive) {
                                    unfollowPublication(pub)
                                } label: {
                                    Label("Unfollow", systemImage: "trash")
                                }
                            }
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func publicationStoryBubble(_ pub: Publication) -> some View {
        let unreadCount = pub.unreadArticleCount
        let isViewed = !pub.hasUnviewedIssue
        let isMagazineNewIssue = !isViewed && pub.isNewMagazineIssue
        let ringColor: Color = isViewed
            ? AppTheme.subtleBorder
            : (isMagazineNewIssue
               ? Color(hex: "#9B8AF0")
               : (unreadCount > 0 ? Color(hex: "#DF759F") : AppTheme.subtleBorder))

        return Button {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                pub.hasUnviewedIssue = false
                try? modelContext.save()
            }
            selectedPublication = pub
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        Circle()
                            .strokeBorder(ringColor, lineWidth: isViewed ? 1.0 : (unreadCount > 0 ? 2.5 : 1.2))
                            .frame(width: 68, height: 68)

                        Circle()
                            .fill(Color(hex: pub.accentHex).opacity(0.14))
                            .frame(width: 60, height: 60)
                            .overlay {
                                if let avatarURL = pub.resolvedAvatarURL {
                                    AsyncImage(url: avatarURL) { phase in
                                        switch phase {
                                        case .success(let image):
                                            image.resizable().scaledToFill()
                                        default:
                                            pubFallbackIcon(pub)
                                        }
                                    }
                                } else {
                                    pubFallbackIcon(pub)
                                }
                            }
                            .clipShape(Circle())
                            .saturation(isViewed ? 0.12 : 1.0)
                            .opacity(isViewed ? 0.42 : 1.0)
                    }

                    if pub.pinned {
                        Circle()
                            .fill(AppTheme.paperBackground)
                            .frame(width: 21, height: 21)
                            .overlay {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(isViewed ? AppTheme.tertiaryInk : AppTheme.primaryInk)
                            }
                            .offset(x: 1, y: 1)
                    } else if pub.requiresSubscription {
                        Circle()
                            .fill(AppTheme.paperBackground)
                            .frame(width: 21, height: 21)
                            .overlay {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(isViewed ? AppTheme.tertiaryInk : AppTheme.secondaryInk)
                            }
                            .offset(x: 1, y: 1)
                    }
                }

                Text(pub.shortName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isViewed ? AppTheme.tertiaryInk : AppTheme.primaryInk)
                    .lineLimit(1)
                    .frame(width: 72)

                if !isViewed && isMagazineNewIssue {
                    Text("New issue")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(hex: "#5846C6"))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color(hex: "#EEEBFF"))
                        .clipShape(Capsule())
                } else if !isViewed && unreadCount > 0 {
                    Text("\(min(unreadCount, 99)) new")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(hex: "#B54572"))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color(hex: "#FCECF3"))
                        .clipShape(Capsule())
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func pubFallbackIcon(_ pub: Publication) -> some View {
        ZStack {
            Color(hex: pub.accentHex)
            Text(String(pub.shortName.prefix(1)).uppercased())
                .font(.system(size: 22, weight: .bold, design: .serif))
                .foregroundStyle(.white)
        }
    }

    // MARK: - 3. Inline Hobonichi Reading Diary Strip

    private var readingDiaryStripSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                showingFullDiary = true
            } label: {
                HStack {
                    Text("Reading diary")
                        .font(AppTheme.uiTitle(20, weight: .bold))
                        .foregroundStyle(AppTheme.primaryInk)
                    Spacer()
                    Image(systemName: "arrow.right")
                        .font(.system(size: 16, weight: .regular))
                        .foregroundStyle(AppTheme.secondaryInk)
                }
                .padding(.horizontal, 20)
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(recentDiaryStripDates.enumerated()), id: \.offset) { idx, date in
                        let entry = entriesByDayKey[date.diaryDayKey]
                        diaryPreviewCell(date: date, entry: entry)

                        if idx < recentDiaryStripDates.count - 1 {
                            Rectangle()
                                .fill(AppTheme.subtleBorder)
                                .frame(width: 1)
                        }
                    }
                }
                .background(AppTheme.cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(AppTheme.subtleBorder, lineWidth: 1)
                )
                .padding(.horizontal, 20)
            }
            .defaultScrollAnchor(.trailing)
        }
    }

    private func diaryPreviewCell(date: Date, entry: DiaryEntry?) -> some View {
        let cal = Calendar.current
        let dayNumber = cal.component(.day, from: date)
        let weekday = shortHobonichiWeekday(for: date)
        let isToday = cal.isDateInToday(date)

        return Button {
            if let entry, entry.hasActivity {
                selectedDiaryEntry = entry
            } else {
                showingFullDiary = true
            }
        } label: {
            VStack(spacing: 10) {
                HStack {
                    Text(weekday)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isToday ? AppTheme.primaryInk : AppTheme.primaryInk.opacity(0.85))
                    Spacer()
                    Text("\(dayNumber)")
                        .font(.system(size: 12, weight: isToday ? .semibold : .regular))
                        .foregroundStyle(isToday ? AppTheme.primaryInk : AppTheme.secondaryInk)
                }

                if let entry, entry.hasActivity {
                    MontaigneCoverImage(urlString: entry.selectedCoverImageURL) {
                        LinearGradient(
                            colors: [
                                Color.luminousWash(hex: entry.primaryColorHex, intensity: 0.42),
                                Color.luminousWash(hex: entry.secondaryColorHex, intensity: 0.28)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .overlay {
                            Image(systemName: "quote.opening")
                                .font(.caption)
                                .foregroundStyle(Color(hex: entry.primaryColorHex))
                        }
                    }
                    .frame(width: 92, height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.clear)
                        .frame(width: 92, height: 92)
                }
            }
            .padding(10)
            .frame(width: 112)
            .background(
                (entry?.hasActivity == true)
                    ? AppTheme.cardSurface
                    : AppTheme.subtleSurface.opacity(0.6)
            )
        }
        .buttonStyle(.plain)
    }

    private func shortHobonichiWeekday(for date: Date) -> String {
        switch Calendar.current.component(.weekday, from: date) {
        case 1: return "Su"
        case 2: return "M"
        case 3: return "Tu"
        case 4: return "W"
        case 5: return "Th"
        case 6: return "F"
        case 7: return "Sa"
        default: return ""
        }
    }

    private func unfollowPublication(_ pub: Publication) {
        for issue in pub.issues {
            DefaultPublications.deleteIssue(issue, in: modelContext)
        }
        modelContext.delete(pub)
        try? modelContext.save()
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
}

// MARK: - Publications Directory (reached via "Publications →")

struct AllPublicationsDirectoryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Publication.sortOrder) private var publications: [Publication]
    @ObservedObject private var feedService = FeedService.shared
    @State private var showingAddSource = false
    @State private var showingSFPL = false
    @State private var pickIssueForList: IssuePlaylist?

    private var magazines: [Publication] {
        publications
            .filter { $0.category != .substack }
            .sorted { ($0.pinned ? 0 : 1, $1.latestContentDate) < ($1.pinned ? 0 : 1, $0.latestContentDate) }
    }

    private var substacks: [Publication] {
        publications
            .filter { $0.category == .substack }
            .sorted { ($0.pinned ? 0 : 1, $1.latestContentDate) < ($1.pinned ? 0 : 1, $0.latestContentDate) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !magazines.isEmpty {
                    publicationGroup(title: "Magazines", items: magazines)
                }
                if !substacks.isEmpty {
                    publicationGroup(title: "Substacks", items: substacks)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 108)
        }
        .background(AppTheme.paperBackground.ignoresSafeArea())
        .navigationTitle("Publications")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    Task { await feedService.refreshAll(publications: publications, in: modelContext) }
                } label: {
                    if feedService.isRefreshing {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                Button {
                    showingSFPL = true
                } label: {
                    Image(systemName: "building.columns")
                }
                .accessibilityLabel("SF Public Library eMagazines")

                Button {
                    showingAddSource = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showingAddSource) {
            AddSourceSheet()
        }
        .sheet(isPresented: $showingSFPL) {
            SFPLLibrarySheet()
        }
        .sheet(item: $pickIssueForList) { issue in
            PickIssueArticlesForListSheet(issue: issue)
        }
    }

    private func publicationGroup(title: String, items: [Publication]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(AppTheme.uiTitle(18, weight: .bold))
                .foregroundStyle(AppTheme.primaryInk)

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, pub in
                    NavigationLink {
                        if let latest = pub.latestIssue {
                            IssuePlaylistView(issue: latest)
                        } else {
                            PublicationEmptyIssueView(publication: pub)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Circle()
                                .fill(Color(hex: pub.accentHex).opacity(0.15))
                                .frame(width: 42, height: 42)
                                .overlay {
                                    if let avatarURL = pub.resolvedAvatarURL {
                                        AsyncImage(url: avatarURL) { phase in
                                            if case .success(let img) = phase {
                                                img.resizable().scaledToFill()
                                            } else {
                                                Image(systemName: pub.iconSystemName)
                                                    .foregroundStyle(Color(hex: pub.accentHex))
                                            }
                                        }
                                    } else {
                                        Image(systemName: pub.iconSystemName)
                                            .foregroundStyle(Color(hex: pub.accentHex))
                                    }
                                }
                                .clipShape(Circle())

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(pub.name)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(AppTheme.primaryInk)
                                    if pub.pinned {
                                        Image(systemName: "pin.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(AppTheme.secondaryInk)
                                    }
                                }
                                let unread = pub.unreadArticleCount
                                let handleNote = pub.substackHandle.map { "@\($0) · " } ?? ""
                                Text(pub.issues.isEmpty
                                     ? (pub.feedURL.isEmpty ? "Pull via SFPL Flipster" : "\(handleNote)Tap to fetch")
                                     : "\(handleNote)\(unread) unread")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(AppTheme.tertiaryInk)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        if let latest = pub.latestIssue, !latest.articles.isEmpty {
                            Button {
                                pickIssueForList = latest
                            } label: {
                                Label("Add Articles to List…", systemImage: "list.bullet.rectangle.portrait")
                            }
                            Divider()
                        }
                        Button {
                            pub.pinned.toggle()
                            try? modelContext.save()
                        } label: {
                            Label(pub.pinned ? "Unpin" : "Pin to Front", systemImage: pub.pinned ? "pin.slash" : "pin")
                        }
                        if !pub.feedURL.isEmpty {
                            Button {
                                Task { await feedService.refresh(publication: pub, in: modelContext) }
                            } label: {
                                Label("Refresh", systemImage: "arrow.clockwise")
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            for issue in pub.issues {
                                DefaultPublications.deleteIssue(issue, in: modelContext)
                            }
                            modelContext.delete(pub)
                            try? modelContext.save()
                        } label: {
                            Label("Unfollow", systemImage: "trash")
                        }
                    }

                    if idx < items.count - 1 {
                        Divider().padding(.leading, 68)
                    }
                }
            }
            .background(AppTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(AppTheme.subtleBorder, lineWidth: 1))
        }
    }
}

// MARK: - Empty Publication Destination

struct PublicationEmptyIssueView: View {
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
            Circle()
                .fill(Color(hex: publication.accentHex).opacity(0.14))
                .frame(width: 72, height: 72)
                .overlay {
                    Image(systemName: publication.iconSystemName)
                        .font(.title)
                        .foregroundStyle(Color(hex: publication.accentHex))
                }
            Text(publication.name)
                .font(AppTheme.uiTitle(24, weight: .bold))
            Text(usesSFPL ? "Pull the latest offline issue with your SFPL Flipster card." : "No issue playlist fetched yet.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.secondaryInk)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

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
                        ProgressView().tint(.white)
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
        .background(AppTheme.paperBackground.ignoresSafeArea())
        .sheet(isPresented: $showingSFPL) {
            SFPLLibrarySheet(initialMode: .autoSync)
        }
    }
}
