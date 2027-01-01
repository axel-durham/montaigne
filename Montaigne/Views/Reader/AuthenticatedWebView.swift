import SwiftUI
import WebKit

// MARK: - Bi-Directional Reading Position Model & Text Anchor Matcher

/// Represents the reader's exact current spot in an article, portable across
/// Clean Reader, Live Web View, and Native Offline Magazine PDF View.
struct ReadingAnchor: Codable, Equatable {
    /// Article-body-scoped progress ratio in `0.0...1.0`.
    var ratio: Double
    /// Clean text snippet from the paragraph/heading currently at the reading line.
    var anchorText: String?
    /// Adjacent paragraph snippet to disambiguate short or repeated lines.
    var secondaryAnchorText: String?
    /// Fractional progress `0.0...1.0` through the anchor paragraph.
    var intraBlockFraction: Double
    /// Direct Clean Reader block index when originating from Reader View.
    var readerBlockIndex: Int?
    /// True when the reader is explicitly at the very top / masthead of the piece.
    var atTop: Bool

    init(
        ratio: Double = 0,
        anchorText: String? = nil,
        secondaryAnchorText: String? = nil,
        intraBlockFraction: Double = 0,
        readerBlockIndex: Int? = nil,
        atTop: Bool = true
    ) {
        self.ratio = min(1, max(0, ratio))
        let trimmedPrimary = anchorText?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.anchorText = (trimmedPrimary?.isEmpty == false) ? trimmedPrimary : nil
        let trimmedSecondary = secondaryAnchorText?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.secondaryAnchorText = (trimmedSecondary?.isEmpty == false) ? trimmedSecondary : nil
        self.intraBlockFraction = min(1, max(0, intraBlockFraction))
        self.readerBlockIndex = readerBlockIndex
        self.atTop = atTop
    }

    static let top = ReadingAnchor(ratio: 0, atTop: true)
}

/// Unique command telling a target reader surface (Reader, WebView, or PDFView)
/// to synchronize to a specific `ReadingAnchor`.
struct ReadingSyncRequest: Equatable {
    let id: UUID
    let anchor: ReadingAnchor

    init(id: UUID = UUID(), anchor: ReadingAnchor) {
        self.id = id
        self.anchor = anchor
    }
}

/// Lightweight persisted store for exact per-article reading anchors so closing
/// and reopening an article resumes on the exact same paragraph without altering
/// the SwiftData schema or triggering `@Model` redraws during scrolling.
final class ReadingPositionStore {
    static let shared = ReadingPositionStore()

    private struct StoredEntry: Codable {
        let anchor: ReadingAnchor
        let updatedAt: TimeInterval
    }

    private let defaultsKey = "montaigne.reading_anchors.v1"
    private let maxEntries = 250
    private var cache: [String: StoredEntry]

    private init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([String: StoredEntry].self, from: data) {
            cache = decoded
        } else {
            cache = [:]
        }
    }

    func load(for articleID: UUID) -> ReadingAnchor? {
        cache[articleID.uuidString]?.anchor
    }

    func save(_ anchor: ReadingAnchor, for articleID: UUID) {
        let key = articleID.uuidString
        cache[key] = StoredEntry(anchor: anchor, updatedAt: Date().timeIntervalSince1970)
        if cache.count > maxEntries {
            let sortedKeys = cache.sorted { $0.value.updatedAt > $1.value.updatedAt }
                .prefix(maxEntries)
                .map(\.key)
            let keep = Set(sortedKeys)
            cache = cache.filter { keep.contains($0.key) }
        }
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    func clear(for articleID: UUID) {
        cache.removeValue(forKey: articleID.uuidString)
        if let data = try? JSONEncoder().encode(cache) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

/// Pure-Swift fuzzy text-anchor and weighted-ratio matcher shared by Clean Reader
/// and Native PDF synchronization.
enum ReadingAnchorMatcher {
    struct BlockCandidate {
        let id: Int
        let rawText: String
        let isFigure: Bool
        let figureCaption: String?
    }

    /// Normalizes prose for cross-view matching: handles smart quotes, ligatures,
    /// hyphenated line wraps, punctuation differences, and inconsistent whitespace.
    static func normalize(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        // Rejoin PDF soft-hyphen line breaks ("inter-\nnational" -> "international")
        let dehyphenated = raw
            .replacingOccurrences(of: "-\n", with: "")
            .replacingOccurrences(of: "-\r\n", with: "")
            .replacingOccurrences(of: "ﬁ", with: "fi")
            .replacingOccurrences(of: "ﬂ", with: "fl")
            .replacingOccurrences(of: "ﬀ", with: "ff")
            .replacingOccurrences(of: "ﬃ", with: "ffi")
            .replacingOccurrences(of: "ﬄ", with: "ffl")
            .lowercased()

        var out = String()
        out.reserveCapacity(dehyphenated.count)
        var lastWasSpace = true
        for scalar in dehyphenated.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        if out.last == " " {
            out.removeLast()
        }
        return out
    }

    static func words(from normalized: String) -> [String] {
        guard !normalized.isEmpty else { return [] }
        return normalized.split(separator: " ").map(String.init)
    }

    static func bigrams(from words: [String]) -> Set<String> {
        guard words.count >= 2 else { return [] }
        var result = Set<String>()
        result.reserveCapacity(words.count - 1)
        for i in 0..<(words.count - 1) {
            result.insert("\(words[i]) \(words[i + 1])")
        }
        return result
    }

    /// Computes visual weight per block so ratio fallback reflects true rendered height
    /// instead of raw paragraph index.
    static func blockWeights(for blocks: [BlockCandidate]) -> [Double] {
        blocks.map { block in
            if block.isFigure {
                return 420.0
            }
            return Double(max(65, block.rawText.count))
        }
    }

    static func cumulativeFractions(from weights: [Double]) -> [Double] {
        let total = max(1.0, weights.reduce(0, +))
        var running = 0.0
        return weights.map { w in
            let start = running / total
            running += w
            return start
        }
    }

    /// Converts `(blockIndex, intraBlockFraction)` into an article-wide weighted ratio `0.0...1.0`.
    static func weightedRatio(
        blockIndex: Int,
        intraBlockFraction: Double,
        weights: [Double]
    ) -> Double {
        guard !weights.isEmpty else { return 0 }
        let clampedIdx = min(weights.count - 1, max(0, blockIndex))
        let total = max(1.0, weights.reduce(0, +))
        let prefixSum = weights.prefix(clampedIdx).reduce(0, +)
        let intra = min(1, max(0, intraBlockFraction)) * weights[clampedIdx]
        return min(1.0, max(0.0, (prefixSum + intra) / total))
    }

    /// Maps a ratio `0.0...1.0` back to the best `(blockIndex, intraBlockFraction)` using visual weights.
    static func blockPosition(
        forRatio ratio: Double,
        weights: [Double]
    ) -> (index: Int, intraFraction: Double)? {
        guard !weights.isEmpty else { return nil }
        let clamped = min(1.0, max(0.0, ratio))
        let total = max(1.0, weights.reduce(0, +))
        let targetWeight = clamped * total
        var running = 0.0
        for (idx, w) in weights.enumerated() {
            if running + w >= targetWeight || idx == weights.count - 1 {
                let intra = w > 0 ? min(1.0, max(0.0, (targetWeight - running) / w)) : 0
                return (idx, intra)
            }
            running += w
        }
        return (weights.count - 1, 0)
    }

    /// Computes normalized prose similarity in `0.0...1.0` between a query anchor snippet
    /// and a candidate block/page string, resilient to drop-caps, split/merged paragraphs,
    /// and minor punctuation or OCR differences.
    static func similarityScore(
        queryNormalized: String,
        queryWords: [String],
        queryBigrams: Set<String>,
        queryDropCapTail: String,
        queryMiddleWindow: String,
        candidateNormalized: String
    ) -> Double {
        guard !queryNormalized.isEmpty, !candidateNormalized.isEmpty else { return 0 }

        if candidateNormalized == queryNormalized {
            return 1.0
        }

        let minLen = min(queryNormalized.count, candidateNormalized.count)
        if minLen >= 22 {
            if candidateNormalized.contains(queryNormalized) || queryNormalized.contains(candidateNormalized) {
                return 0.93
            }
        }

        if queryDropCapTail.count >= 24 && candidateNormalized.contains(queryDropCapTail) {
            return 0.89
        }

        if queryMiddleWindow.count >= 28 && candidateNormalized.contains(queryMiddleWindow) {
            return 0.85
        }

        let candWords = words(from: candidateNormalized)
        let minWords = min(queryWords.count, candWords.count)
        guard minWords >= 3 else {
            if minLen >= 10 && (candidateNormalized.contains(queryNormalized) || queryNormalized.contains(candidateNormalized)) {
                return 0.72
            }
            return 0
        }

        let candWordSet = Set(candWords)
        var wordHits = 0
        for w in Set(queryWords) where candWordSet.contains(w) {
            wordHits += 1
        }
        let denomWords = max(1, min(Set(queryWords).count, candWordSet.count))
        let wordRecall = Double(wordHits) / Double(denomWords)

        var bigramRecall = 0.0
        if !queryBigrams.isEmpty && candWords.count >= 2 {
            let candBigrams = bigrams(from: candWords)
            var biHits = 0
            for bg in queryBigrams where candBigrams.contains(bg) {
                biHits += 1
            }
            let denomBi = max(1, min(queryBigrams.count, candBigrams.count))
            bigramRecall = Double(biHits) / Double(denomBi)
        }

        return 0.42 * wordRecall + 0.58 * bigramRecall
    }

    /// Resolves the best Clean Reader block ID for a given `ReadingAnchor`.
    /// Returns `nil` when the reader should scroll to the very top / masthead.
    static func resolveReaderTarget(
        for anchor: ReadingAnchor,
        blocks: [BlockCandidate],
        weights: [Double]
    ) -> (blockID: Int, intraFraction: Double)? {
        guard !blocks.isEmpty else { return nil }

        if anchor.atTop && anchor.ratio <= 0.02 {
            return nil
        }

        let startFractions = cumulativeFractions(from: weights)

        // 1. Primary strategy: match exact/fuzzy text anchor against Reader blocks
        if let rawAnchor = anchor.anchorText {
            let normQuery = normalize(rawAnchor)
            let normSecondary = anchor.secondaryAnchorText.map(normalize) ?? ""
            if normQuery.count >= 10 || (normQuery.count >= 3 && normSecondary.count >= 12) {
                let qWords = words(from: normQuery)
                let qBigrams = bigrams(from: qWords)
                // Drop first 1-2 words to survive drop-caps ("T he ..." vs "The ...")
                let dropCapTail: String = qWords.count >= 6
                    ? qWords.dropFirst(2).prefix(12).joined(separator: " ")
                    : (qWords.count >= 4 ? qWords.dropFirst(1).joined(separator: " ") : "")
                let midWindow: String = {
                    guard normQuery.count >= 56 else { return "" }
                    let startOffset = min(normQuery.count - 36, max(8, normQuery.count / 4))
                    let startIdx = normQuery.index(normQuery.startIndex, offsetBy: startOffset)
                    let endIdx = normQuery.index(startIdx, offsetBy: min(44, normQuery.count - startOffset))
                    return String(normQuery[startIdx..<endIdx]).trimmingCharacters(in: .whitespaces)
                }()

                let secWords = words(from: normSecondary)
                let secBigrams = bigrams(from: secWords)

                let normalizedBlocks: [String] = blocks.map { block in
                    if block.isFigure {
                        return normalize(block.figureCaption ?? "")
                    }
                    return normalize(block.rawText)
                }

                var bestIdx: Int?
                var bestScore: Double = 0

                for idx in blocks.indices {
                    let cand = normalizedBlocks[idx]
                    guard !cand.isEmpty else { continue }
                    let baseScore = similarityScore(
                        queryNormalized: normQuery,
                        queryWords: qWords,
                        queryBigrams: qBigrams,
                        queryDropCapTail: dropCapTail,
                        queryMiddleWindow: midWindow,
                        candidateNormalized: cand
                    )
                    guard baseScore >= 0.42 else { continue }

                    var totalScore = baseScore

                    // Bonus if an adjacent Reader block also matches the secondary neighbor snippet
                    if normSecondary.count >= 12 {
                        var neighborBest = 0.0
                        for offset in [-1, 1] {
                            let nIdx = idx + offset
                            guard normalizedBlocks.indices.contains(nIdx), !normalizedBlocks[nIdx].isEmpty else { continue }
                            let nScore = similarityScore(
                                queryNormalized: normSecondary,
                                queryWords: secWords,
                                queryBigrams: secBigrams,
                                queryDropCapTail: "",
                                queryMiddleWindow: "",
                                candidateNormalized: normalizedBlocks[nIdx]
                            )
                            neighborBest = max(neighborBest, nScore)
                        }
                        if neighborBest >= 0.45 {
                            totalScore += 0.12 * neighborBest
                        }
                    }

                    // Small proximity tie-breaker using article ratio for repeated short lines/headings
                    let blockRatio = idx < startFractions.count ? startFractions[idx] : 0
                    let proximity = max(0, 1.0 - abs(blockRatio - anchor.ratio))
                    totalScore += 0.06 * proximity

                    if totalScore > bestScore {
                        bestScore = totalScore
                        bestIdx = idx
                    }
                }

                if let matched = bestIdx, bestScore >= 0.56 {
                    return (blocks[matched].id, anchor.intraBlockFraction)
                }
            }
        }

        // 2. Direct Reader block index (exact zero-drift round-trip when Web/PDF didn't move)
        if let directIdx = anchor.readerBlockIndex,
           blocks.indices.contains(directIdx) {
            return (blocks[directIdx].id, anchor.intraBlockFraction)
        }

        // 3. Fallback: weighted ratio mapping
        if anchor.ratio <= 0.015 {
            return nil
        }
        if let pos = blockPosition(forRatio: anchor.ratio, weights: weights),
           blocks.indices.contains(pos.index) {
            return (blocks[pos.index].id, pos.intraFraction)
        }

        return nil
    }
}

// MARK: - Authenticated WKWebView with Live Reading Anchor Bridge

/// Shared-session WKWebView wrapper (using WKWebsiteDataStore.default()) so signing into Substack,
/// The Atlantic, The New York Times, or literary magazines works once across reading and offline
/// downloads. Injects a lightweight selection observer and article-scoped reading-position bridge.
struct AuthenticatedWebView: UIViewRepresentable {
    let url: URL
    var enableSelectionBridge: Bool = true
    var allowsBackForwardGestures: Bool = true
    var initialScrollProgress: Double = 0
    var syncRequest: ReadingSyncRequest? = nil
    var extraStartScripts: [String] = []
    var onSelectionChanged: ((String) -> Void)?
    var onScrollProgressChanged: ((Double) -> Void)?
    var onAnchorChanged: ((ReadingAnchor) -> Void)?
    var onPageLoaded: ((WKWebView, URL?) -> Void)?
    var onWebViewReady: ((WKWebView) -> Void)?
    var onPDFCaptured: ((Data, String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let userContent = WKUserContentController()
        for scriptSource in extraStartScripts {
            userContent.addUserScript(
                WKUserScript(
                    source: scriptSource,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: false
                )
            )
        }

        if onPDFCaptured != nil {
            userContent.add(context.coordinator, name: "flipsterPDF")
        }

        if enableSelectionBridge {
            userContent.add(context.coordinator, name: "quoteSelection")
            userContent.add(context.coordinator, name: "scrollProgress")
            userContent.add(context.coordinator, name: "scrollAnchor")

            let bridgeScript = WKUserScript(
                source: Self.selectionAndScrollJS,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
            userContent.addUserScript(bridgeScript)
        }
        config.userContentController = userContent

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = allowsBackForwardGestures
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        webView.load(URLRequest(url: url))
        context.coordinator.lastWebView = webView
        context.coordinator.pendingSyncRequest = syncRequest

        DispatchQueue.main.async {
            onWebViewReady?(webView)
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        let coord = context.coordinator
        coord.parent = self

        if coord.lastRequestedURL != url {
            coord.lastRequestedURL = url
            coord.didFinishInitialLoad = false
            coord.didRestoreInitialScroll = false
            coord.appliedSyncRequestID = nil
            coord.pendingSyncRequest = syncRequest
            coord.syncGeneration += 1
            uiView.load(URLRequest(url: url))
            return
        }

        // If a new ReadingSyncRequest arrived (e.g. user toggled back to an already-loaded WebView),
        // apply it immediately if the page is loaded, or queue it for didFinish.
        if let req = syncRequest, req.id != coord.appliedSyncRequestID {
            coord.pendingSyncRequest = req
            if coord.didFinishInitialLoad && !uiView.isLoading {
                coord.applySyncRequest(req, on: uiView, allowRetries: false)
            }
        }
    }

    /// Queries the live DOM for the exact current reading anchor right before switching
    /// from Web View back to Clean Reader. Returns `nil` if the page has not finished loading
    /// or the user has not interacted/scrolled yet while waiting for an initial restore.
    @MainActor
    static func captureCurrentAnchor(from webView: WKWebView, requireUserMovement: Bool) async -> ReadingAnchor? {
        let js = """
        (function() {
            if (typeof window.__montaigneCaptureAnchor !== 'function') return null;
            return window.__montaigneCaptureAnchor();
        })();
        """
        guard let dict = try? await webView.evaluateJavaScript(js) as? [String: Any] else {
            return nil
        }

        let userScrolled = (dict["userScrolled"] as? Bool) ?? false
        let scrollY = (dict["scrollY"] as? Double) ?? 0
        let readyState = (dict["readyState"] as? String) ?? ""

        // If the user switched to Web View and immediately switched back without scrolling,
        // avoid clobbering the exact Reader block anchor with a half-loaded or rounded web position.
        if requireUserMovement && !userScrolled {
            return nil
        }
        if webView.isLoading && !userScrolled && scrollY < 25 && readyState != "complete" {
            return nil
        }

        let ratio = (dict["ratio"] as? Double) ?? (dict["pageRatio"] as? Double) ?? 0
        let anchorText = dict["anchorText"] as? String
        let secondaryAnchorText = dict["secondaryAnchorText"] as? String
        let intra = (dict["intraBlockFraction"] as? Double) ?? 0
        let atTop = (dict["atTop"] as? Bool) ?? (ratio <= 0.01 && scrollY < 30)

        return ReadingAnchor(
            ratio: ratio,
            anchorText: anchorText,
            secondaryAnchorText: secondaryAnchorText,
            intraBlockFraction: intra,
            readerBlockIndex: nil,
            atTop: atTop
        )
    }

    private static let selectionAndScrollJS = """
    (function() {
        if (window.__montaigneBridgeInstalled) return;
        window.__montaigneBridgeInstalled = true;

        window.__montaigneSuppressScrollUntil = 0;
        window.__montaigneUserScrolled = false;
        window.__montaigneLastProgrammaticY = -1;

        const EXCLUDE_SELECTOR = 'nav, header, footer, aside, script, style, noscript, .subscription-widget, .paywall, .comments, .comment-list, .comments-section, .prev_next, .seealso, .notes-container, .footnotes-container, .further-reading-wrap, .author-block, [class*="newsletter"], [class*="promo"], [class*="sidebar"], [class*="recommend"], [class*="related"]';

        function normalizeText(str) {
            if (!str) return '';
            return str
                .replace(/[ﬁ]/g, 'fi')
                .replace(/[ﬂ]/g, 'fl')
                .replace(/[ﬀ]/g, 'ff')
                .replace(/[ﬃ]/g, 'ffi')
                .replace(/[ﬄ]/g, 'ffl')
                .toLowerCase()
                .replace(/[^\\p{L}\\p{N}]+/gu, ' ')
                .trim();
        }

        function findArticleRoot() {
            const selectors = [
                '.body.markup',
                '.available-content',
                '.content-blocks',
                '.article-text',
                'section[name="articleBody"]',
                '[name="articleBody"]',
                '[data-testid="article-body"]',
                '[data-journey-hook="client-content"]',
                '.article__body',
                '.article-body',
                '.entry-content',
                '.post-content',
                'article',
                'main'
            ];
            let best = null;
            let bestScore = 0;
            for (const sel of selectors) {
                let els;
                try { els = document.querySelectorAll(sel); } catch (_) { continue; }
                for (const el of els) {
                    const len = (el.innerText || '').trim().length;
                    if (len < 180) continue;
                    const specificity = (sel === 'article' || sel === 'main') ? 0.85 : 1.0;
                    const score = len * specificity;
                    if (score > bestScore) {
                        bestScore = score;
                        best = el;
                    }
                }
            }
            return best || document.body;
        }

        function getReadableElements(root) {
            if (!root) return [];
            const nodes = root.querySelectorAll('p, h1, h2, h3, h4, blockquote, li, figcaption');
            const items = [];
            for (const node of nodes) {
                if (node.closest(EXCLUDE_SELECTOR)) continue;
                const tag = node.tagName.toLowerCase();
                if (tag === 'p' && node.closest('blockquote')) continue;
                const rect = node.getBoundingClientRect();
                if (rect.height < 4 || rect.width < 20) continue;
                const text = (node.innerText || '').replace(/\\s+/g, ' ').trim();
                const isHeading = tag === 'h1' || tag === 'h2' || tag === 'h3' || tag === 'h4';
                if (text.length < (isHeading ? 3 : 10)) continue;
                items.push({ el: node, rect: rect, text: text });
            }
            return items;
        }

        function computeArticleBounds(root, items, readingLine) {
            const docHeight = Math.max(1, document.documentElement.scrollHeight);
            let articleTop = 0;
            let articleBottom = docHeight;
            if (items.length >= 2) {
                articleTop = Math.max(0, window.scrollY + items[0].rect.top - readingLine);
                const last = items[items.length - 1];
                articleBottom = window.scrollY + last.rect.bottom;
            } else if (root && root !== document.body) {
                const r = root.getBoundingClientRect();
                articleTop = Math.max(0, window.scrollY + r.top - readingLine);
                articleBottom = window.scrollY + r.bottom;
            }
            return { articleTop: articleTop, articleBottom: articleBottom };
        }

        window.__montaigneCaptureAnchor = function() {
            const root = findArticleRoot();
            const items = getReadableElements(root);
            const viewportH = Math.max(1, window.innerHeight);
            const readingLine = Math.min(115, Math.max(68, Math.round(viewportH * 0.14)));
            const bounds = computeArticleBounds(root, items, readingLine);

            const articleSpan = Math.max(1, bounds.articleBottom - bounds.articleTop - viewportH * 0.60);
            const articleRatio = Math.min(1, Math.max(0, (window.scrollY - bounds.articleTop) / articleSpan));
            const docSpan = Math.max(1, document.documentElement.scrollHeight - viewportH);
            const pageRatio = Math.min(1, Math.max(0, window.scrollY / docSpan));

            const atTop = window.scrollY <= 12 || (window.scrollY < 32 && (items.length === 0 || items[0].rect.top > readingLine + 40));
            if (atTop) {
                return {
                    ratio: 0,
                    pageRatio: pageRatio,
                    anchorText: '',
                    secondaryAnchorText: '',
                    intraBlockFraction: 0,
                    atTop: true,
                    userScrolled: !!window.__montaigneUserScrolled,
                    scrollY: window.scrollY,
                    readyState: document.readyState
                };
            }

            let chosenIdx = -1;
            for (let i = 0; i < items.length; i++) {
                const r = items[i].rect;
                if (r.top <= readingLine && r.bottom >= readingLine) {
                    chosenIdx = i;
                    break;
                }
                if (r.top > readingLine) {
                    chosenIdx = i;
                    break;
                }
            }
            if (chosenIdx < 0 && items.length > 0) {
                chosenIdx = items.length - 1;
            }

            let anchorText = '';
            let secondaryAnchorText = '';
            let intraBlockFraction = 0;

            if (chosenIdx >= 0) {
                const chosen = items[chosenIdx];
                anchorText = chosen.text.slice(0, 280);
                if (chosen.rect.height > 1) {
                    intraBlockFraction = Math.min(1, Math.max(0, (readingLine - chosen.rect.top) / chosen.rect.height));
                }
                if (chosenIdx + 1 < items.length) {
                    secondaryAnchorText = items[chosenIdx + 1].text.slice(0, 200);
                } else if (chosenIdx - 1 >= 0) {
                    secondaryAnchorText = items[chosenIdx - 1].text.slice(0, 200);
                }
            }

            return {
                ratio: articleRatio,
                pageRatio: pageRatio,
                anchorText: anchorText,
                secondaryAnchorText: secondaryAnchorText,
                intraBlockFraction: intraBlockFraction,
                atTop: false,
                userScrolled: !!window.__montaigneUserScrolled,
                scrollY: window.scrollY,
                readyState: document.readyState
            };
        };

        function scoreTextMatch(normQuery, qWords, qBigrams, dropCapTail, midWindow, normCand) {
            if (!normQuery || !normCand) return 0;
            if (normCand === normQuery) return 1.0;
            const minLen = Math.min(normQuery.length, normCand.length);
            if (minLen >= 22 && (normCand.includes(normQuery) || normQuery.includes(normCand))) {
                return 0.93;
            }
            if (dropCapTail.length >= 24 && normCand.includes(dropCapTail)) {
                return 0.89;
            }
            if (midWindow.length >= 28 && normCand.includes(midWindow)) {
                return 0.85;
            }
            const cWords = normCand.split(' ').filter(Boolean);
            const minW = Math.min(qWords.length, cWords.length);
            if (minW < 3) {
                if (minLen >= 10 && (normCand.includes(normQuery) || normQuery.includes(normCand))) {
                    return 0.72;
                }
                return 0;
            }
            const cWordSet = new Set(cWords);
            const qWordSet = new Set(qWords);
            let wHits = 0;
            for (const w of qWordSet) {
                if (cWordSet.has(w)) wHits++;
            }
            const wRecall = wHits / Math.max(1, Math.min(qWordSet.size, cWordSet.size));

            let bRecall = 0;
            if (qBigrams.size > 0 && cWords.length >= 2) {
                const cBigrams = new Set();
                for (let i = 0; i < cWords.length - 1; i++) {
                    cBigrams.add(cWords[i] + ' ' + cWords[i + 1]);
                }
                let bHits = 0;
                for (const bg of qBigrams) {
                    if (cBigrams.has(bg)) bHits++;
                }
                bRecall = bHits / Math.max(1, Math.min(qBigrams.size, cBigrams.size));
            }
            return 0.42 * wRecall + 0.58 * bRecall;
        }

        window.__montaigneScrollToAnchor = function(payload) {
            const p = payload || {};
            const viewportH = Math.max(1, window.innerHeight);
            const readingLine = Math.min(115, Math.max(68, Math.round(viewportH * 0.14)));
            const ratio = Math.min(1, Math.max(0, Number(p.ratio || 0)));
            const atTop = !!p.atTop;

            window.__montaigneSuppressScrollUntil = Date.now() + 450;

            if (atTop && ratio <= 0.02) {
                window.__montaigneLastProgrammaticY = 0;
                window.scrollTo({ top: 0, behavior: 'auto' });
                return {
                    matched: true,
                    method: 'top',
                    docHeight: document.documentElement.scrollHeight,
                    scrollY: 0,
                    userScrolled: !!window.__montaigneUserScrolled
                };
            }

            const root = findArticleRoot();
            const items = getReadableElements(root);
            const bounds = computeArticleBounds(root, items, readingLine);
            const articleSpan = Math.max(1, bounds.articleBottom - bounds.articleTop - viewportH * 0.60);

            const normQuery = normalizeText(p.anchorText || '');
            const normSecondary = normalizeText(p.secondaryAnchorText || '');

            if ((normQuery.length >= 10 || (normQuery.length >= 3 && normSecondary.length >= 12)) && items.length > 0) {
                const qWords = normQuery.split(' ').filter(Boolean);
                const qBigrams = new Set();
                for (let i = 0; i < qWords.length - 1; i++) {
                    qBigrams.add(qWords[i] + ' ' + qWords[i + 1]);
                }
                const dropCapTail = qWords.length >= 6
                    ? qWords.slice(2, 14).join(' ')
                    : (qWords.length >= 4 ? qWords.slice(1).join(' ') : '');
                let midWindow = '';
                if (normQuery.length >= 56) {
                    const start = Math.min(normQuery.length - 36, Math.max(8, Math.floor(normQuery.length / 4)));
                    midWindow = normQuery.slice(start, start + 44).trim();
                }

                const secWords = normSecondary ? normSecondary.split(' ').filter(Boolean) : [];
                const secBigrams = new Set();
                for (let i = 0; i < secWords.length - 1; i++) {
                    secBigrams.add(secWords[i] + ' ' + secWords[i + 1]);
                }

                const normItems = items.map(it => normalizeText(it.text));
                let bestIdx = -1;
                let bestScore = 0;

                for (let i = 0; i < items.length; i++) {
                    const base = scoreTextMatch(normQuery, qWords, qBigrams, dropCapTail, midWindow, normItems[i]);
                    if (base < 0.42) continue;

                    let score = base;
                    if (normSecondary.length >= 12) {
                        let neighborBest = 0;
                        for (const off of [-1, 1]) {
                            const nIdx = i + off;
                            if (nIdx >= 0 && nIdx < normItems.length) {
                                const ns = scoreTextMatch(normSecondary, secWords, secBigrams, '', '', normItems[nIdx]);
                                if (ns > neighborBest) neighborBest = ns;
                            }
                        }
                        if (neighborBest >= 0.45) score += 0.12 * neighborBest;
                    }

                    const itemY = window.scrollY + items[i].rect.top - readingLine;
                    const itemRatio = Math.min(1, Math.max(0, (itemY - bounds.articleTop) / articleSpan));
                    score += 0.06 * Math.max(0, 1 - Math.abs(itemRatio - ratio));

                    if (score > bestScore) {
                        bestScore = score;
                        bestIdx = i;
                    }
                }

                if (bestIdx >= 0 && bestScore >= 0.56) {
                    const target = items[bestIdx];
                    const intra = Math.min(0.85, Math.max(0, Number(p.intraBlockFraction || 0)));
                    const targetY = Math.max(
                        0,
                        Math.round(window.scrollY + target.rect.top + target.rect.height * intra - readingLine)
                    );
                    window.__montaigneLastProgrammaticY = targetY;
                    window.scrollTo({ top: targetY, behavior: 'auto' });
                    return {
                        matched: true,
                        method: 'text',
                        docHeight: document.documentElement.scrollHeight,
                        scrollY: targetY,
                        userScrolled: !!window.__montaigneUserScrolled
                    };
                }
            }

            // Fallback: article-body-scoped scroll ratio
            const fallbackY = Math.max(0, Math.round(bounds.articleTop + articleSpan * ratio));
            if (document.documentElement.scrollHeight > viewportH + 80) {
                window.__montaigneLastProgrammaticY = fallbackY;
                window.scrollTo({ top: fallbackY, behavior: 'auto' });
            }
            return {
                matched: false,
                method: 'ratio',
                docHeight: document.documentElement.scrollHeight,
                scrollY: fallbackY,
                userScrolled: !!window.__montaigneUserScrolled
            };
        };

        // Mark explicit user interaction so delayed hydration syncs never fight the reader
        const markUserInteraction = function() {
            window.__montaigneUserScrolled = true;
            window.__montaigneSuppressScrollUntil = 0;
        };
        window.addEventListener('touchstart', markUserInteraction, { passive: true });
        window.addEventListener('wheel', markUserInteraction, { passive: true });

        // Text selection bridge for one-tap quote saving
        let selTimer = null;
        document.addEventListener('selectionchange', function() {
            clearTimeout(selTimer);
            selTimer = setTimeout(function() {
                const text = (window.getSelection ? window.getSelection().toString() : '').trim();
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.quoteSelection) {
                    window.webkit.messageHandlers.quoteSelection.postMessage(text);
                }
            }, 150);
        });

        // Throttled + trailing-debounced anchor & progress reporting
        let lastPostTime = 0;
        let settleTimer = null;

        function postCurrentAnchor() {
            const payload = window.__montaigneCaptureAnchor();
            if (window.webkit && window.webkit.messageHandlers) {
                if (window.webkit.messageHandlers.scrollAnchor) {
                    window.webkit.messageHandlers.scrollAnchor.postMessage(payload);
                }
                if (window.webkit.messageHandlers.scrollProgress) {
                    window.webkit.messageHandlers.scrollProgress.postMessage(payload.ratio);
                }
            }
        }

        window.addEventListener('scroll', function() {
            const now = Date.now();
            if (now < window.__montaigneSuppressScrollUntil) {
                return;
            }
            if (window.__montaigneLastProgrammaticY < 0 || Math.abs(window.scrollY - window.__montaigneLastProgrammaticY) > 16) {
                window.__montaigneUserScrolled = true;
            }
            if (now - lastPostTime >= 160) {
                lastPostTime = now;
                postCurrentAnchor();
            }
            clearTimeout(settleTimer);
            settleTimer = setTimeout(function() {
                if (Date.now() < window.__montaigneSuppressScrollUntil) return;
                lastPostTime = Date.now();
                postCurrentAnchor();
            }, 180);
        }, { passive: true });
    })();
    """

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKDownloadDelegate {
        var parent: AuthenticatedWebView
        var lastRequestedURL: URL
        var didFinishInitialLoad = false
        var didRestoreInitialScroll = false
        var appliedSyncRequestID: UUID?
        var pendingSyncRequest: ReadingSyncRequest?
        var syncGeneration: Int = 0
        private var lastSFPLAutoLoginAt: Date?
        private var downloadTempURL: URL?
        weak var lastWebView: WKWebView?

        init(parent: AuthenticatedWebView) {
            self.parent = parent
            self.lastRequestedURL = parent.url
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            self.lastWebView = webView
            if parent.onPDFCaptured != nil {
                let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
                if mime.contains("pdf") || !navigationResponse.canShowMIMEType {
                    decisionHandler(.download)
                    return
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            self.lastWebView = webView
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            self.lastWebView = webView
            download.delegate = self
        }

        func download(
            _ download: WKDownload,
            decideDestinationUsing response: URLResponse,
            suggestedFilename: String,
            completionHandler: @escaping (URL?) -> Void
        ) {
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("webview-\(UUID().uuidString).pdf")
            downloadTempURL = dest
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let dest = downloadTempURL,
                  let data = try? Data(contentsOf: dest) else { return }
            try? FileManager.default.removeItem(at: dest)
            downloadTempURL = nil
            let rawTitle = lastWebView?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? "Flipster Magazine" : rawTitle
            DispatchQueue.main.async {
                self.parent.onPDFCaptured?(data, title)
            }
        }

        /// Handles `target="_blank"` and `window.open(...)` links (used heavily by SFPL and Flipster
        /// when opening a magazine issue) by loading them in the current WebView.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == false {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            self.lastWebView = webView
            self.didFinishInitialLoad = true

            // Automatically submit stored SFPL barcode & PIN whenever a web view lands on EZproxy login
            if let host = webView.url?.host?.lowercased(),
               host.contains("ezproxy.sfpl.org"),
               let barcode = SFPLKeychainStore.barcode,
               let pin = SFPLKeychainStore.pin,
               !barcode.isEmpty, !pin.isEmpty {
                let recentlyTried = lastSFPLAutoLoginAt.map { Date().timeIntervalSince($0) < 10 } ?? false
                if !recentlyTried {
                    lastSFPLAutoLoginAt = Date()
                    Task { @MainActor in
                        _ = try? await webView.callAsyncJavaScript(
                            FlipsterImportService.autoLoginSFPLBodyJS,
                            arguments: ["barcode": barcode, "pin": pin],
                            in: nil,
                            contentWorld: .page
                        )
                    }
                }
            }

            if let pending = pendingSyncRequest, pending.id != appliedSyncRequestID {
                applySyncRequest(pending, on: webView, allowRetries: true)
            } else if !didRestoreInitialScroll,
                      parent.initialScrollProgress > 0.08,
                      parent.initialScrollProgress < 0.96 {
                didRestoreInitialScroll = true
                let fallbackReq = ReadingSyncRequest(
                    anchor: ReadingAnchor(ratio: parent.initialScrollProgress, atTop: false)
                )
                applySyncRequest(fallbackReq, on: webView, allowRetries: true)
            }

            parent.onPageLoaded?(webView, webView.url)
        }

        /// Executes text-anchor (with article-body-ratio fallback) scroll sync on `webView`.
        /// When `allowRetries` is true (initial page load), performs lightweight hydration/layout-shift
        /// follow-up checks that immediately cancel if the user starts scrolling.
        func applySyncRequest(_ request: ReadingSyncRequest, on webView: WKWebView, allowRetries: Bool) {
            appliedSyncRequestID = request.id
            didRestoreInitialScroll = true
            syncGeneration += 1
            let generation = syncGeneration
            let anchor = request.anchor

            // Reset userScrolled flag for this fresh programmatic jump
            webView.evaluateJavaScript("window.__montaigneUserScrolled = false;", completionHandler: nil)

            let body = """
            if (typeof window.__montaigneScrollToAnchor !== 'function') { return null; }
            return window.__montaigneScrollToAnchor({
                ratio: ratio,
                anchorText: anchorText,
                secondaryAnchorText: secondaryAnchorText,
                intraBlockFraction: intraBlockFraction,
                atTop: atTop
            });
            """
            let args: [String: Any] = [
                "ratio": anchor.ratio,
                "anchorText": anchor.anchorText ?? "",
                "secondaryAnchorText": anchor.secondaryAnchorText ?? "",
                "intraBlockFraction": anchor.intraBlockFraction,
                "atTop": anchor.atTop
            ]

            Task { @MainActor [weak self, weak webView] in
                if allowRetries {
                    try? await Task.sleep(nanoseconds: 140_000_000)
                }
                guard let self, let webView, self.syncGeneration == generation else { return }

                let runOnce: () async -> (matched: Bool, docHeight: Double, userScrolled: Bool) = {
                    let result = try? await webView.callAsyncJavaScript(
                        body,
                        arguments: args,
                        in: nil,
                        contentWorld: .page
                    ) as? [String: Any]
                    let matched = (result?["matched"] as? Bool) ?? false
                    let docHeight = (result?["docHeight"] as? Double) ?? 0
                    let userScrolled = (result?["userScrolled"] as? Bool) ?? false
                    return (matched, docHeight, userScrolled)
                }

                let first = await runOnce()
                guard allowRetries, !first.userScrolled, self.syncGeneration == generation else { return }

                // Re-check once after images/React hydration settle (0.72s) if text wasn't found yet
                // or if late-loading hero images shifted the page height above the reading line.
                try? await Task.sleep(nanoseconds: 720_000_000)
                guard self.syncGeneration == generation else { return }
                let stateRes = try? await webView.evaluateJavaScript(
                    "({ userScrolled: !!window.__montaigneUserScrolled, docHeight: document.documentElement.scrollHeight })"
                ) as? [String: Any]
                if (stateRes?["userScrolled"] as? Bool) == true { return }
                let currentDocHeight = (stateRes?["docHeight"] as? Double) ?? first.docHeight
                let heightShifted = abs(currentDocHeight - first.docHeight) > 120
                guard !first.matched || heightShifted else { return }

                let second = await runOnce()
                guard !second.matched, !second.userScrolled, self.syncGeneration == generation else { return }

                // Final hydration check for slow SPAs
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard self.syncGeneration == generation else { return }
                let scrolledRes = try? await webView.evaluateJavaScript("!!window.__montaigneUserScrolled") as? Bool
                if scrolledRes == true { return }
                _ = await runOnce()
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "quoteSelection", let selected = message.body as? String {
                DispatchQueue.main.async {
                    self.parent.onSelectionChanged?(selected)
                }
            } else if message.name == "scrollAnchor", let dict = message.body as? [String: Any] {
                let ratio = (dict["ratio"] as? Double) ?? (dict["pageRatio"] as? Double) ?? 0
                let anchor = ReadingAnchor(
                    ratio: ratio,
                    anchorText: dict["anchorText"] as? String,
                    secondaryAnchorText: dict["secondaryAnchorText"] as? String,
                    intraBlockFraction: (dict["intraBlockFraction"] as? Double) ?? 0,
                    readerBlockIndex: nil,
                    atTop: (dict["atTop"] as? Bool) ?? false
                )
                DispatchQueue.main.async {
                    self.parent.onAnchorChanged?(anchor)
                }
            } else if message.name == "scrollProgress", let progress = message.body as? Double {
                DispatchQueue.main.async {
                    self.parent.onScrollProgressChanged?(progress)
                }
            } else if message.name == "flipsterPDF",
                      let dict = message.body as? [String: Any],
                      let b64 = dict["base64"] as? String,
                      let data = Data(base64Encoded: b64) {
                let rawTitle = lastWebView?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let title = rawTitle.isEmpty ? "Flipster Magazine" : rawTitle
                DispatchQueue.main.async {
                    self.parent.onPDFCaptured?(data, title)
                }
            }
        }
    }
}
