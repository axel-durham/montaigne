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

    @ObservedObject private var feedService = FeedService.shared
    @ObservedObject private var downloader = OfflineDownloader.shared
    @ObservedObject private var flipster = FlipsterImportService.shared

    @State private var selectedPublication: Publication?
    @State private var selectedDiaryEntry: DiaryEntry?
    @State private var showingAccountsHub = false
    @State private var showingAllPublications = false
    @State private var showingFullDiary = false

    private var continueReadingArticle: Article? {
        recentArticles.first { $0.isInProgress }
            ?? recentArticles.first { $0.isSaved && !$0.isRead }
    }

    private var continueReadingIssue: IssuePlaylist? {
        // Prefer an issue the user has started reading or saved, otherwise latest non-empty issue
        if let active = continueReadingArticle?.issue {
            return active
        }
        return issues.first { $0.isSavedToLibrary && $0.readCount < $0.articles.count }
            ?? issues.first { $0.readCount > 0 && $0.readCount < $0.articles.count }
            ?? issues.first { !$0.articles.isEmpty }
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
            .toolbar(.hidden, for: .navigationBar)
            .refreshable {
                await feedService.refreshAll(publications: publications, in: modelContext)
            }
            .task(id: publications.count) {
                if issues.isEmpty && !publications.isEmpty && !feedService.isRefreshing {
                    await feedService.refreshAll(publications: publications, in: modelContext)
                }
            }
            .sheet(isPresented: $showingAccountsHub) {
                AccountConnectionsView()
            }
            .sheet(item: $selectedDiaryEntry) { entry in
                NavigationStack {
                    DiaryDayDetailView(entry: entry)
                }
            }
            .navigationDestination(isPresented: $showingFullDiary) {
                ReadingDiaryView()
            }
            .navigationDestination(isPresented: $showingAllPublications) {
                AllPublicationsDirectoryView()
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

    // MARK: - 1. Compact "Continue reading" Card (Essay + Fanned Magazine Issue)

    private var continueReadingCard: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                if let article = continueReadingArticle {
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
                }

                if continueReadingArticle != nil && continueReadingIssue != nil {
                    Divider()
                        .padding(.horizontal, 16)
                }

                if let issue = continueReadingIssue {
                    NavigationLink {
                        IssuePlaylistView(issue: issue)
                    } label: {
                        continueIssueRow(issue)
                    }
                    .buttonStyle(.plain)
                }

                if continueReadingArticle == nil && continueReadingIssue == nil {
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
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
    }

    private func continueIssueRow(_ issue: IssuePlaylist) -> some View {
        HStack(spacing: 14) {
            FannedIssueCoverStack(issue: issue, size: 52)
                .frame(width: 58, height: 56)

            VStack(alignment: .leading, spacing: 3) {
                Text(issue.publication?.name ?? issue.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AppTheme.primaryInk)
                    .lineLimit(1)

                Text(issueSubtitleDate(issue))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AppTheme.secondaryInk)
                    .lineLimit(1)

                Text("\(issue.articles.count) links")
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.tertiaryInk)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
    }

    private func issueSubtitleDate(_ issue: IssuePlaylist) -> String {
        let stripped = issue.title
            .replacingOccurrences(of: issue.publication?.name ?? "", with: "")
            .replacingOccurrences(of: "·", with: "")
            .replacingOccurrences(of: "(SFPL)", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty && stripped.count <= 26 {
            return stripped
        }
        return DateFormatters.monthDay.string(from: issue.publishedAt)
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
                    ForEach(publications) { pub in
                        publicationStoryBubble(pub)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func publicationStoryBubble(_ pub: Publication) -> some View {
        let unreadCount = pub.issues
            .sorted(by: { $0.publishedAt > $1.publishedAt })
            .first?
            .articles.filter { !$0.isRead }.count ?? 0
        let isMagazineNewIssue = pub.category != .substack && pub.hasUnviewedIssue && unreadCount > 0
        let ringColor: Color = isMagazineNewIssue
            ? Color(hex: "#9B8AF0")
            : (pub.hasUnviewedIssue ? Color(hex: "#DF759F") : AppTheme.subtleBorder)

        return Button {
            pub.hasUnviewedIssue = false
            try? modelContext.save()
            selectedPublication = pub
        } label: {
            VStack(spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        Circle()
                            .strokeBorder(ringColor, lineWidth: pub.hasUnviewedIssue ? 2.5 : 1.2)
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
                    }

                    if pub.requiresSubscription {
                        Circle()
                            .fill(AppTheme.paperBackground)
                            .frame(width: 21, height: 21)
                            .overlay {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            .offset(x: 1, y: 1)
                    }
                }

                Text(pub.shortName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AppTheme.primaryInk)
                    .lineLimit(1)
                    .frame(width: 72)

                if isMagazineNewIssue {
                    Text("New issue")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(hex: "#5846C6"))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color(hex: "#EEEBFF"))
                        .clipShape(Capsule())
                } else if unreadCount > 0 {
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
}

// MARK: - Publications Directory (reached via "Publications →")

struct AllPublicationsDirectoryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Publication.sortOrder) private var publications: [Publication]
    @ObservedObject private var feedService = FeedService.shared
    @State private var showingAddSource = false
    @State private var showingSFPL = false

    private var magazines: [Publication] {
        publications.filter { $0.category != .substack }
    }

    private var substacks: [Publication] {
        publications.filter { $0.category == .substack }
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
    }

    private func publicationGroup(title: String, items: [Publication]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(AppTheme.uiTitle(18, weight: .bold))
                .foregroundStyle(AppTheme.primaryInk)

            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, pub in
                    NavigationLink {
                        if let latest = pub.issues.sorted(by: { $0.publishedAt > $1.publishedAt }).first {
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
                                Text(pub.name)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                let issueCount = pub.issues.count
                                Text(issueCount == 0
                                     ? (pub.feedURL.isEmpty ? "Pull via SFPL Flipster" : "Tap to fetch latest")
                                     : "\(issueCount) issue\(issueCount == 1 ? "" : "s")")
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
