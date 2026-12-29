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

    @Namespace private var toolbarNS

    @State private var useWebView: Bool = false
    @State private var fontSize: CGFloat = 18
    @State private var selectedWebQuote: String = ""
    @State private var activeQuoteDraft: QuoteDraft?
    @State private var showingArticleQuotes = false
    @State private var liveWebView: WKWebView?
    @State private var toastMessage: String?
    @State private var didRestoreReaderScroll = false
    @State private var toolbarMode: ToolbarMode = .expanded
    @State private var lastScrollRatio: Double = 0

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

    private var displayDomain: String {
        DateFormatters.shortDisplayURL(currentArticle.url)?.host ?? currentArticle.publicationName
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // Subtle k-means color frame behind status bar and sheet edges
            Color.luminousWash(hex: currentArticle.keyColorHex, intensity: 0.24)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.4), value: currentArticle.keyColorHex)

            // Framed crisp white reading sheet
            VStack(spacing: 0) {
                Group {
                    if useWebView || !currentArticle.isAvailableOffline {
                        webReaderBody
                    } else {
                        cleanReaderBody
                    }
                }
            }
            .background(AppTheme.cardSurface)
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 22))
            .shadow(color: .black.opacity(0.06), radius: 12, y: -2)
            .padding(.top, 6)
            .ignoresSafeArea(edges: .bottom)

            // Floating top back pill (hidden while deeply scrolled in compact mode)
            if toolbarMode != .compact {
                VStack {
                    HStack {
                        GlassCircleButton(systemName: "chevron.left", size: 38, iconSize: 15) {
                            dismiss()
                        }
                        Spacer()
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

            // Subtle feedback toast
            if let toastMessage {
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
        .onAppear {
            MontaigneChromeState.shared.isTabBarHidden = true
            prepareCurrentArticle()
        }
        .onDisappear {
            MontaigneChromeState.shared.isTabBarHidden = false
            try? modelContext.save()
        }
        .onChange(of: currentArticle.id) { _, _ in
            didRestoreReaderScroll = false
            selectedWebQuote = ""
            prepareCurrentArticle()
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
        Menu {
            Button {
                toggleSaved()
            } label: {
                Label(
                    currentArticle.isSaved ? "Saved in Library" : "Save to Library & Diary",
                    systemImage: currentArticle.isSaved ? "bookmark.fill" : "bookmark"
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
        let paragraphs = (currentArticle.cachedPlainText ?? "")
            .components(separatedBy: "\n\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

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

                    if let coverURL = currentArticle.coverImageURL, !coverURL.isEmpty {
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
                        ForEach(Array(paragraphs.enumerated()), id: \.offset) { index, paragraph in
                            readerParagraphView(paragraph)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .id(index)
                                .onTapGesture {
                                    activeQuoteDraft = QuoteDraft(text: paragraph)
                                }
                                .onAppear {
                                    guard didRestoreReaderScroll, paragraphs.count > 1 else { return }
                                    let ratio = Double(index + 1) / Double(paragraphs.count)
                                    handleScrollRatioChange(ratio)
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
                            guard didRestoreReaderScroll else { return }
                            if paragraphs.count >= 4 {
                                currentArticle.readProgress = 1.0
                                currentArticle.isRead = true
                            }
                        }
                    }
                }
                .padding(.horizontal, 24)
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
                guard !didRestoreReaderScroll else { return }
                let savedProgress = currentArticle.readProgress
                if !currentArticle.isRead && savedProgress > 0.10 && paragraphs.count > 2 {
                    let targetIndex = min(
                        paragraphs.count - 1,
                        max(0, Int((savedProgress * Double(paragraphs.count)).rounded(.down)) - 1)
                    )
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                        proxy.scrollTo(targetIndex, anchor: .top)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            didRestoreReaderScroll = true
                        }
                    }
                } else {
                    didRestoreReaderScroll = true
                }
            }
        }
    }

    @ViewBuilder
    private func readerParagraphView(_ paragraph: String) -> some View {
        let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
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

    // MARK: - Authenticated Web Reader

    private var webReaderBody: some View {
        Group {
            if let url = URL(string: currentArticle.url) {
                AuthenticatedWebView(
                    url: url,
                    enableSelectionBridge: true,
                    initialScrollProgress: currentArticle.isRead ? 0 : currentArticle.readProgress,
                    onSelectionChanged: { selected in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedWebQuote = selected.count >= 4 ? selected : ""
                        }
                    },
                    onScrollProgressChanged: { ratio in
                        handleScrollRatioChange(ratio)
                    },
                    onWebViewReady: { wv in
                        liveWebView = wv
                    }
                )
            }
        }
    }

    // MARK: - Actions & Scroll Collapsing

    private func prepareCurrentArticle() {
        currentArticle.lastOpenedAt = Date()
        useWebView = !currentArticle.isAvailableOffline
        if currentArticle.readProgress < 0.05 && !currentArticle.isRead {
            currentArticle.readProgress = 0.08
        }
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
        try? modelContext.save()
    }

    private func handleScrollRatioChange(_ ratio: Double) {
        if ratio > currentArticle.readProgress {
            currentArticle.readProgress = min(0.98, ratio)
            if ratio >= 0.96 {
                currentArticle.isRead = true
            }
        }
        let delta = ratio - lastScrollRatio
        if delta > 0.05 && ratio > 0.12 && toolbarMode == .expanded {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
                toolbarMode = .compact
            }
        } else if delta < -0.05 && toolbarMode == .compact {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.84)) {
                toolbarMode = .expanded
            }
        }
        lastScrollRatio = ratio
    }

    private func toggleReaderWebMode() {
        if !currentArticle.isAvailableOffline && useWebView {
            captureFromLiveWebViewOrQueue()
        } else {
            withAnimation(.easeInOut(duration: 0.22)) {
                useWebView.toggle()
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
            currentArticle.readProgress = 0.08
            showToast("Marked unread")
        }
        try? modelContext.save()
    }

    private func captureFromLiveWebViewOrQueue() {
        if let wv = liveWebView {
            Task {
                if let jsonStr = try? await wv.evaluateJavaScript(OfflineDownloader.articleExtractionJS) as? String,
                   let data = jsonStr.data(using: .utf8),
                   let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let plainText = payload["plainText"] as? String,
                   plainText.count >= 180 {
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
                    useWebView = false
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
        withAnimation { toastMessage = message }
        Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            await MainActor.run {
                withAnimation { toastMessage = nil }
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
