import SwiftUI
import WebKit

/// Shared-session WKWebView wrapper (using WKWebsiteDataStore.default()) so signing into Substack,
/// The Atlantic, The New York Times, or Amazon Kindle works once across reading, offline downloads,
/// and Kindle sync. Injects a lightweight selection observer to enable one-tap quote saving.
struct AuthenticatedWebView: UIViewRepresentable {
    let url: URL
    var enableSelectionBridge: Bool = true
    var initialScrollProgress: Double = 0
    var extraStartScripts: [String] = []
    var onSelectionChanged: ((String) -> Void)?
    var onScrollProgressChanged: ((Double) -> Void)?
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
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        webView.load(URLRequest(url: url))
        context.coordinator.lastWebView = webView

        DispatchQueue.main.async {
            onWebViewReady?(webView)
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.lastRequestedURL != url {
            context.coordinator.lastRequestedURL = url
            uiView.load(URLRequest(url: url))
        }
    }

    private static let selectionAndScrollJS = """
    (function() {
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

        let lastSent = -1;
        window.addEventListener('scroll', function() {
            const docHeight = Math.max(1, document.documentElement.scrollHeight - window.innerHeight);
            const ratio = Math.min(1, Math.max(0, window.scrollY / docHeight));
            if (Math.abs(ratio - lastSent) > 0.03) {
                lastSent = ratio;
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.scrollProgress) {
                    window.webkit.messageHandlers.scrollProgress.postMessage(ratio);
                }
            }
        }, { passive: true });
    })();
    """

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, WKDownloadDelegate {
        var parent: AuthenticatedWebView
        var lastRequestedURL: URL
        var didRestoreInitialScroll = false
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
            if !didRestoreInitialScroll,
               parent.initialScrollProgress > 0.08,
               parent.initialScrollProgress < 0.96 {
                didRestoreInitialScroll = true
                let target = parent.initialScrollProgress
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    let js = """
                    (function() {
                        const docHeight = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
                        if (docHeight > 120) {
                            window.scrollTo({ top: Math.round(docHeight * \(target)), behavior: 'auto' });
                        }
                    })();
                    """
                    webView.evaluateJavaScript(js, completionHandler: nil)
                }
            }
            parent.onPageLoaded?(webView, webView.url)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "quoteSelection", let selected = message.body as? String {
                DispatchQueue.main.async {
                    self.parent.onSelectionChanged?(selected)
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
