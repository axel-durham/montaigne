import SwiftData
import SwiftUI
import WebKit

/// Dual-mode editorial reader:
/// 1. Clean Reader Mode (offline/RSS text in warm New York serif, tap any paragraph to save a quote)
/// 2. Live Web Mode (authenticated WKWebView for Substack, The Atlantic, NYT, etc., with floating
///    "Save Quote" pill when highlighting text and "Save Offline" capture)
struct ArticleReaderView: View {
    @Environment(\.modelContext) private var modelContext
    @Bindable var article: Article

    private struct QuoteDraft: Identifiable {
        let id = UUID()
        let text: String
    }

    @State private var useWebView: Bool = false
    @State private var fontSize: CGFloat = 18
    @State private var selectedWebQuote: String = ""
    @State private var activeQuoteDraft: QuoteDraft?
    @State private var showingSavedQuotesSheet = false
    @State private var liveWebView: WKWebView?
    @State private var toastMessage: String?
    @State private var didRestoreReaderScroll = false

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if useWebView || !article.isAvailableOffline {
                    webReaderBody
                } else {
                    cleanReaderBody
                }
            }

            if !selectedWebQuote.isEmpty && (useWebView || !article.isAvailableOffline) {
                Button {
                    activeQuoteDraft = QuoteDraft(text: selectedWebQuote)
                } label: {
                    Label("Save Quote", systemImage: "quote.opening")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                        .background(Color(hex: article.keyColorHex))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                }
                .padding(.bottom, 22)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let toastMessage {
                Text(toastMessage)
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                    .clipShape(Capsule())
                    .shadow(radius: 6)
                    .padding(.bottom, 24)
                    .transition(.opacity)
            }
        }
        .background(AppTheme.paperBackground)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $useWebView) {
                    Text("Reader").tag(false)
                    Text("Web").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    showingSavedQuotesSheet = true
                } label: {
                    Image(systemName: article.quotes.isEmpty ? "quote.bubble" : "quote.bubble.fill")
                }

                Menu {
                    Button {
                        toggleSaved()
                    } label: {
                        Label(
                            article.isSaved ? "Saved in Library" : "Save to Library & Diary",
                            systemImage: article.isSaved ? "bookmark.fill" : "bookmark"
                        )
                    }

                    Button {
                        toggleFinished()
                    } label: {
                        Label(
                            article.isRead ? "Mark Unread" : "Mark as Finished",
                            systemImage: article.isRead ? "circle" : "checkmark.circle.fill"
                        )
                    }

                    Divider()

                    Button {
                        captureFromLiveWebViewOrQueue()
                    } label: {
                        Label(
                            article.isAvailableOffline ? "Re-capture Offline Copy" : "Save Offline Copy",
                            systemImage: "arrow.down.circle"
                        )
                    }

                    if !useWebView && article.isAvailableOffline {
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

                    if let shareURL = URL(string: article.url) {
                        ShareLink(item: shareURL) {
                            Label("Share Link", systemImage: "square.and.arrow.up")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .onAppear {
            article.lastOpenedAt = Date()
            if !article.isAvailableOffline {
                useWebView = true
            }
            if article.readProgress < 0.05 && !article.isRead {
                article.readProgress = 0.08
            }
            // Upgrade any previously cached RSS text/title/excerpt that still has raw HTML entities
            if let cached = article.cachedPlainText, cached.contains("&") {
                let decoded = FeedService.decodeHTMLEntities(cached)
                if decoded != cached {
                    article.cachedPlainText = decoded
                }
            }
            if article.title.contains("&") {
                article.title = FeedService.decodeHTMLEntities(article.title)
            }
            if article.excerpt.contains("&") {
                article.excerpt = FeedService.decodeHTMLEntities(article.excerpt)
            }
            try? modelContext.save()
        }
        .onDisappear {
            try? modelContext.save()
        }
        .sheet(item: $activeQuoteDraft) { draft in
            QuoteComposerSheet(
                initialText: draft.text,
                sourceTitle: article.title,
                onSave: { text, note in
                    saveQuote(text: text, note: note)
                }
            )
        }
        .sheet(isPresented: $showingSavedQuotesSheet) {
            articleQuotesSheet
        }
    }

    // MARK: - Clean Offline Reader

    private var cleanReaderBody: some View {
        let paragraphs = (article.cachedPlainText ?? "")
            .components(separatedBy: "\n\n")
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(article.publicationName.uppercased())
                            .font(.caption.weight(.semibold))
                            .tracking(1.1)
                            .foregroundStyle(Color(hex: article.keyColorHex))

                        Text(article.title)
                            .font(AppTheme.serifTitle(28, weight: .bold))
                            .foregroundStyle(AppTheme.primaryInk)

                        HStack(spacing: 8) {
                            if !article.author.isEmpty {
                                Text(article.author)
                            }
                            if let date = article.publishedAt {
                                Text("·")
                                Text(DateFormatters.shortDate.string(from: date))
                            }
                            Text("·")
                            Text("\(article.estimatedMinutes) min read")
                        }
                        .font(.subheadline)
                        .foregroundStyle(AppTheme.secondaryInk)
                    }

                    if let coverURL = article.coverImageURL, !coverURL.isEmpty {
                        MontaigneCoverImage(urlString: coverURL) {
                            EmptyView()
                        }
                        .frame(maxHeight: 230)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    Text("Tip: tap any paragraph to save it as a quote in your Reading Diary.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 12)
                        .background(Color(hex: article.keyColorHex).opacity(0.09))
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                    // LazyVStack ensures `.onAppear` only fires as the reader actually scrolls down,
                    // instead of firing on every paragraph immediately on open.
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
                                    if index > 0 && ratio > article.readProgress {
                                        article.readProgress = min(0.95, ratio)
                                    }
                                }
                        }

                        Divider().padding(.vertical, 12)

                        Button {
                            toggleFinished()
                        } label: {
                            HStack {
                                Image(systemName: article.isRead ? "checkmark.circle.fill" : "checkmark.circle")
                                Text(article.isRead ? "Finished Reading" : "Mark Piece as Finished")
                            }
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(article.isRead ? AppTheme.accentSage : Color(hex: article.keyColorHex))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .padding(.bottom, 40)
                        .onAppear {
                            guard didRestoreReaderScroll else { return }
                            if paragraphs.count >= 4 {
                                article.readProgress = 1.0
                                article.isRead = true
                            }
                        }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 18)
            }
            .onAppear {
                guard !didRestoreReaderScroll else { return }
                let savedProgress = article.readProgress
                if !article.isRead && savedProgress > 0.10 && paragraphs.count > 2 {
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
                .foregroundStyle(Color(hex: article.keyColorHex))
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
                    .foregroundStyle(Color(hex: article.keyColorHex))
            }
            .padding(.top, 4)
        } else if let (dept, body) = deptSplit {
            VStack(alignment: .leading, spacing: 8) {
                Divider().padding(.top, 8)
                Text(dept)
                    .font(.caption.weight(.bold))
                    .tracking(1.3)
                    .foregroundStyle(Color(hex: article.keyColorHex))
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
        VStack(spacing: 0) {
            if !article.isAvailableOffline {
                HStack(spacing: 10) {
                    Image(systemName: "lock.open.display")
                        .foregroundStyle(Color(hex: article.keyColorHex))
                    Text("Highlight text to save a quote, or capture this page for offline reading.")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                    Spacer()
                    Button("Save Offline") {
                        captureFromLiveWebViewOrQueue()
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: article.keyColorHex))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(AppTheme.cardSurface)
                Divider()
            }

            if let url = URL(string: article.url) {
                AuthenticatedWebView(
                    url: url,
                    enableSelectionBridge: true,
                    initialScrollProgress: article.isRead ? 0 : article.readProgress,
                    onSelectionChanged: { selected in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedWebQuote = selected.count >= 4 ? selected : ""
                        }
                    },
                    onScrollProgressChanged: { ratio in
                        if ratio > article.readProgress {
                            article.readProgress = ratio
                            if ratio >= 0.96 {
                                article.isRead = true
                            }
                        }
                    },
                    onWebViewReady: { wv in
                        liveWebView = wv
                    }
                )
            }
        }
    }

    // MARK: - Article Quotes Sheet

    private var articleQuotesSheet: some View {
        NavigationStack {
            Group {
                if article.quotes.isEmpty {
                    ContentUnavailableView(
                        "No Saved Quotes Yet",
                        systemImage: "quote.opening",
                        description: Text("Select text in Web view or tap any paragraph in Reader mode to collect passages.")
                    )
                } else {
                    List {
                        ForEach(article.quotes.sorted(by: { $0.createdAt > $1.createdAt })) { quote in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("“\(quote.text)”")
                                    .font(AppTheme.serifBody(16))
                                if !quote.note.isEmpty {
                                    Text(quote.note)
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.secondaryInk)
                                }
                                HStack {
                                    Text(DateFormatters.shortDate.string(from: quote.createdAt))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    ShareLink(item: quote.shareableText) {
                                        Label("Send", systemImage: "paperplane")
                                            .font(.caption)
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("Quotes (\(article.quotes.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingSavedQuotesSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Actions

    private func saveQuote(text: String, note: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let kind: QuoteSourceKind = (article.issue?.publication?.category == .substack) ? .substack : .article
        let effectiveCover = article.coverImageURL ?? article.issue?.coverImageURL
        let quote = Quote(
            text: trimmed,
            note: note,
            sourceTitle: article.title,
            sourceAuthor: article.author,
            publicationName: article.publicationName,
            sourceURL: article.url,
            coverImageURL: effectiveCover,
            keyColorHex: article.keyColorHex,
            secondaryColorHex: article.secondaryColorHex,
            sourceKind: kind,
            article: article
        )
        modelContext.insert(quote)
        article.quotes.append(quote)
        article.isSaved = true
        if article.savedAt == nil { article.savedAt = Date() }

        DiaryManager.recordQuoteSaved(quote, in: modelContext)
        try? modelContext.save()
        NotionSyncService.shared.autoSyncNewQuotesIfEnabled(in: modelContext)

        selectedWebQuote = ""
        activeQuoteDraft = nil
        showToast("Saved quote to your Reading Diary")
    }

    private func toggleSaved() {
        article.isSaved.toggle()
        if article.isSaved {
            article.savedAt = Date()
            DiaryManager.recordArticleSaved(article, in: modelContext)
            showToast("Saved to Library & Diary")
        }
        try? modelContext.save()
    }

    private func toggleFinished() {
        article.isRead.toggle()
        if article.isRead {
            article.readProgress = 1.0
            DiaryManager.recordArticleSaved(article, in: modelContext)
            showToast("Marked as finished")
        } else {
            article.readProgress = 0.08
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
                    article.cachedPlainText = plainText
                    article.cachedReaderHTML = payload["html"] as? String
                    article.offlineState = .downloaded
                    article.downloadedAt = Date()
                    if let img = payload["imageURL"] as? String, !img.isEmpty, article.coverImageURL == nil {
                        article.coverImageURL = img
                    }
                    if let auth = payload["author"] as? String, !auth.isEmpty, article.author.isEmpty {
                        article.author = auth
                    }
                    article.estimatedMinutes = max(2, plainText.split(whereSeparator: \.isWhitespace).count / 220)
                    try? modelContext.save()
                    useWebView = false
                    showToast("Captured offline reader copy")
                    return
                }
                OfflineDownloader.shared.enqueue(articles: [article], in: modelContext)
                showToast("Queued for offline download")
            }
        } else {
            OfflineDownloader.shared.enqueue(articles: [article], in: modelContext)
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
