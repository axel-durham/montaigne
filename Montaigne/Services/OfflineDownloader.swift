import Foundation
import SwiftData
import WebKit

/// Downloads articles for offline reading using a hidden WKWebView attached to WKWebsiteDataStore.default().
/// Because it shares the default cookie store, any publication the user is signed into inside Montaigne
/// (Substack paid newsletters, The Atlantic, The New York Times, The New Yorker, etc.) downloads cleanly
/// with full subscriber content. Supports pause, resume, re-download, and deletion.
@MainActor
final class OfflineDownloader: NSObject, ObservableObject {
    static let shared = OfflineDownloader()

    @Published var isDownloading = false
    @Published var isPaused = false
    @Published var currentArticleTitle: String?
    @Published var queueCount: Int = 0

    private var queue: [Article] = []
    private var activeArticle: Article?
    private var modelContext: ModelContext?
    private var webView: WKWebView?
    private var timeoutTask: Task<Void, Never>?

    override init() {
        super.init()
        setupHiddenWebView()
    }

    private func setupHiddenWebView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        wv.navigationDelegate = self
        wv.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        self.webView = wv
    }

    func enqueue(issue: IssuePlaylist, forceRedownload: Bool = false, in context: ModelContext) {
        self.modelContext = context
        let targets = issue.sortedArticles.filter { article in
            forceRedownload || !article.isAvailableOffline
        }
        enqueue(articles: targets, in: context)
    }

    func enqueue(articles: [Article], in context: ModelContext) {
        self.modelContext = context
        for article in articles {
            if !queue.contains(where: { $0.id == article.id }) && activeArticle?.id != article.id {
                article.offlineState = .queued
                article.downloadErrorMessage = nil
                queue.append(article)
            }
        }
        queueCount = queue.count
        try? context.save()

        if !isPaused {
            processNextIfNeeded()
        }
    }

    func pause() {
        isPaused = true
        timeoutTask?.cancel()
        webView?.stopLoading()
        if let active = activeArticle {
            active.offlineState = .paused
            queue.insert(active, at: 0)
            activeArticle = nil
        }
        for item in queue {
            item.offlineState = .paused
        }
        isDownloading = false
        currentArticleTitle = nil
        queueCount = queue.count
        try? modelContext?.save()
    }

    func resume() {
        isPaused = false
        for item in queue {
            item.offlineState = .queued
        }
        try? modelContext?.save()
        processNextIfNeeded()
    }

    func deleteOfflineCache(for issue: IssuePlaylist, in context: ModelContext) {
        for article in issue.articles {
            deleteOfflineCache(for: article, in: context)
        }
    }

    func deleteOfflineCache(for article: Article, in context: ModelContext) {
        queue.removeAll { $0.id == article.id }
        article.cachedReaderHTML = nil
        article.cachedPlainText = nil
        article.downloadedAt = nil
        article.offlineState = .notDownloaded
        article.downloadErrorMessage = nil
        queueCount = queue.count
        try? context.save()
    }

    private func processNextIfNeeded() {
        guard !isPaused, activeArticle == nil else { return }
        guard !queue.isEmpty else {
            isDownloading = false
            currentArticleTitle = nil
            queueCount = 0
            return
        }

        let next = queue.removeFirst()
        queueCount = queue.count
        activeArticle = next
        isDownloading = true
        currentArticleTitle = next.title
        next.offlineState = .downloading
        try? modelContext?.save()

        guard let url = URL(string: next.url), let webView else {
            finishCurrent(withError: "Invalid article URL")
            return
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        webView.load(request)

        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 22_000_000_000)
            guard !Task.isCancelled else { return }
            await self?.extractCurrentPageAndAdvance(timedOut: true)
        }
    }

    /// JavaScript Readability-style extractor that pulls clean paragraphs, headings, blockquotes,
    /// author, and og:image from the authenticated page inside WKWebView.
    static let articleExtractionJS = """
    (function() {
        function meta(name) {
            const el = document.querySelector(`meta[property="${name}"], meta[name="${name}"]`);
            return el ? (el.getAttribute('content') || '').trim() : '';
        }

        const title = meta('og:title') || (document.querySelector('h1')?.innerText || document.title || '').trim();
        const author = meta('author') || meta('article:author') || (document.querySelector('[rel="author"], .byline, .author-name')?.innerText || '').trim();
        const ogImage = meta('og:image') || meta('twitter:image') || '';

        const candidates = [
            document.querySelector('article'),
            document.querySelector('.body.markup'), // Substack
            document.querySelector('[name="articleBody"]'), // NYT
            document.querySelector('[data-testid="article-body"]'), // The Atlantic / modern sites
            document.querySelector('.article__body'),
            document.querySelector('main')
        ].filter(Boolean);

        const root = candidates.sort((a, b) => (b.innerText || '').length - (a.innerText || '').length)[0] || document.body;

        const blocks = [];
        const nodes = root.querySelectorAll('h1, h2, h3, p, blockquote, li');
        const seen = new Set();
        nodes.forEach(node => {
            if (node.closest('nav, header, footer, aside, .subscription-widget, .paywall, .comments')) return;
            const txt = (node.innerText || '').trim();
            if (txt.length < 25 && node.tagName.toLowerCase() === 'p') return;
            if (!txt || seen.has(txt)) return;
            seen.add(txt);
            const tag = node.tagName.toLowerCase();
            if (tag === 'h1' || tag === 'h2' || tag === 'h3') {
                blocks.push({ tag: 'h2', text: txt });
            } else if (tag === 'blockquote') {
                blocks.push({ tag: 'blockquote', text: txt });
            } else {
                blocks.push({ tag: 'p', text: txt });
            }
        });

        const plainText = blocks.map(b => b.text).join('\\n\\n');
        const html = blocks.map(b => {
            const esc = b.text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
            return `<${b.tag}>${esc}</${b.tag}>`;
        }).join('\\n');

        return JSON.stringify({
            title: title,
            author: author,
            imageURL: ogImage,
            plainText: plainText,
            html: html
        });
    })();
    """

    private func extractCurrentPageAndAdvance(timedOut: Bool = false) async {
        timeoutTask?.cancel()
        guard let article = activeArticle, let webView else {
            processNextIfNeeded()
            return
        }

        // Wait briefly for client-rendered paragraphs (NYT/Atlantic/Substack React hydration)
        if !timedOut {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }

        do {
            let result = try await webView.evaluateJavaScript(Self.articleExtractionJS)
            if let jsonString = result as? String,
               let data = jsonString.data(using: .utf8),
               let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {

                let plainText = (payload["plainText"] as? String) ?? ""
                let html = (payload["html"] as? String) ?? ""
                let author = (payload["author"] as? String) ?? ""
                let imageURL = (payload["imageURL"] as? String) ?? ""

                if plainText.count >= 250 {
                    article.cachedPlainText = plainText
                    article.cachedReaderHTML = html
                    article.downloadedAt = Date()
                    article.offlineState = .downloaded
                    article.downloadErrorMessage = nil

                    if article.author.isEmpty && !author.isEmpty {
                        article.author = author
                    }
                    if article.coverImageURL == nil && !imageURL.isEmpty {
                        article.coverImageURL = imageURL
                    }
                    let words = plainText.split(whereSeparator: \.isWhitespace).count
                    article.estimatedMinutes = max(2, words / 220)

                    if let cover = article.coverImageURL {
                        let palette = await ColorExtractor.shared.palette(
                            forImageURL: cover,
                            fallbackHex: article.keyColorHex
                        )
                        article.keyColorHex = palette.primaryHex
                        article.secondaryColorHex = palette.secondaryHex
                    }
                } else {
                    article.offlineState = .failed
                    article.downloadErrorMessage = "Short capture — sign into \(article.publicationName) in Accounts, then re-download."
                }
            } else {
                article.offlineState = .failed
                article.downloadErrorMessage = "Could not parse page content."
            }
        } catch {
            article.offlineState = .failed
            article.downloadErrorMessage = error.localizedDescription
        }

        try? modelContext?.save()
        activeArticle = nil
        processNextIfNeeded()
    }

    private func finishCurrent(withError message: String) {
        timeoutTask?.cancel()
        if let active = activeArticle {
            active.offlineState = .failed
            active.downloadErrorMessage = message
            try? modelContext?.save()
        }
        activeArticle = nil
        processNextIfNeeded()
    }
}

extension OfflineDownloader: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            await self.extractCurrentPageAndAdvance(timedOut: false)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            if (error as NSError).code == NSURLErrorCancelled { return }
            self.finishCurrent(withError: error.localizedDescription)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in
            if (error as NSError).code == NSURLErrorCancelled { return }
            self.finishCurrent(withError: error.localizedDescription)
        }
    }
}
