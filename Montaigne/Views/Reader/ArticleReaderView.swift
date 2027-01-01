import ImageIO
import PDFKit
import SwiftData
import SwiftUI
import WebKit

/// Celine Nguyen's editorial Reader & morphing floating Liquid Glass toolbar:
/// - Crisp white reading sheet framed inside the article's subtle k-means color wash
/// - Native-feel text highlighting ("Save quote") in Live Web mode & tap-paragraph quote saving in Reader mode
/// - Morphing floating bottom glass toolbar (inspired by Celine's 1,300-word animation):
///   - Expanded: [Cover] [📖 Reader/Web] [❝ Quotes] [••• More]
///   - Cover tap morphs smoothly into: [Cover  Your library · 1 of N  ↑ ↓] [•••]
///   - Scroll down collapses cleanly into compact: [🔗 domain.com  👓]
/// - Per-article k-means tinted Quotes view
struct ArticleReaderView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \ReadingList.updatedAt, order: .reverse) private var readingLists: [ReadingList]

    private let queue: [Article]
    private let queueName: String

    @State private var currentArticle: Article

    private struct QuoteDraft: Identifiable {
        let id = UUID()
        let text: String
    }

    private enum ToolbarMode: Equatable {
        case expanded
        case queueSwitcher
        case compact
    }

    private struct ReaderBlock: Identifiable, Equatable {
        let id: Int
        let rawText: String
        let figureURL: String?
        let figureCaption: String?

        var isFigure: Bool { figureURL != nil }
    }

    @Namespace private var toolbarNS

    @State private var useWebView: Bool = false
    @State private var hasActivatedWebView: Bool = false
    @State private var userExplicitlyChoseWeb: Bool = false
    @State private var fontSize: CGFloat = 18
    @State private var selectedWebQuote: String = ""
    @State private var activeQuoteDraft: QuoteDraft?
    @State private var showingArticleQuotes = false
    @State private var liveWebView: WKWebView?
    @State private var pdfBridge = LocalPDFSyncBridge()
    @State private var toastMessage: String?
    @State private var toolbarMode: ToolbarMode = .expanded
    @State private var syncController = ReaderSyncController()
    @State private var readerSyncRequest: ReadingSyncRequest?
    @State private var webSyncRequest: ReadingSyncRequest?
    @State private var parsedBlocks: [ReaderBlock] = []
    @State private var showingAddToList = false
    @State private var showingEditNote = false
    @State private var listToast: ListQuickActionToast?
    @State private var listToastDismissTask: Task<Void, Never>?

    private static let readerTopAnchorID = -1

    private var isShowingWebView: Bool {
        useWebView || !currentArticle.isAvailableOffline
    }

    init(article: Article, queue: [Article] = [], queueName: String = "Your library") {
        _currentArticle = State(initialValue: article)
        self.queue = queue.contains(where: { $0.id == article.id }) ? queue : [article]
        self.queueName = queueName
    }

    private var currentIndex: Int {
        queue.firstIndex(where: { $0.id == currentArticle.id }) ?? 0
    }

    private var canStepPrevious: Bool { currentIndex > 0 }
    private var canStepNext: Bool { currentIndex + 1 < queue.count }

    private var cachedSFPLPDFURL: URL? {
        FlipsterImportService.cachedPDFURL(for: currentArticle)
    }

    private var displayDomain: String {
        if cachedSFPLPDFURL != nil {
            let p = FlipsterImportService.startPageNumber(from: currentArticle.url)
            return "\(currentArticle.publicationName) · p. \(p)"
        }
        return DateFormatters.shortDisplayURL(currentArticle.url)?.host ?? currentArticle.publicationName
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // Subtle k-means color frame behind status bar and sheet edges
            Color.luminousWash(hex: currentArticle.keyColorHex, intensity: 0.24)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.4), value: currentArticle.keyColorHex)

            // Framed crisp white reading sheet
            // Keeps Reader & (once opened) Web/PDF warm in a ZStack so switching back and forth
            // is instant, preserves scroll/DOM state, and syncs cleanly to the exact reading spot.
            VStack(spacing: 0) {
                ZStack {
                    if currentArticle.isAvailableOffline {
                        cleanReaderBody
                            .opacity(isShowingWebView ? 0 : 1)
                            .allowsHitTesting(!isShowingWebView)
                            .accessibilityHidden(isShowingWebView)
                    }

                    if hasActivatedWebView || isShowingWebView {
                        webReaderBody
                            .opacity(isShowingWebView ? 1 : 0)
                            .allowsHitTesting(isShowingWebView)
                            .accessibilityHidden(!isShowingWebView)
                    }
                }
                .id(currentArticle.id)
            }
            .background(AppTheme.cardSurface)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 22))
            .shadow(color: .black.opacity(0.06), radius: 12, y: -2)
            .padding(.top, 6)
            .ignoresSafeArea(edges: .bottom)

            // Floating top back + one-tap "To read" pill (hidden while deeply scrolled in compact mode)
            if toolbarMode != .compact {
                VStack {
                    HStack {
                        GlassCircleButton(systemName: "chevron.left", size: 38, iconSize: 15) {
                            dismiss()
                        }
                        Spacer()
                        ArticleQuickListButton(
                            article: currentArticle,
                            lists: readingLists,
                            style: .glassCircle(size: 38),
                            onQuickToggled: { outcome in
                                showListToast(article: currentArticle, outcome: outcome)
                            },
                            onOpenListPicker: {
                                showingAddToList = true
                            }
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    Spacer()
                }
                .transition(.opacity)
            }

            // Floating "Save quote" action pill when text is highlighted in Web mode
            if !selectedWebQuote.isEmpty && (useWebView || !currentArticle.isAvailableOffline) {
                Button {
                    activeQuoteDraft = QuoteDraft(text: selectedWebQuote)
                } label: {
                    HStack(spacing: 12) {
                        Label("Save quote", systemImage: "quote.opening")
                            .font(.system(size: 14, weight: .semibold))
                        Divider().frame(height: 14)
                        Button("Copy") {
                            UIPasteboard.general.string = selectedWebQuote
                            selectedWebQuote = ""
                            showToast("Copied passage")
                        }
                        .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(AppTheme.primaryInk)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.75), lineWidth: 0.8))
                    .shadow(color: .black.opacity(0.16), radius: 14, y: 5)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 86)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // Subtle feedback toast (interactive list toast takes precedence over plain toast)
            if let listToast {
                ListActionToastBanner(toast: listToast) {
                    dismissListToast()
                    showingAddToList = true
                }
                .padding(.bottom, 86)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let toastMessage {
                Text(toastMessage)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AppTheme.primaryInk)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.65), lineWidth: 0.7))
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                    .padding(.bottom, 86)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }

            // Signature morphing Liquid Glass bottom reader toolbar
            morphingBottomToolbar
                .padding(.bottom, 16)
        }
        .toolbar(.hidden, for: .navigationBar)
        .enableSwipeBack()
        .onAppear {
            MontaigneChromeState.shared.isTabBarHidden = true
            prepareCurrentArticle()
        }
        .onDisappear {
            MontaigneChromeState.shared.isTabBarHidden = false
            persistCurrentPosition(for: currentArticle)
        }
        .onChange(of: currentArticle.id) { _, _ in
            selectedWebQuote = ""
            liveWebView = nil
            pdfBridge.reset()
            prepareCurrentArticle()
        }
        .onChange(of: currentArticle.cachedPlainText) { _, newValue in
            rebuildParsedBlocks(from: newValue)
        }
        .sheet(item: $activeQuoteDraft) { draft in
            QuoteComposerSheet(
                initialText: draft.text,
                sourceTitle: currentArticle.title,
                onSave: { text, note in
                    saveQuote(text: text, note: note)
                }
            )
        }
        .fullScreenCover(isPresented: $showingArticleQuotes) {
            PerArticleQuotesView(
                article: currentArticle,
                onAddQuote: {
                    showingArticleQuotes = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        activeQuoteDraft = QuoteDraft(text: "")
                    }
                }
            )
        }
        .sheet(isPresented: $showingAddToList) {
            AddToListSheet(article: currentArticle)
        }
        .sheet(isPresented: $showingEditNote) {
            EditArticleNoteSheet(article: currentArticle)
        }
    }

    // MARK: - Morphing Liquid Glass Bottom Toolbar (Video 2 Animation)

    private var morphingBottomToolbar: some View {
        Group {
            switch toolbarMode {
            case .compact:
                // Minimal collapsed pill: [🔗 newyorker.com  👓]
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                            toolbarMode = .expanded
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "link")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AppTheme.secondaryInk)
                            Text(displayDomain)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(AppTheme.primaryInk)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)

                    Button {
                        toggleReaderWebMode()
                    } label: {
                        Image(systemName: "eyeglasses")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(useWebView ? AppTheme.secondaryInk : AppTheme.primaryInk)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
                .matchedGeometryEffect(id: "readerToolbarShell", in: toolbarNS)
                .transition(.scale(scale: 0.92).combined(with: .opacity))

            case .expanded:
                // 4 floating glass pills: [Cover] [📖] [❝] [•••]
                HStack(spacing: 10) {
                    // 1. Cover pill -> taps to morph into queue switcher
                    Button {
                        withAnimation(.spring(response: 0.38, dampingFraction: 0.80)) {
                            toolbarMode = .queueSwitcher
                        }
                    } label: {
                        coverThumbPill
                            .matchedGeometryEffect(id: "coverThumb", in: toolbarNS)
                            .padding(5)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                            .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
                    }
                    .buttonStyle(.plain)
                    .matchedGeometryEffect(id: "switcherPill", in: toolbarNS)

                    // 2. Wide Reader / Web mode toggle pill
                    Button {
                        toggleReaderWebMode()
                    } label: {
                        Image(systemName: useWebView ? "book.closed.fill" : "book.fill")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(AppTheme.primaryInk)
                            .frame(width: 96, height: 48)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                            .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(useWebView ? "Switch to Clean Reader" : "Switch to Web View")

                    // 3. Per-article Quotes circle
                    Button {
                        showingArticleQuotes = true
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "quote.opening")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(AppTheme.primaryInk)
                                .frame(width: 48, height: 48)
                                .background(.ultraThinMaterial, in: Circle())
                                .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                                .shadow(color: .black.opacity(0.12), radius: 12, y: 5)

                            if !currentArticle.quotes.isEmpty {
                                Text("\(currentArticle.quotes.count)")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color(hex: currentArticle.keyColorHex), in: Capsule())
                                    .offset(x: 3, y: -2)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Article Quotes")

                    // 4. More menu circle
                    moreOptionsMenu
                }
                .matchedGeometryEffect(id: "readerToolbarShell", in: toolbarNS)

            case .queueSwitcher:
                // Morphed wide switcher pill: [Cover  Your library · 1 of N  ↑ ↓] + [•••]
                HStack(spacing: 10) {
                    HStack(spacing: 12) {
                        Button {
                            withAnimation(.spring(response: 0.36, dampingFraction: 0.82)) {
                                toolbarMode = .expanded
                            }
                        } label: {
                            coverThumbPill
                                .matchedGeometryEffect(id: "coverThumb", in: toolbarNS)
                        }
                        .buttonStyle(.plain)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(queueName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(AppTheme.primaryInk)
                                .lineLimit(1)
                            Text("\(currentIndex + 1) of \(queue.count)")
                                .font(.system(size: 12))
                                .foregroundStyle(AppTheme.secondaryInk)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 14) {
                            Button {
                                if canStepPrevious {
                                    persistCurrentPosition(for: currentArticle)
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        currentArticle = queue[currentIndex - 1]
                                    }
                                }
                            } label: {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(canStepPrevious ? AppTheme.primaryInk : AppTheme.tertiaryInk)
                            }
                            .buttonStyle(.plain)
                            .disabled(!canStepPrevious)

                            Button {
                                if canStepNext {
                                    persistCurrentPosition(for: currentArticle)
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        currentArticle = queue[currentIndex + 1]
                                    }
                                }
                            } label: {
                                Image(systemName: "arrow.down")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(canStepNext ? AppTheme.primaryInk : AppTheme.tertiaryInk)
                            }
                            .buttonStyle(.plain)
                            .disabled(!canStepNext)
                        }
                        .padding(.trailing, 8)
                    }
                    .padding(5)
                    .frame(height: 48)
                    .frame(maxWidth: 266)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
                    .matchedGeometryEffect(id: "switcherPill", in: toolbarNS)

                    moreOptionsMenu
                }
                .matchedGeometryEffect(id: "readerToolbarShell", in: toolbarNS)
            }
        }
        .padding(.horizontal, 18)
    }

    private var coverThumbPill: some View {
        MontaigneCoverImage(urlString: currentArticle.coverImageURL ?? currentArticle.issue?.coverImageURL) {
            LinearGradient(
                colors: [
                    Color(hex: currentArticle.keyColorHex).opacity(0.85),
                    Color(hex: currentArticle.keyColorHex).opacity(0.45)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .overlay {
                Image(systemName: "doc.text")
                    .font(.caption)
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 38, height: 38)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var moreOptionsMenu: some View {
        let articleLists = ReadingListManager.listsContaining(currentArticle.id, in: readingLists)
        let isInToRead = articleLists.contains(where: \.isDefaultToRead)

        return Menu {
            Button {
                let outcome = ReadingListManager.toggleToRead(for: currentArticle, in: modelContext)
                showListToast(article: currentArticle, outcome: outcome)
            } label: {
                Label(
                    isInToRead ? "Remove from \"To read\"" : "Add to \"To read\"",
                    systemImage: isInToRead ? "bookmark.slash" : "bookmark.fill"
                )
            }

            Button {
                showingAddToList = true
            } label: {
                Label(
                    articleLists.isEmpty ? "Add to List…" : "Lists (\(articleLists.count))…",
                    systemImage: "list.bullet.rectangle.portrait"
                )
            }

            Button {
                toggleSaved()
            } label: {
                Label(
                    currentArticle.isSaved ? "Saved in Library" : "Save to Library & Diary",
                    systemImage: currentArticle.isSaved ? "book.fill" : "book"
                )
            }

            Button {
                showingEditNote = true
            } label: {
                Label(
                    (currentArticle.userNote?.isEmpty == false) ? "Edit Link Note" : "Add Link Note",
                    systemImage: "note.text"
                )
            }

            Button {
                toggleFinished()
            } label: {
                Label(
                    currentArticle.isRead ? "Mark Unread" : "Mark as Finished",
                    systemImage: currentArticle.isRead ? "circle" : "checkmark.circle.fill"
                )
            }

            Divider()

            Button {
                captureFromLiveWebViewOrQueue()
            } label: {
                Label(
                    currentArticle.isAvailableOffline ? "Re-capture Offline Copy" : "Save Offline Copy",
                    systemImage: "arrow.down.circle"
                )
            }

            if !useWebView && currentArticle.isAvailableOffline {
                Divider()
                Button {
                    fontSize = min(26, fontSize + 2)
                } label: {
                    Label("Larger Text", systemImage: "textformat.size.larger")
                }
                Button {
                    fontSize = max(14, fontSize - 2)
                } label: {
                    Label("Smaller Text", systemImage: "textformat.size.smaller")
                }
            }

            Divider()

            Button {
                activeQuoteDraft = QuoteDraft(text: "")
            } label: {
                Label("Add Quote Manually", systemImage: "plus.bubble")
            }

            if let shareURL = URL(string: currentArticle.url) {
                ShareLink(item: shareURL) {
                    Label("Share Link", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(AppTheme.primaryInk)
                .frame(width: 48, height: 48)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
        }
    }

    // MARK: - Clean Offline Reader

    private var cleanReaderBody: some View {
        let blocks = parsedBlocks

        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    // Editorial masthead header
                    VStack(alignment: .leading, spacing: 10) {
                        Text(currentArticle.publicationName.uppercased())
                            .font(.system(size: 11, weight: .bold))
                            .tracking(1.3)
                            .foregroundStyle(Color(hex: currentArticle.keyColorHex))

                        Text(currentArticle.title)
                            .font(AppTheme.serifTitle(28, weight: .bold))
                            .foregroundStyle(AppTheme.primaryInk)

                        HStack(spacing: 6) {
                            if !currentArticle.author.isEmpty {
                                Text(currentArticle.author)
                            }
                            if let date = currentArticle.publishedAt {
                                Text("·")
                                Text(DateFormatters.shortDate.string(from: date))
                            }
                            Text("·")
                            Text("\(currentArticle.estimatedMinutes) min read")
                        }
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.secondaryInk)
                    }
                    .padding(.top, 52)
                    .id(Self.readerTopAnchorID)

                    // For SFPL magazine issues, skip repeating the issue front cover at the top of every article
                    // (each article displays its own cropped inline figures, and the issue cover lives in the bottom switcher pill).
                    let isRedundantIssueCover = FlipsterImportService.isSFPLArticle(currentArticle)
                    if !isRedundantIssueCover, let coverURL = currentArticle.coverImageURL, !coverURL.isEmpty {
                        MontaigneCoverImage(urlString: coverURL) {
                            EmptyView()
                        }
                        .frame(maxHeight: 240)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    Text("Tap any paragraph to save it as a quote.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 12)
                        .background(Color.luminousWash(hex: currentArticle.keyColorHex, intensity: 0.20))
                        .clipShape(Capsule())

                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(blocks) { block in
                            readerBlockView(block)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .id(block.id)
                                .background(
                                    GeometryReader { geo in
                                        let f = geo.frame(in: .named("readerScroll"))
                                        Color.clear.preference(
                                            key: VisibleReaderBlocksKey.self,
                                            value: [
                                                block.id: ReaderBlockFrame(
                                                    minY: Int(f.minY.rounded()),
                                                    maxY: Int(f.maxY.rounded())
                                                )
                                            ]
                                        )
                                    }
                                )
                                .onTapGesture {
                                    if !block.isFigure {
                                        activeQuoteDraft = QuoteDraft(text: block.rawText)
                                    }
                                }
                        }

                        Divider().padding(.vertical, 12)

                        Button {
                            toggleFinished()
                        } label: {
                            HStack {
                                Image(systemName: currentArticle.isRead ? "checkmark.circle.fill" : "checkmark.circle")
                                Text(currentArticle.isRead ? "Finished Reading" : "Mark Piece as Finished")
                            }
                            .font(.system(size: 16, weight: .semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(currentArticle.isRead ? AppTheme.accentSage : AppTheme.primaryInk)
                            .foregroundStyle(AppTheme.paperBackground)
                            .clipShape(Capsule())
                        }
                        .padding(.bottom, 108)
                        .onAppear {
                            guard !isShowingWebView, !syncController.isRestoringReaderScroll else { return }
                            if blocks.count >= 4 {
                                currentArticle.readProgress = 1.0
                                currentArticle.isRead = true
                            }
                        }
                    }
                }
                .padding(.horizontal, 24)
            }
            .coordinateSpace(name: "readerScroll")
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { syncController.viewportHeight = max(240, geo.size.height) }
                        .onChange(of: geo.size.height) { _, newHeight in
                            syncController.viewportHeight = max(240, newHeight)
                        }
                }
            )
            .onPreferenceChange(VisibleReaderBlocksKey.self) { frames in
                handleReaderVisibleFrames(frames)
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    if toolbarMode == .compact || toolbarMode == .queueSwitcher {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) {
                            toolbarMode = .expanded
                        }
                    }
                }
            )
            .onAppear {
                if let req = readerSyncRequest,
                   req.id != syncController.lastAppliedReaderSyncID,
                   !blocks.isEmpty {
                    syncController.lastAppliedReaderSyncID = req.id
                    restoreReaderScroll(to: req.anchor, proxy: proxy)
                }
            }
            .onChange(of: readerSyncRequest?.id) { _, _ in
                guard let req = readerSyncRequest,
                      req.id != syncController.lastAppliedReaderSyncID,
                      !blocks.isEmpty else { return }
                syncController.lastAppliedReaderSyncID = req.id
                restoreReaderScroll(to: req.anchor, proxy: proxy)
            }
            .onChange(of: blocks.count) { _, newCount in
                guard newCount > 0,
                      let req = readerSyncRequest,
                      req.id != syncController.lastAppliedReaderSyncID else { return }
                syncController.lastAppliedReaderSyncID = req.id
                restoreReaderScroll(to: req.anchor, proxy: proxy)
            }
        }
    }

    private func handleReaderVisibleFrames(_ frames: [Int: ReaderBlockFrame]) {
        syncController.lastMeasuredFrames = frames
        guard !isShowingWebView, !syncController.isRestoringReaderScroll, !parsedBlocks.isEmpty else {
            return
        }

        let readingLine = min(115, max(64, Int((syncController.viewportHeight * 0.12).rounded())))

        // If the very first block is still well below the reading line, the masthead is filling the top
        if let firstFrame = frames[0], firstFrame.minY > readingLine + 56 {
            recordLiveAnchor(.top, fromReader: true)
            return
        }

        let sorted = frames.sorted { $0.key < $1.key }
        var chosen: (id: Int, frame: ReaderBlockFrame)?

        for (id, frame) in sorted {
            if frame.minY <= readingLine && frame.maxY >= readingLine {
                chosen = (id, frame)
                break
            }
            if frame.minY > readingLine {
                chosen = (id, frame)
                break
            }
        }
        if chosen == nil, let last = sorted.last {
            chosen = (last.key, last.value)
        }
        guard let selected = chosen, parsedBlocks.indices.contains(selected.id) else { return }

        let blockHeight = max(1, selected.frame.maxY - selected.frame.minY)
        let intra = min(1.0, max(0.0, Double(readingLine - selected.frame.minY) / Double(blockHeight)))
        let snippets = extractReaderSnippets(around: selected.id)
        let ratio = ReadingAnchorMatcher.weightedRatio(
            blockIndex: selected.id,
            intraBlockFraction: intra,
            weights: syncController.blockWeights
        )

        let anchor = ReadingAnchor(
            ratio: ratio,
            anchorText: snippets.primary,
            secondaryAnchorText: snippets.secondary,
            intraBlockFraction: intra,
            readerBlockIndex: selected.id,
            atTop: false
        )
        recordLiveAnchor(anchor, fromReader: true)
    }

    private func extractReaderSnippets(around index: Int) -> (primary: String?, secondary: String?) {
        guard parsedBlocks.indices.contains(index) else { return (nil, nil) }

        func textForBlock(_ idx: Int) -> String? {
            guard parsedBlocks.indices.contains(idx) else { return nil }
            let block = parsedBlocks[idx]
            if block.isFigure {
                let cap = block.figureCaption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return cap.count >= 18 ? String(cap.prefix(240)) : nil
            }
            let trimmed = block.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(280))
        }

        func nearestTextBlock(startingAt start: Int, step: Int) -> (Int, String)? {
            var cursor = start
            while parsedBlocks.indices.contains(cursor) {
                if !parsedBlocks[cursor].isFigure, let t = textForBlock(cursor), t.count >= 12 {
                    return (cursor, t)
                }
                cursor += step
            }
            return nil
        }

        var primary = textForBlock(index)
        var primaryIdx = index
        if primary == nil {
            if let next = nearestTextBlock(startingAt: index + 1, step: 1) {
                primaryIdx = next.0
                primary = next.1
            } else if let prev = nearestTextBlock(startingAt: index - 1, step: -1) {
                primaryIdx = prev.0
                primary = prev.1
            }
        }

        var secondary: String?
        if let next = nearestTextBlock(startingAt: primaryIdx + 1, step: 1) {
            secondary = String(next.1.prefix(200))
        } else if let prev = nearestTextBlock(startingAt: primaryIdx - 1, step: -1) {
            secondary = String(prev.1.prefix(200))
        }

        return (primary, secondary)
    }

    private func restoreReaderScroll(to anchor: ReadingAnchor, proxy: ScrollViewProxy) {
        guard !parsedBlocks.isEmpty else { return }

        let token = syncController.beginReaderRestore()
        let candidates = parsedBlocks.map {
            ReadingAnchorMatcher.BlockCandidate(
                id: $0.id,
                rawText: $0.rawText,
                isFigure: $0.isFigure,
                figureCaption: $0.figureCaption
            )
        }
        let resolved = ReadingAnchorMatcher.resolveReaderTarget(
            for: anchor,
            blocks: candidates,
            weights: syncController.blockWeights
        )
        let targetID = resolved?.blockID ?? Self.readerTopAnchorID
        let anchorPoint: UnitPoint = (resolved == nil) ? .top : UnitPoint(x: 0.5, y: 0.12)

        syncController.toolbarDirectionAnchorRatio = anchor.ratio
        syncController.lastObservedRatio = anchor.ratio

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            guard syncController.isRestoreCurrent(token) else { return }
            proxy.scrollTo(targetID, anchor: anchorPoint)

            // Second settle pass once LazyVStack has materialized true heights around the target
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard syncController.isRestoreCurrent(token) else { return }
                if let resolvedID = resolved?.blockID {
                    let expectedY = Int((syncController.viewportHeight * 0.12).rounded())
                    let measured = syncController.lastMeasuredFrames[resolvedID]
                    if measured == nil || abs((measured?.minY ?? 0) - expectedY) > 48 {
                        proxy.scrollTo(resolvedID, anchor: anchorPoint)
                    }
                } else {
                    proxy.scrollTo(Self.readerTopAnchorID, anchor: .top)
                }

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                    syncController.endReaderRestore(token: token)
                }
            }
        }
    }

    @ViewBuilder
    private func readerBlockView(_ block: ReaderBlock) -> some View {
        if let url = block.figureURL {
            inlineFigureView(urlString: url, caption: block.figureCaption ?? "")
        } else {
            readerTextParagraphView(block.rawText)
        }
    }

    @ViewBuilder
    private func inlineFigureView(urlString: String, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CachedFigureImageView(urlString: urlString)

            if !caption.isEmpty {
                Text(caption)
                    .font(.system(size: 13, weight: .regular))
                    .italic()
                    .lineSpacing(3)
                    .foregroundStyle(AppTheme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("reader_inline_figure")
    }

    @ViewBuilder
    private func readerTextParagraphView(_ trimmed: String) -> some View {
        let hasLetters = trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
        let isDinkus = trimmed == "♦" || trimmed == "* * *" || trimmed == "✦" || trimmed == "• •" || trimmed == "•" || trimmed == "• • •"
        let isByline = trimmed.hasPrefix("BY ") && trimmed.count <= 52
        let isSectionHeader = hasLetters && trimmed == trimmed.uppercased() && trimmed.count >= 3 && trimmed.count <= 68 && !trimmed.contains("|")
        let deptSplit: (String, String)? = {
            guard let pipeIdx = trimmed.firstIndex(of: "|") else { return nil }
            let prefix = String(trimmed[..<pipeIdx]).trimmingCharacters(in: .whitespaces)
            let rest = String(trimmed[trimmed.index(after: pipeIdx)...]).trimmingCharacters(in: .whitespaces)
            guard !prefix.isEmpty, prefix.count <= 28, prefix == prefix.uppercased(), !rest.isEmpty else { return nil }
            return (prefix, rest)
        }()

        if isDinkus {
            Text(trimmed)
                .font(.subheadline)
                .foregroundStyle(Color(hex: currentArticle.keyColorHex))
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 6)
        } else if isByline {
            Text(trimmed)
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(AppTheme.secondaryInk)
                .padding(.bottom, 4)
        } else if isSectionHeader {
            VStack(alignment: .leading, spacing: 6) {
                Divider().padding(.top, 8)
                Text(trimmed)
                    .font(.system(size: max(13, fontSize - 4), weight: .semibold, design: .serif))
                    .tracking(1.2)
                    .foregroundStyle(Color(hex: currentArticle.keyColorHex))
            }
            .padding(.top, 4)
        } else if let (dept, body) = deptSplit {
            VStack(alignment: .leading, spacing: 8) {
                Divider().padding(.top, 8)
                Text(dept)
                    .font(.caption.weight(.bold))
                    .tracking(1.3)
                    .foregroundStyle(Color(hex: currentArticle.keyColorHex))
                Text(body)
                    .font(AppTheme.serifBody(fontSize))
                    .lineSpacing(7)
                    .foregroundStyle(AppTheme.primaryInk)
            }
            .padding(.top, 2)
        } else {
            Text(trimmed)
                .font(AppTheme.serifBody(fontSize))
                .lineSpacing(7)
                .foregroundStyle(AppTheme.primaryInk)
        }
    }

    // MARK: - Authenticated Web Reader / Native Offline Magazine PDF View

    private var pdfEndPageHint: Int? {
        let start = FlipsterImportService.startPageNumber(from: currentArticle.url)
        let siblings = currentArticle.issue?.sortedArticles ?? queue
        let nextStarts = siblings
            .map { FlipsterImportService.startPageNumber(from: $0.url) }
            .filter { $0 > start }
        if let nextStart = nextStarts.min() {
            return nextStart
        }
        return nil
    }

    @ViewBuilder
    private var webReaderBody: some View {
        if let pdfURL = cachedSFPLPDFURL {
            LocalMagazinePDFView(
                pdfURL: pdfURL,
                startPage: FlipsterImportService.startPageNumber(from: currentArticle.url),
                endPageHint: pdfEndPageHint,
                estimatedMinutes: currentArticle.estimatedMinutes,
                syncRequest: webSyncRequest,
                bridge: pdfBridge,
                onSelectionChanged: { selected in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedWebQuote = selected.count >= 4 ? selected : ""
                    }
                },
                onAnchorChanged: { anchor in
                    guard isShowingWebView else { return }
                    recordLiveAnchor(anchor, fromReader: false)
                }
            )
            .id("\(currentArticle.id)-\(pdfURL.lastPathComponent)")
        } else if let url = URL(string: currentArticle.url) {
            AuthenticatedWebView(
                url: url,
                enableSelectionBridge: true,
                allowsBackForwardGestures: false,
                initialScrollProgress: currentArticle.isRead ? 0 : currentArticle.readProgress,
                syncRequest: webSyncRequest,
                onSelectionChanged: { selected in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        selectedWebQuote = selected.count >= 4 ? selected : ""
                    }
                },
                onAnchorChanged: { anchor in
                    guard isShowingWebView else { return }
                    recordLiveAnchor(anchor, fromReader: false)
                },
                onWebViewReady: { wv in
                    liveWebView = wv
                }
            )
        }
    }

    // MARK: - Actions & Scroll Collapsing

    private func prepareCurrentArticle() {
        currentArticle.lastOpenedAt = Date()
        userExplicitlyChoseWeb = false
        let startInWeb = !currentArticle.isAvailableOffline
        useWebView = startInWeb
        hasActivatedWebView = startInWeb

        if let cached = currentArticle.cachedPlainText, cached.contains("&") {
            let decoded = FeedService.decodeHTMLEntities(cached)
            if decoded != cached { currentArticle.cachedPlainText = decoded }
        }
        if currentArticle.title.contains("&") {
            currentArticle.title = FeedService.decodeHTMLEntities(currentArticle.title)
        }
        if currentArticle.excerpt.contains("&") {
            currentArticle.excerpt = FeedService.decodeHTMLEntities(currentArticle.excerpt)
        }
        rebuildParsedBlocks(from: currentArticle.cachedPlainText)

        // Determine initial anchor for this session (respecting saved anchor unless finished)
        let initialAnchor: ReadingAnchor
        if currentArticle.isRead {
            initialAnchor = .top
        } else if let savedAnchor = ReadingPositionStore.shared.load(for: currentArticle.id) {
            initialAnchor = savedAnchor
        } else if currentArticle.readProgress > 0.085 {
            initialAnchor = ReadingAnchor(ratio: currentArticle.readProgress, atTop: false)
        } else {
            initialAnchor = .top
        }

        syncController.resetForNewArticle(
            initialAnchor: initialAnchor,
            persistedProgress: currentArticle.readProgress
        )

        if !initialAnchor.atTop {
            let req = ReadingSyncRequest(anchor: initialAnchor)
            if startInWeb {
                webSyncRequest = req
                readerSyncRequest = nil
            } else {
                readerSyncRequest = req
                webSyncRequest = nil
            }
        } else {
            readerSyncRequest = nil
            webSyncRequest = nil
        }

        try? modelContext.save()

        // Asterisk & Empty Set articles are free static HTML — auto-fetch Clean Reader copy instantly
        if !currentArticle.isAvailableOffline && (
            FeedService.isAsteriskArticleURL(currentArticle.url)
                || FeedService.isEmptySetArticleURL(currentArticle.url)
        ) {
            let targetID = currentArticle.id
            let targetURL = currentArticle.url
            Task {
                let extracted: FeedService.ExtractedWebArticle?
                if FeedService.isAsteriskArticleURL(targetURL) {
                    extracted = await FeedService.fetchAsteriskArticleContent(for: targetURL)
                } else {
                    extracted = await FeedService.fetchEmptySetArticleContent(for: targetURL)
                }
                guard let extracted else { return }
                await MainActor.run {
                    guard currentArticle.id == targetID else { return }
                    currentArticle.cachedPlainText = extracted.plainText
                    currentArticle.cachedReaderHTML = extracted.html
                    currentArticle.downloadedAt = Date()
                    currentArticle.offlineState = .downloaded
                    currentArticle.downloadErrorMessage = nil
                    currentArticle.estimatedMinutes = extracted.estimatedMinutes
                    if currentArticle.author.isEmpty && !extracted.author.isEmpty {
                        currentArticle.author = extracted.author
                    }
                    if currentArticle.coverImageURL == nil, let img = extracted.imageURL, !img.isEmpty {
                        currentArticle.coverImageURL = img
                    }
                    try? modelContext.save()
                    rebuildParsedBlocks(from: extracted.plainText)
                    if !userExplicitlyChoseWeb {
                        let wv = liveWebView
                        Task { @MainActor in
                            if let wv,
                               let captured = await AuthenticatedWebView.captureCurrentAnchor(
                                   from: wv,
                                   requireUserMovement: false
                               ),
                               currentArticle.id == targetID {
                                syncController.currentAnchor = captured
                            }
                            guard currentArticle.id == targetID, !userExplicitlyChoseWeb else { return }
                            if !syncController.currentAnchor.atTop {
                                readerSyncRequest = ReadingSyncRequest(anchor: syncController.currentAnchor)
                            }
                            withAnimation(.easeInOut(duration: 0.22)) {
                                useWebView = false
                            }
                        }
                    }
                }
            }
        }
    }

    private func rebuildParsedBlocks(from plainText: String?) {
        let rawParagraphs = (plainText ?? "")
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        parsedBlocks = rawParagraphs.enumerated().map { idx, text in
            if let fig = PDFInlineFigureMarker.parse(text) {
                return ReaderBlock(id: idx, rawText: text, figureURL: fig.url, figureCaption: fig.caption)
            }
            return ReaderBlock(id: idx, rawText: text, figureURL: nil, figureCaption: nil)
        }
        let candidates = parsedBlocks.map {
            ReadingAnchorMatcher.BlockCandidate(
                id: $0.id,
                rawText: $0.rawText,
                isFigure: $0.isFigure,
                figureCaption: $0.figureCaption
            )
        }
        syncController.blockWeights = ReadingAnchorMatcher.blockWeights(for: candidates)
    }

    private func recordLiveAnchor(_ anchor: ReadingAnchor, fromReader: Bool) {
        syncController.currentAnchor = anchor
        let ratio = anchor.ratio

        // Throttle SwiftData @Model writes during scroll so scrolling never triggers
        // cascading @Observable re-renders across ArticleReaderView and ExploreView.
        if !currentArticle.isRead {
            if abs(ratio - syncController.lastPersistedProgress) >= 0.05 || ratio >= 0.96 {
                currentArticle.readProgress = ratio >= 0.96 ? 1.0 : min(0.98, ratio)
                syncController.lastPersistedProgress = currentArticle.readProgress
                if ratio >= 0.96 {
                    currentArticle.isRead = true
                }
            }
        }

        // Responsive directional toolbar collapse/expand
        let prevRatio = syncController.lastObservedRatio
        if ratio > prevRatio {
            if syncController.lastScrollDirection < 0 {
                syncController.toolbarDirectionAnchorRatio = prevRatio
            }
            syncController.lastScrollDirection = 1
            if ratio - syncController.toolbarDirectionAnchorRatio > 0.045
                && ratio > 0.08
                && toolbarMode == .expanded {
                syncController.toolbarDirectionAnchorRatio = ratio
                withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
                    toolbarMode = .compact
                }
            }
        } else if ratio < prevRatio {
            if syncController.lastScrollDirection > 0 {
                syncController.toolbarDirectionAnchorRatio = prevRatio
            }
            syncController.lastScrollDirection = -1
            if (syncController.toolbarDirectionAnchorRatio - ratio > 0.035 || anchor.atTop || ratio < 0.04)
                && toolbarMode == .compact {
                syncController.toolbarDirectionAnchorRatio = ratio
                withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
                    toolbarMode = .expanded
                }
            }
        }
        syncController.lastObservedRatio = ratio
    }

    private func persistCurrentPosition(for article: Article) {
        let anchor = syncController.currentAnchor
        if !article.isRead {
            article.readProgress = anchor.atTop ? 0 : min(0.98, anchor.ratio)
            if anchor.ratio >= 0.96 {
                article.isRead = true
                article.readProgress = 1.0
            }
        }
        if anchor.atTop {
            ReadingPositionStore.shared.clear(for: article.id)
        } else {
            ReadingPositionStore.shared.save(anchor, for: article.id)
        }
        try? modelContext.save()
    }

    private func toggleReaderWebMode() {
        if !currentArticle.isAvailableOffline && useWebView {
            captureFromLiveWebViewOrQueue()
            return
        }

        if !useWebView {
            // Switching Clean Reader -> Web / PDF View
            let snapshot = syncController.currentAnchor
            if !snapshot.atTop {
                ReadingPositionStore.shared.save(snapshot, for: currentArticle.id)
            }
            syncController.webEnteredFromReader = true
            syncController.toolbarDirectionAnchorRatio = snapshot.ratio
            syncController.lastObservedRatio = snapshot.ratio
            webSyncRequest = ReadingSyncRequest(anchor: snapshot)
            hasActivatedWebView = true
            withAnimation(.easeInOut(duration: 0.22)) {
                useWebView = true
                userExplicitlyChoseWeb = true
            }
        } else if cachedSFPLPDFURL != nil {
            // Switching Offline Magazine PDF -> Clean Reader
            if let captured = pdfBridge.captureCurrentAnchor(requireUserMovement: syncController.webEnteredFromReader) {
                syncController.currentAnchor = captured
                if !captured.atTop {
                    ReadingPositionStore.shared.save(captured, for: currentArticle.id)
                }
            }
            let target = syncController.currentAnchor
            syncController.webEnteredFromReader = false
            syncController.toolbarDirectionAnchorRatio = target.ratio
            syncController.lastObservedRatio = target.ratio
            selectedWebQuote = ""
            readerSyncRequest = ReadingSyncRequest(anchor: target)
            withAnimation(.easeInOut(duration: 0.22)) {
                useWebView = false
                userExplicitlyChoseWeb = false
            }
        } else {
            // Switching Live Web View -> Clean Reader (capture exact live DOM spot first)
            let wv = liveWebView
            let requireMovement = syncController.webEnteredFromReader
            let articleID = currentArticle.id
            Task { @MainActor in
                if let wv,
                   let captured = await AuthenticatedWebView.captureCurrentAnchor(
                       from: wv,
                       requireUserMovement: requireMovement
                   ),
                   currentArticle.id == articleID {
                    syncController.currentAnchor = captured
                    if !captured.atTop {
                        ReadingPositionStore.shared.save(captured, for: articleID)
                    }
                }
                guard currentArticle.id == articleID else { return }
                let target = syncController.currentAnchor
                syncController.webEnteredFromReader = false
                syncController.toolbarDirectionAnchorRatio = target.ratio
                syncController.lastObservedRatio = target.ratio
                selectedWebQuote = ""
                readerSyncRequest = ReadingSyncRequest(anchor: target)
                withAnimation(.easeInOut(duration: 0.22)) {
                    useWebView = false
                    userExplicitlyChoseWeb = false
                }
            }
        }
    }

    private func saveQuote(text: String, note: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let kind: QuoteSourceKind = (currentArticle.issue?.publication?.category == .substack) ? .substack : .article
        let effectiveCover = currentArticle.coverImageURL ?? currentArticle.issue?.coverImageURL
        let quote = Quote(
            text: trimmed,
            note: note,
            sourceTitle: currentArticle.title,
            sourceAuthor: currentArticle.author,
            publicationName: currentArticle.publicationName,
            sourceURL: currentArticle.url,
            coverImageURL: effectiveCover,
            keyColorHex: currentArticle.keyColorHex,
            secondaryColorHex: currentArticle.secondaryColorHex,
            sourceKind: kind,
            article: currentArticle
        )
        modelContext.insert(quote)
        currentArticle.quotes.append(quote)
        currentArticle.isSaved = true
        if currentArticle.savedAt == nil { currentArticle.savedAt = Date() }

        DiaryManager.recordQuoteSaved(quote, in: modelContext)
        try? modelContext.save()

        selectedWebQuote = ""
        activeQuoteDraft = nil
        showToast("Saved quote to your Reading Diary")
    }

    private func toggleSaved() {
        currentArticle.isSaved.toggle()
        if currentArticle.isSaved {
            currentArticle.savedAt = Date()
            DiaryManager.recordArticleSaved(currentArticle, in: modelContext)
            showToast("Saved to Library & Diary")
        }
        try? modelContext.save()
    }

    private func toggleFinished() {
        currentArticle.isRead.toggle()
        if currentArticle.isRead {
            currentArticle.readProgress = 1.0
            DiaryManager.recordArticleSaved(currentArticle, in: modelContext)
            showToast("Marked as finished")
        } else {
            currentArticle.readProgress = 0
            ReadingPositionStore.shared.clear(for: currentArticle.id)
            showToast("Marked unread")
        }
        try? modelContext.save()
    }

    private func captureFromLiveWebViewOrQueue() {
        if let wv = liveWebView {
            let articleID = currentArticle.id
            Task { @MainActor in
                let capturedAnchor = await AuthenticatedWebView.captureCurrentAnchor(
                    from: wv,
                    requireUserMovement: false
                )
                if let jsonStr = try? await wv.evaluateJavaScript(OfflineDownloader.articleExtractionJS) as? String,
                   let data = jsonStr.data(using: .utf8),
                   let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let plainText = payload["plainText"] as? String,
                   plainText.count >= 180 {
                    guard currentArticle.id == articleID else { return }
                    currentArticle.cachedPlainText = plainText
                    currentArticle.cachedReaderHTML = payload["html"] as? String
                    currentArticle.offlineState = .downloaded
                    currentArticle.downloadedAt = Date()
                    if let img = payload["imageURL"] as? String, !img.isEmpty, currentArticle.coverImageURL == nil {
                        currentArticle.coverImageURL = img
                    }
                    if let auth = payload["author"] as? String, !auth.isEmpty, currentArticle.author.isEmpty {
                        currentArticle.author = auth
                    }
                    currentArticle.estimatedMinutes = max(2, plainText.split(whereSeparator: \.isWhitespace).count / 220)
                    try? modelContext.save()
                    rebuildParsedBlocks(from: plainText)
                    if let capturedAnchor {
                        syncController.currentAnchor = capturedAnchor
                        if !capturedAnchor.atTop {
                            ReadingPositionStore.shared.save(capturedAnchor, for: articleID)
                        }
                    }
                    readerSyncRequest = ReadingSyncRequest(anchor: syncController.currentAnchor)
                    syncController.webEnteredFromReader = false
                    selectedWebQuote = ""
                    useWebView = false
                    userExplicitlyChoseWeb = false
                    showToast("Captured offline reader copy")
                    return
                }
                OfflineDownloader.shared.enqueue(articles: [currentArticle], in: modelContext)
                showToast("Queued for offline download")
            }
        } else {
            OfflineDownloader.shared.enqueue(articles: [currentArticle], in: modelContext)
            showToast("Queued for offline download")
        }
    }

    private func showToast(_ message: String) {
        dismissListToast()
        withAnimation { toastMessage = message }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            await MainActor.run {
                withAnimation { toastMessage = nil }
            }
        }
    }

    private func showListToast(article: Article, outcome: ReadingListManager.QuickToggleOutcome) {
        listToastDismissTask?.cancel()
        toastMessage = nil
        withAnimation(.spring(response: 0.32, dampingFraction: 0.84)) {
            listToast = ListQuickActionToast(article: article, outcome: outcome)
        }
        listToastDismissTask = Task {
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
        listToastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) {
            listToast = nil
        }
    }
}

// MARK: - Reader Scroll Geometry & Non-Observable Sync Controller

private struct ReaderBlockFrame: Equatable {
    let minY: Int
    let maxY: Int
}

private struct VisibleReaderBlocksKey: PreferenceKey {
    static var defaultValue: [Int: ReaderBlockFrame] = [:]

    static func reduce(value: inout [Int: ReaderBlockFrame], nextValue: () -> [Int: ReaderBlockFrame]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// Reference-type holder for high-frequency scroll tracking state so frame updates
/// during 120fps scrolling never invalidate SwiftUI view bodies.
private final class ReaderSyncController {
    var currentAnchor: ReadingAnchor = .top
    var viewportHeight: CGFloat = 780
    var blockWeights: [Double] = []
    var lastMeasuredFrames: [Int: ReaderBlockFrame] = [:]
    var isRestoringReaderScroll: Bool = false
    var lastAppliedReaderSyncID: UUID?
    var lastObservedRatio: Double = 0
    var toolbarDirectionAnchorRatio: Double = 0
    var lastScrollDirection: Int = 0
    var lastPersistedProgress: Double = 0
    var webEnteredFromReader: Bool = false

    private var restoreGeneration: Int = 0

    func resetForNewArticle(initialAnchor: ReadingAnchor, persistedProgress: Double) {
        currentAnchor = initialAnchor
        lastMeasuredFrames = [:]
        isRestoringReaderScroll = false
        restoreGeneration += 1
        lastAppliedReaderSyncID = nil
        lastObservedRatio = initialAnchor.ratio
        toolbarDirectionAnchorRatio = initialAnchor.ratio
        lastScrollDirection = 0
        lastPersistedProgress = persistedProgress
        webEnteredFromReader = false
    }

    func beginReaderRestore() -> Int {
        restoreGeneration += 1
        isRestoringReaderScroll = true
        return restoreGeneration
    }

    func isRestoreCurrent(_ token: Int) -> Bool {
        token == restoreGeneration
    }

    func endReaderRestore(token: Int) {
        if token == restoreGeneration {
            isRestoringReaderScroll = false
        }
    }
}

/// Lightweight imperative handle allowing `ArticleReaderView` to synchronously capture
/// the current visible PDF anchor right before switching back to Clean Reader.
private final class LocalPDFSyncBridge {
    weak var coordinator: LocalMagazinePDFView.Coordinator?

    func captureCurrentAnchor(requireUserMovement: Bool) -> ReadingAnchor? {
        coordinator?.captureCurrentAnchor(requireUserMovement: requireUserMovement)
    }

    func reset() {
        coordinator = nil
    }
}

// MARK: - Native Offline Magazine PDF Reader (Instant Print Pages, Zero Logins)

private struct LocalMagazinePDFView: UIViewRepresentable {
    let pdfURL: URL
    let startPage: Int
    var endPageHint: Int? = nil
    var estimatedMinutes: Int = 8
    var syncRequest: ReadingSyncRequest? = nil
    var bridge: LocalPDFSyncBridge? = nil
    var onSelectionChanged: ((String) -> Void)?
    var onAnchorChanged: ((ReadingAnchor) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        pdfView.pageShadowsEnabled = true
        pdfView.backgroundColor = UIColor.systemBackground

        if let doc = PDFDocument(url: pdfURL) {
            pdfView.document = doc
        }

        context.coordinator.attach(to: pdfView)
        bridge?.coordinator = context.coordinator

        let initialReq = syncRequest ?? ReadingSyncRequest(anchor: .top)
        DispatchQueue.main.async {
            context.coordinator.applySyncRequest(initialReq, on: pdfView)
        }
        return pdfView
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        let coord = context.coordinator
        coord.parent = self
        bridge?.coordinator = coord

        if coord.lastStartPage != startPage {
            coord.lastStartPage = startPage
            coord.appliedSyncRequestID = nil
            let req = syncRequest ?? ReadingSyncRequest(anchor: .top)
            coord.applySyncRequest(req, on: uiView)
            return
        }

        if let req = syncRequest, req.id != coord.appliedSyncRequestID {
            coord.applySyncRequest(req, on: uiView)
        }
    }

    final class Coordinator: NSObject {
        var parent: LocalMagazinePDFView
        var lastStartPage: Int
        var appliedSyncRequestID: UUID?
        private weak var observedView: PDFView?
        private var suppressUntil: Date = .distantPast
        private var userMoved: Bool = false
        private var lastProgrammaticPageIndex: Int?
        private var lastProgrammaticPointY: CGFloat?

        init(parent: LocalMagazinePDFView) {
            self.parent = parent
            self.lastStartPage = parent.startPage
        }

        func attach(to pdfView: PDFView) {
            observedView = pdfView
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleSelectionChanged),
                name: .PDFViewSelectionChanged,
                object: pdfView
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handlePageChanged),
                name: .PDFViewPageChanged,
                object: pdfView
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleVisiblePagesChanged),
                name: .PDFViewVisiblePagesChanged,
                object: pdfView
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        private func pageBoundsIndices(in doc: PDFDocument) -> (startIdx: Int, endIdx: Int) {
            let maxIdx = max(0, doc.pageCount - 1)
            let startIdx = max(0, min(maxIdx, parent.startPage - 1))
            let endIdx: Int
            if let hint = parent.endPageHint {
                endIdx = max(startIdx, min(maxIdx, hint - 1))
            } else {
                let estPages = max(2, parent.estimatedMinutes / 2 + 2)
                endIdx = min(maxIdx, startIdx + estPages)
            }
            return (startIdx, endIdx)
        }

        func applySyncRequest(_ request: ReadingSyncRequest, on pdfView: PDFView) {
            appliedSyncRequestID = request.id
            guard let doc = pdfView.document, doc.pageCount > 0 else { return }

            let (startIdx, endIdx) = pageBoundsIndices(in: doc)
            let searchEndIdx = min(doc.pageCount - 1, max(endIdx, startIdx + 12))
            let anchor = request.anchor

            suppressUntil = Date().addingTimeInterval(0.45)
            userMoved = false

            if anchor.atTop && anchor.ratio <= 0.02 {
                if let page = doc.page(at: startIdx) {
                    pdfView.go(to: page)
                }
                recordProgrammaticDestination(from: pdfView, fallbackPageIndex: startIdx)
                return
            }

            // 1. Primary strategy: match exact/fuzzy text snippet within this article's PDF pages
            if let rawAnchor = anchor.anchorText {
                let normQuery = ReadingAnchorMatcher.normalize(rawAnchor)
                let qWords = ReadingAnchorMatcher.words(from: normQuery)

                // Fast exact phrase lookup via PDFDocument.findString (scrolls to exact line/column!)
                if qWords.count >= 5 {
                    let candidatePhrases: [String] = {
                        var phrases: [String] = []
                        // Skip first 1-2 words to survive magazine drop-caps
                        if qWords.count >= 8 {
                            phrases.append(qWords[2..<min(8, qWords.count)].joined(separator: " "))
                        }
                        let mid = max(0, qWords.count / 2 - 2)
                        phrases.append(qWords[mid..<min(mid + 5, qWords.count)].joined(separator: " "))
                        phrases.append(qWords[0..<min(5, qWords.count)].joined(separator: " "))
                        return phrases
                    }()

                    for phrase in candidatePhrases where phrase.count >= 16 {
                        let matches = doc.findString(phrase, withOptions: [.caseInsensitive])
                        if let inRange = matches.first(where: { sel in
                            guard let p = sel.pages.first else { return false }
                            let idx = doc.index(for: p)
                            return idx >= startIdx && idx <= searchEndIdx
                        }) {
                            pdfView.go(to: inRange)
                            let matchedIdx = inRange.pages.first.map { doc.index(for: $0) } ?? startIdx
                            recordProgrammaticDestination(from: pdfView, fallbackPageIndex: matchedIdx)
                            return
                        }
                    }
                }

                // Fuzzy normalized page-text match (handles hyphenated line breaks & multi-column PDF text)
                if normQuery.count >= 12 {
                    let qBigrams = ReadingAnchorMatcher.bigrams(from: qWords)
                    let dropCapTail = qWords.count >= 6
                        ? qWords.dropFirst(2).prefix(12).joined(separator: " ")
                        : ""
                    let midWindow: String = {
                        guard normQuery.count >= 56 else { return "" }
                        let offset = min(normQuery.count - 36, max(8, normQuery.count / 4))
                        let s = normQuery.index(normQuery.startIndex, offsetBy: offset)
                        let e = normQuery.index(s, offsetBy: min(44, normQuery.count - offset))
                        return String(normQuery[s..<e]).trimmingCharacters(in: .whitespaces)
                    }()

                    var bestPageIdx: Int?
                    var bestScore: Double = 0
                    for idx in startIdx...searchEndIdx {
                        guard let pageText = doc.page(at: idx)?.string, !pageText.isEmpty else { continue }
                        let normPage = ReadingAnchorMatcher.normalize(pageText)
                        let score = ReadingAnchorMatcher.similarityScore(
                            queryNormalized: normQuery,
                            queryWords: qWords,
                            queryBigrams: qBigrams,
                            queryDropCapTail: dropCapTail,
                            queryMiddleWindow: midWindow,
                            candidateNormalized: normPage
                        )
                        if score > bestScore {
                            bestScore = score
                            bestPageIdx = idx
                        }
                    }

                    if let matchedIdx = bestPageIdx, bestScore >= 0.48, let page = doc.page(at: matchedIdx) {
                        pdfView.go(to: page)
                        recordProgrammaticDestination(from: pdfView, fallbackPageIndex: matchedIdx)
                        return
                    }
                }
            }

            // 2. Fallback: article-scoped page interpolation
            let span = max(0, endIdx - startIdx)
            let targetIdx = min(doc.pageCount - 1, startIdx + Int((anchor.ratio * Double(span)).rounded()))
            if let page = doc.page(at: targetIdx) {
                pdfView.go(to: page)
            }
            recordProgrammaticDestination(from: pdfView, fallbackPageIndex: targetIdx)
        }

        private func recordProgrammaticDestination(from pdfView: PDFView, fallbackPageIndex: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak pdfView] in
                guard let self, let pdfView, let doc = pdfView.document else { return }
                if let dest = pdfView.currentDestination, let p = dest.page {
                    self.lastProgrammaticPageIndex = doc.index(for: p)
                    self.lastProgrammaticPointY = dest.point.y
                } else {
                    self.lastProgrammaticPageIndex = fallbackPageIndex
                    self.lastProgrammaticPointY = nil
                }
            }
        }

        func captureCurrentAnchor(requireUserMovement: Bool) -> ReadingAnchor? {
            guard let view = observedView,
                  let doc = view.document,
                  doc.pageCount > 0,
                  let currentPage = view.currentPage else { return nil }

            let pageIdx = doc.index(for: currentPage)
            let currentDestY = view.currentDestination?.point.y

            if requireUserMovement && !userMoved {
                let pageChanged = (lastProgrammaticPageIndex != nil && pageIdx != lastProgrammaticPageIndex)
                let scrolledOnPage: Bool = {
                    guard let prevY = lastProgrammaticPointY, let curY = currentDestY else { return false }
                    return abs(curY - prevY) > 28
                }()
                if !pageChanged && !scrolledOnPage {
                    return nil
                }
            }

            let (startIdx, endIdx) = pageBoundsIndices(in: doc)
            let span = max(1, endIdx - startIdx)
            let ratio = min(1.0, max(0.0, Double(pageIdx - startIdx) / Double(span)))

            // Extract visible text from the upper portion of the current PDF page
            let topBandInView = CGRect(
                x: 0,
                y: min(72, view.bounds.height * 0.10),
                width: view.bounds.width,
                height: max(180, view.bounds.height * 0.55)
            )
            let pageRect = view.convert(topBandInView, to: currentPage)
            let rawText = currentPage.selection(for: pageRect)?.string ?? currentPage.string ?? ""
            let cleanedLines = rawText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { line in
                    if line.count < 4 { return false }
                    if line.allSatisfy({ $0.isNumber || $0.isWhitespace }) { return false }
                    return true
                }
            let joined = cleanedLines.joined(separator: " ")
                .replacingOccurrences(of: "- ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            let primary = joined.count >= 20 ? String(joined.prefix(260)) : nil
            let secondary: String? = {
                guard joined.count >= 300 else { return nil }
                let start = joined.index(joined.startIndex, offsetBy: 220)
                return String(joined[start...].prefix(200))
            }()

            let atTop = (pageIdx <= startIdx) && ratio <= 0.01 && (currentDestY == nil || (currentDestY ?? 0) >= currentPage.bounds(for: .mediaBox).height * 0.88)

            return ReadingAnchor(
                ratio: ratio,
                anchorText: primary,
                secondaryAnchorText: secondary,
                intraBlockFraction: 0,
                readerBlockIndex: nil,
                atTop: atTop
            )
        }

        @objc private func handleSelectionChanged() {
            let text = observedView?.currentSelection?.string?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            DispatchQueue.main.async {
                self.parent.onSelectionChanged?(text)
            }
        }

        @objc private func handlePageChanged() {
            emitAnchorIfUserDriven()
        }

        @objc private func handleVisiblePagesChanged() {
            emitAnchorIfUserDriven()
        }

        private func emitAnchorIfUserDriven() {
            guard Date() >= suppressUntil else { return }
            userMoved = true
            guard let anchor = captureCurrentAnchor(requireUserMovement: false) else { return }
            DispatchQueue.main.async {
                self.parent.onAnchorChanged?(anchor)
            }
        }
    }
}

// MARK: - Per-Article Tinted Quotes View (matching 05_quotes_3up.png middle)

private struct PerArticleQuotesView: View {
    @Environment(\.dismiss) private var dismiss
    let article: Article
    let onAddQuote: () -> Void

    private var sortedQuotes: [Quote] {
        article.quotes.sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.emergenceBackdrop(
                primaryHex: article.keyColorHex,
                secondaryHex: article.secondaryColorHex,
                strong: false
            )
            .ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                if sortedQuotes.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "quote.opening")
                            .font(.system(size: 36))
                            .foregroundStyle(AppTheme.primaryInk.opacity(0.35))
                        Text("No quotes saved from this piece yet")
                            .font(AppTheme.uiTitle(18, weight: .semibold))
                        Text("Select text in Web view or tap any paragraph in Reader mode.")
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.secondaryInk)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 160)
                } else {
                    LazyVStack(spacing: 16) {
                        ForEach(sortedQuotes) { quote in
                            VStack(alignment: .leading, spacing: 12) {
                                Text(quote.text)
                                    .font(AppTheme.serifBody(18))
                                    .lineSpacing(6)
                                    .foregroundStyle(AppTheme.primaryInk)
                                    .textSelection(.enabled)

                                if !quote.note.isEmpty {
                                    Text(quote.note)
                                        .font(.subheadline)
                                        .foregroundStyle(AppTheme.secondaryInk)
                                        .padding(.leading, 10)
                                        .overlay(alignment: .leading) {
                                            Rectangle()
                                                .fill(Color(hex: article.keyColorHex).opacity(0.5))
                                                .frame(width: 2)
                                        }
                                }

                                HStack {
                                    Text("Saved, \(DateFormatters.relativeSavedLabel(for: quote.createdAt))")
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.secondaryInk)
                                    Spacer()
                                    ShareLink(item: quote.shareableText) {
                                        Image(systemName: "square.and.arrow.up")
                                            .font(.caption)
                                            .foregroundStyle(AppTheme.secondaryInk)
                                    }
                                }
                            }
                            .padding(20)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppTheme.cardSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 22))
                            .shadow(color: .black.opacity(0.05), radius: 12, y: 4)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 78)
                    .padding(.bottom, 40)
                }
            }

            // Compact top bar: [<] [Cover  Author / Title] [✎]
            HStack(spacing: 10) {
                GlassCircleButton(systemName: "chevron.left", size: 40, iconSize: 16) {
                    dismiss()
                }

                HStack(spacing: 10) {
                    MontaigneCoverImage(urlString: article.coverImageURL ?? article.issue?.coverImageURL) {
                        Color.luminousWash(hex: article.keyColorHex, intensity: 0.45)
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    VStack(alignment: .leading, spacing: 1) {
                        if !article.author.isEmpty {
                            Text(article.author)
                                .font(.system(size: 12))
                                .foregroundStyle(AppTheme.secondaryInk)
                                .lineLimit(1)
                        }
                        Text(article.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(AppTheme.primaryInk)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                GlassCircleButton(systemName: "pencil", size: 40, iconSize: 15) {
                    onAddQuote()
                }
                .accessibilityLabel("Add Quote")
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
        }
    }
}

// MARK: - Quote Composer Sheet

private struct QuoteComposerSheet: View {
    @Environment(\.dismiss) private var dismiss

    let sourceTitle: String
    let onSave: (String, String) -> Void

    @State private var text: String
    @State private var note: String = ""

    init(initialText: String, sourceTitle: String, onSave: @escaping (String, String) -> Void) {
        self.sourceTitle = sourceTitle
        self.onSave = onSave
        _text = State(initialValue: initialText)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Passage") {
                    TextEditor(text: $text)
                        .font(AppTheme.serifBody(16))
                        .frame(minHeight: 130)
                }

                Section("Marginalia (Optional)") {
                    TextField("Why did this line stay with you?", text: $note, axis: .vertical)
                        .lineLimit(2...5)
                }

                Section {
                    HStack {
                        Text("Source")
                        Spacer()
                        Text(sourceTitle)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .navigationTitle("Save Quote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(text, note)
                        dismiss()
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Smooth Zero-Jump Reader Image Cache & View

/// Memory-cached, background-decoded image loader for inline Reader figures (both Substack CDN
/// URLs and local cropped magazine JPEGs). Pre-computes exact aspect ratios before download/decode
/// so `LazyVStack` reserves stable height and never jumps while scrolling.
final class ReaderImageCache: @unchecked Sendable {
    static let shared = ReaderImageCache()

    private let imageCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 80
        c.totalCostLimit = 90 * 1024 * 1024
        return c
    }()

    private let aspectCache = NSCache<NSString, NSNumber>()

    private static let substackDimensionRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"_(\d{2,5})x(\d{2,5})\.(?:png|jpe?g|webp|gif)(?:\?|$|%)"#,
        options: .caseInsensitive
    )

    func cachedImage(for urlString: String) -> UIImage? {
        imageCache.object(forKey: urlString as NSString)
    }

    /// Returns a fast pre-load aspect ratio (`width / height`) when determinable from Substack CDN
    /// `_WxH` filenames or local JPEG headers (<0.1ms via ImageIO, zero pixel decode).
    func knownAspectRatio(for urlString: String) -> CGFloat? {
        let key = urlString as NSString
        if let cached = aspectCache.object(forKey: key) {
            return CGFloat(cached.doubleValue)
        }
        if let img = imageCache.object(forKey: key), img.size.height > 0 {
            let r = img.size.width / img.size.height
            aspectCache.setObject(NSNumber(value: Double(r)), forKey: key)
            return r
        }
        if urlString.hasPrefix("file://"), let fileURL = URL(string: urlString) {
            if let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
               let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
               w > 0, h > 0 {
                let r = w / h
                aspectCache.setObject(NSNumber(value: Double(r)), forKey: key)
                return r
            }
            return nil
        }
        if let regex = Self.substackDimensionRegex {
            let decoded = urlString.removingPercentEncoding ?? urlString
            let range = NSRange(decoded.startIndex..<decoded.endIndex, in: decoded)
            if let match = regex.firstMatch(in: decoded, range: range),
               match.numberOfRanges >= 3,
               let r1 = Range(match.range(at: 1), in: decoded),
               let r2 = Range(match.range(at: 2), in: decoded),
               let w = Double(decoded[r1]),
               let h = Double(decoded[r2]),
               w > 0, h > 0 {
                let r = CGFloat(w / h)
                aspectCache.setObject(NSNumber(value: Double(r)), forKey: key)
                return r
            }
        }
        return nil
    }

    func loadImage(for urlString: String) async -> UIImage? {
        let key = urlString as NSString
        if let cached = imageCache.object(forKey: key) {
            return cached
        }
        guard let url = URL(string: urlString) else { return nil }

        let loaded: UIImage? = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            let data: Data?
            if url.isFileURL {
                data = try? Data(contentsOf: url)
            } else if url.scheme == "https" || url.scheme == "http" {
                var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
                req.setValue("image/*", forHTTPHeaderField: "Accept")
                data = try? await URLSession.shared.data(for: req).0
            } else {
                data = nil
            }
            guard let data, let raw = UIImage(data: data) else { return nil }
            // Decode pixels off the main thread so CoreAnimation never hitches when entering viewport
            return await raw.byPreparingForDisplay() ?? raw
        }.value

        if let loaded {
            let cost = Int(loaded.size.width * loaded.size.height * loaded.scale * loaded.scale * 4)
            imageCache.setObject(loaded, forKey: key, cost: max(1, cost))
            if loaded.size.height > 0 {
                aspectCache.setObject(NSNumber(value: Double(loaded.size.width / loaded.size.height)), forKey: key)
            }
        }
        return loaded
    }
}

private struct CachedFigureImageView: View {
    let urlString: String

    @State private var image: UIImage?
    @State private var aspectRatio: CGFloat?
    @State private var didFail = false

    init(urlString: String) {
        self.urlString = urlString
        _image = State(initialValue: ReaderImageCache.shared.cachedImage(for: urlString))
        _aspectRatio = State(initialValue: ReaderImageCache.shared.knownAspectRatio(for: urlString))
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .frame(maxHeight: 420)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.black.opacity(0.08), lineWidth: 0.75)
                    )
            } else if !didFail {
                // Reserve exact aspect-ratio height before decode/download completes -> zero scroll jump!
                Group {
                    if let ratio = aspectRatio, ratio > 0.2, ratio < 5.0 {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.045))
                            .aspectRatio(ratio, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .frame(maxHeight: 420)
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.045))
                            .frame(maxWidth: .infinity)
                            .frame(height: 220)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.black.opacity(0.05), lineWidth: 0.75)
                )
            }
        }
        .task(id: urlString) {
            if image == nil {
                if let loaded = await ReaderImageCache.shared.loadImage(for: urlString) {
                    if loaded.size.height > 0 {
                        aspectRatio = loaded.size.width / loaded.size.height
                    }
                    image = loaded
                } else {
                    didFail = true
                }
            }
        }
    }
}
