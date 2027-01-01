import Foundation
import PDFKit
import Security
import SwiftData
import UIKit
import WebKit

// MARK: - On-Device iOS Keychain Store for SFPL Library Credentials

enum SFPLKeychainStore {
    private static let service = "com.axeldurham.montaigne.sfpl"
    private static let barcodeAccount = "sfpl_barcode"
    private static let pinAccount = "sfpl_pin"
    private static let fallbackPrefix = "montaigne_sfpl_fallback_"

    static var hasCredentials: Bool {
        !(barcode ?? "").isEmpty && !(pin ?? "").isEmpty
    }

    static var barcode: String? {
        get { read(account: barcodeAccount) }
        set { save(newValue, account: barcodeAccount) }
    }

    static var pin: String? {
        get { read(account: pinAccount) }
        set { save(newValue, account: pinAccount) }
    }

    static func clear() {
        save(nil, account: barcodeAccount)
        save(nil, account: pinAccount)
    }

    private static func read(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess,
           let data = result as? Data,
           let str = String(data: data, encoding: .utf8),
           !str.isEmpty {
            return str
        }
        // Fallback for unsigned Simulator builds where Keychain returns errSecMissingEntitlement (-34018)
        let fallback = UserDefaults.standard.string(forKey: fallbackPrefix + account)
        return (fallback?.isEmpty == false) ? fallback : nil
    }

    private static func save(_ value: String?, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        UserDefaults.standard.removeObject(forKey: fallbackPrefix + account)

        guard let value, !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attrs as CFDictionary, nil)
        if status != errSecSuccess {
            UserDefaults.standard.set(value, forKey: fallbackPrefix + account)
        }
    }
}

// MARK: - Headless Flipster Automation + PDFKit Issue Importer

/// Abstracts away SFPL EZproxy + Flipster navigation:
/// 1. Authenticates via SFPL EZproxy in a hidden WKWebView using the user's Keychain barcode & PIN
/// 2. Searches Flipster for the requested magazine (e.g. "The New Yorker"), opens the latest issue
/// 3. Triggers Flipster's "Print all pages" PDF export and intercepts the PDF (via WKDownload or Blob capture)
/// 4. Parses the PDF natively with Apple's PDFKit into a full offline Explore IssuePlaylist with cover art,
///    k-means colors, and clean Reader Mode articles.
@MainActor
final class FlipsterImportService: NSObject, ObservableObject {
    static let shared = FlipsterImportService()

    @Published var isImporting = false
    @Published var activeMagazineName: String?
    @Published var statusMessage: String = ""
    @Published var lastStatusMagazineName: String?
    @Published var debugSummary: String = ""

    nonisolated static let flipsterEZProxyURL = URL(
        string: "https://ezproxy.sfpl.org/login?url=https://flipster.ebsco.com/c/gswfel"
    )!

    nonisolated static let defaultSFPLMagazines: [String] = [
        "The New Yorker",
        "The Atlantic",
        "New York Review of Books"
    ]

    /// Expands common abbreviations (like "NYRB" or "NY Review of Books") to their full Flipster catalog title.
    nonisolated static func canonicalFlipsterSearchQuery(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "nyrb" || lower == "ny review of books" || lower == "the ny review of books" {
            return "New York Review of Books"
        }
        if lower == "lrb" {
            return "London Review of Books"
        }
        return trimmed
    }

    /// Returns true if an article originated from an SFPL Flipster magazine import.
    @MainActor
    static func isSFPLArticle(_ article: Article) -> Bool {
        if article.issue?.issueKey.hasPrefix("sfpl-pdf-") == true { return true }
        let lower = article.url.lowercased()
        return lower.hasPrefix("sfpl://") || lower.contains("ezproxy.sfpl.org") || lower.contains("flipster.ebsco.com")
    }

    /// Resolves the locally cached full-color magazine PDF for an SFPL article (instant, offline, zero logins).
    @MainActor
    static func cachedPDFURL(for article: Article) -> URL? {
        guard isSFPLArticle(article),
              let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let pdfDir = docs.appendingPathComponent("FlipsterPDFs", isDirectory: true)
        if let issueKey = article.issue?.issueKey, !issueKey.isEmpty {
            let safeKey = issueKey.lowercased()
                .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            let issuePDF = pdfDir.appendingPathComponent("\(safeKey).pdf")
            if FileManager.default.fileExists(atPath: issuePDF.path) {
                return issuePDF
            }
        }
        let pubSlug = article.publicationName.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
        let latestPDF = pdfDir.appendingPathComponent("\(pubSlug)-latest.pdf")
        if FileManager.default.fileExists(atPath: latestPDF.path) {
            return latestPDF
        }
        return nil
    }

    /// Parses `#page=<N>` (1-indexed) from an SFPL article URL, defaulting to page 1.
    nonisolated static func startPageNumber(from articleURL: String) -> Int {
        if let range = articleURL.range(of: #"(?:#page=|/page/)(\d+)"#, options: .regularExpression) {
            let digits = articleURL[range].filter(\.isNumber)
            if let num = Int(digits), num >= 1 {
                return num
            }
        }
        return 1
    }

    private var headlessWebView: WKWebView?
    private var activeTask: Task<Void, Never>?
    private var activeModelContext: ModelContext?
    private var activeMagazineQuery: String = "The New Yorker"
    private var activeIssueHeading: String = ""
    private var activePullID: UUID?
    private var handledCaptureForCurrentPull = false
    private var isPullCancelled = false
    private var pdfContinuation: CheckedContinuation<Data?, Never>?
    private var downloadTempURL: URL?
    private var lastManualCaptureFingerprint: (size: Int, prefix: Data, capturedAt: Date)?

    // MARK: - Passive PDF / Blob / Fetch Capture Script

    /// Injected at document start in both headless and visible SFPL WebViews.
    /// Captures PDF Blobs (when Flipster generates a PDF via `URL.createObjectURL` or `fetch`)
    /// and posts them to native Swift via `flipsterPDF`.
    static let pdfCaptureStartJS = """
    (function() {
        if (window.__montaignePDFHooked) return;
        window.__montaignePDFHooked = true;

        const sendPDFBlob = (blob, source) => {
            try {
                if (!blob || blob.size < 20000) return;
                const type = (blob.type || '').toLowerCase();
                const reader = new FileReader();
                reader.onloadend = () => {
                    const dataURL = typeof reader.result === 'string' ? reader.result : '';
                    const comma = dataURL.indexOf(',');
                    if (comma < 0) return;
                    const b64 = dataURL.slice(comma + 1);
                    // Verify %PDF header ("JVBERi" in base64) or explicit pdf mime
                    if (type.includes('pdf') || b64.startsWith('JVBERi')) {
                        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.flipsterPDF) {
                            window.webkit.messageHandlers.flipsterPDF.postMessage({
                                source: source,
                                size: blob.size,
                                base64: b64
                            });
                        }
                    }
                };
                reader.readAsDataURL(blob);
            } catch (_) {}
        };

        // 1. Intercept URL.createObjectURL(blob)
        const origCreateObjectURL = URL.createObjectURL;
        if (typeof origCreateObjectURL === 'function') {
            URL.createObjectURL = function(obj) {
                if (obj instanceof Blob) {
                    sendPDFBlob(obj, 'createObjectURL');
                }
                return origCreateObjectURL.apply(this, arguments);
            };
        }

        // 2. Intercept fetch() returning application/pdf
        const origFetch = window.fetch;
        if (typeof origFetch === 'function') {
            window.fetch = function(input, init) {
                return origFetch.apply(this, arguments).then(resp => {
                    try {
                        const ct = (resp.headers && resp.headers.get('content-type') || '').toLowerCase();
                        const url = (resp.url || '').toLowerCase();
                        if (ct.includes('pdf') || url.includes('.pdf') || url.includes('print')) {
                            resp.clone().blob().then(b => sendPDFBlob(b, 'fetch:' + url.slice(0, 80))).catch(() => {});
                        }
                    } catch (_) {}
                    return resp;
                });
            };
        }

        // 3. Intercept XMLHttpRequest returning arraybuffer/blob PDF
        const origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.send = function() {
            this.addEventListener('load', function() {
                try {
                    const ct = (this.getResponseHeader('content-type') || '').toLowerCase();
                    if (ct.includes('pdf') || (this.responseURL || '').toLowerCase().includes('print')) {
                        if (this.response instanceof Blob) {
                            sendPDFBlob(this.response, 'xhr-blob');
                        } else if (this.response instanceof ArrayBuffer && this.response.byteLength > 20000) {
                            sendPDFBlob(new Blob([this.response], { type: 'application/pdf' }), 'xhr-ab');
                        }
                    }
                } catch (_) {}
            });
            return origSend.apply(this, arguments);
        };
    })();
    """

    // MARK: - One-Tap Headless Pull (No Flipster UI Needed)

    /// Cancels any active SFPL Flipster pull immediately and tears down the background WebView.
    func cancelPull() {
        isPullCancelled = true
        activeTask?.cancel()
        activeTask = nil
        if let pending = pdfContinuation {
            pdfContinuation = nil
            pending.resume(returning: nil)
        }
        cleanupHeadlessWebView()
        let cancelledMag = activeMagazineName
        activePullID = nil
        activeModelContext = nil
        activeMagazineName = nil
        isImporting = false
        lastStatusMagazineName = cancelledMag.map { normalizeMagazineName($0, fallbackHeading: "") }
        statusMessage = "Cancelled SFPL pull."
    }

    /// Launches a single magazine pull tracked by `activeTask` so UI actions can cleanly cancel it.
    func startPull(magazineName: String, forceRedownload: Bool = false, in context: ModelContext) {
        guard !isImporting else { return }
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.pullLatestIssue(
                magazineName: magazineName,
                forceRedownload: forceRedownload,
                in: context
            )
            self.activeTask = nil
        }
    }

    /// Pulls multiple SFPL Flipster magazines sequentially (skipping issues already up to date).
    func startBatchPull(
        magazineNames: [String] = defaultSFPLMagazines,
        forceRedownload: Bool = false,
        in context: ModelContext
    ) {
        guard !isImporting else { return }
        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.pullMultipleIssues(
                magazineNames: magazineNames,
                forceRedownload: forceRedownload,
                in: context
            )
            self.activeTask = nil
        }
    }

    func pullMultipleIssues(
        magazineNames: [String] = defaultSFPLMagazines,
        forceRedownload: Bool = false,
        in context: ModelContext
    ) async -> Int {
        guard !isImporting else { return 0 }
        guard SFPLKeychainStore.hasCredentials else {
            statusMessage = "Enter your SFPL library card & PIN first."
            return 0
        }

        isImporting = true
        isPullCancelled = false
        debugSummary = ""
        defer {
            isImporting = false
            activeMagazineName = nil
            activePullID = nil
            activeModelContext = nil
            cleanupHeadlessWebView()
        }

        var totalAdded = 0
        var pulledSummaries: [String] = []

        for (index, mag) in magazineNames.enumerated() {
            if isPullCancelled || Task.isCancelled { break }
            activeMagazineName = mag
            let prefix = "[\(index + 1)/\(magazineNames.count)] \(mag): "
            let outcome = await performPullLatestIssue(
                magazineName: mag,
                forceRedownload: forceRedownload,
                statusPrefix: prefix,
                in: context
            )
            totalAdded += outcome.added
            pulledSummaries.append("\(mag): \(outcome.shortNote)")
            cleanupHeadlessWebView()
        }

        if isPullCancelled || Task.isCancelled {
            statusMessage = "Cancelled SFPL batch pull."
        } else {
            statusMessage = pulledSummaries.joined(separator: " · ")
        }
        return totalAdded
    }

    /// Fully automated pipeline: signs into SFPL EZproxy using Keychain credentials, opens the latest
    /// issue of `magazineName` (e.g. "The New Yorker") in Flipster, exports "Print all pages" as PDF,
    /// and parses it with PDFKit straight onto the Explore shelf.
    func pullLatestIssue(
        magazineName: String,
        forceRedownload: Bool = false,
        in context: ModelContext
    ) async -> Int {
        guard !isImporting else { return 0 }
        guard SFPLKeychainStore.hasCredentials else {
            statusMessage = "Enter your SFPL library card & PIN first."
            return 0
        }

        isImporting = true
        isPullCancelled = false
        activeMagazineName = magazineName
        debugSummary = ""

        defer {
            isImporting = false
            activeMagazineName = nil
            activePullID = nil
            activeModelContext = nil
            cleanupHeadlessWebView()
        }

        let outcome = await performPullLatestIssue(
            magazineName: magazineName,
            forceRedownload: forceRedownload,
            statusPrefix: "",
            in: context
        )
        return outcome.added
    }

    private func performPullLatestIssue(
        magazineName: String,
        forceRedownload: Bool,
        statusPrefix: String,
        in context: ModelContext
    ) async -> (added: Int, shortNote: String) {
        guard let barcode = SFPLKeychainStore.barcode,
              let pin = SFPLKeychainStore.pin,
              !barcode.isEmpty, !pin.isEmpty else {
            statusMessage = "Enter your SFPL library card & PIN first."
            return (0, "missing card")
        }

        statusMessage = "\(statusPrefix)Connecting to SFPL Flipster…"
        activeModelContext = context
        activeMagazineQuery = magazineName
        lastStatusMagazineName = normalizeMagazineName(magazineName, fallbackHeading: "")
        activeIssueHeading = ""
        activePullID = UUID()
        handledCaptureForCurrentPull = false

        let wv = makeHeadlessWebView()
        self.headlessWebView = wv

        // Step 1: Load SFPL EZproxy Flipster entry and wait for page DOM to finish loading
        wv.load(URLRequest(url: Self.flipsterEZProxyURL))

        // Wait until either the SFPL barcode/PIN inputs exist in DOM OR we've already landed on Flipster
        let initialReady = await waitForJSReady(on: wv, timeoutSeconds: 20) {
            """
            (function() {
                if (location.host.toLowerCase().includes('flipster') && location.pathname.includes('/c/')) return 'flipster';
                if (document.getElementById('barcode') && document.getElementById('pin')) return 'login';
                return '';
            })();
            """
        }

        guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }

        if initialReady.isEmpty {
            statusMessage = "\(statusPrefix)Timed out loading SFPL login page."
            debugSummary = "url=\(wv.url?.absoluteString ?? "nil")"
            return (0, "login timeout")
        }

        // Step 2: If on SFPL EZproxy login page, auto-fill #barcode + #pin and submit form
        if initialReady == "login" {
            statusMessage = "\(statusPrefix)Signing into SF Public Library…"
            let submitted = (try? await wv.callAsyncJavaScript(
                Self.autoLoginSFPLBodyJS,
                arguments: ["barcode": barcode, "pin": pin],
                in: nil,
                contentWorld: .page
            )) as? String ?? "err"

            // Wait for EZproxy -> EBSCO -> Flipster SPA redirect (can take 8-20s on SFPL)
            let postLoginState = await waitForJSReady(on: wv, timeoutSeconds: 35) {
                """
                (function() {
                    const host = location.host.toLowerCase();
                    if (host.includes('flipster') && location.pathname.includes('/c/')) return 'flipster';
                    const errEl = document.querySelector('.alert-danger, .error, [role="alert"]');
                    if (errEl && (errEl.innerText || '').trim().length > 4) {
                        return 'error:' + errEl.innerText.trim().slice(0, 120);
                    }
                    return '';
                })();
                """
            }

            guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }

            guard postLoginState == "flipster" else {
                if postLoginState.hasPrefix("error:") {
                    statusMessage = "\(statusPrefix)SFPL rejected login: \(postLoginState.dropFirst(6))"
                } else {
                    statusMessage = "\(statusPrefix)SFPL login timed out before reaching Flipster."
                }
                debugSummary = "submit=\(submitted) | state=\(postLoginState) | url=\(wv.url?.absoluteString ?? "nil")"
                return (0, "login failed")
            }
        }

        // Step 3: Navigate directly to Flipster search results for `searchQuery`
        let searchQuery = Self.canonicalFlipsterSearchQuery(for: magazineName)
        statusMessage = "\(statusPrefix)Finding latest \(magazineName) issue…"
        await interruptibleSleep(seconds: 2.0)
        guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }

        let queryEncoded = searchQuery.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? searchQuery
        let navResultsJS = """
            (function() {
                const m = location.pathname.match(/^(\\/c\\/[a-z0-9]+)/i);
                if (m) {
                    location.href = location.origin + m[1] + '/results?q=\(queryEncoded)&fieldCode=&sortBy=relevance&initiatedBy=typed-in';
                    return 'navigated';
                }
                const input = document.querySelector('input[type="search"], input[placeholder*="Search" i]');
                if (input) {
                    const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value').set;
                    setter.call(input, '\(searchQuery.replacingOccurrences(of: "'", with: "\\'"))');
                    input.dispatchEvent(new Event('input', { bubbles: true }));
                    const btn = document.querySelector('button[type="submit"], button[aria-label*="Search" i]');
                    if (btn) btn.click();
                    return 'typed';
                }
                return 'none';
            })();
        """
        _ = try? await wv.evaluateJavaScript(navResultsJS)

        // Wait for the search results route to actually load so we never click a stale homepage/recent card
        _ = await waitForCondition(on: wv, timeoutSeconds: 10) { url, _ in
            url?.path.contains("/results") == true
        }
        await interruptibleSleep(seconds: 1.5)
        guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }

        // Step 4: Wait for search results and click the best-matching magazine
        let clickedResult = await retryJS(on: wv, attempts: 12, intervalSeconds: 1.5, js: Self.clickMagazineResultJS(magazineName: searchQuery))
        guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }
        guard clickedResult.hasPrefix("clicked:") else {
            statusMessage = "\(statusPrefix)Couldn’t find \(magazineName) in SFPL Flipster."
            debugSummary = clickedResult
            return (0, "not found")
        }

        // Wait briefly for details/reader navigation after clicking the result card
        _ = await waitForCondition(on: wv, timeoutSeconds: 10) { url, _ in
            guard let path = url?.path else { return false }
            return path.contains("/details/") || path.contains("/reader/")
        }

        // Step 5: Wait for details page and click "Read now" / "Read this issue"
        statusMessage = "\(statusPrefix)Opening latest \(magazineName) issue…"
        let clickedRead = await retryJS(on: wv, attempts: 12, intervalSeconds: 1.5, js: Self.clickReadNowJS)
        guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }
        guard clickedRead.hasPrefix("clicked:") || (wv.url?.path.contains("/reader/") == true) else {
            statusMessage = "\(statusPrefix)Found \(magazineName), but couldn’t open the issue viewer."
            debugSummary = clickedResult + " | " + clickedRead
            return (0, "viewer error")
        }

        // Step 6: Wait for Flipster reader toolbar (`⋮` menu button) to mount
        let readerReady = await waitForCondition(on: wv, timeoutSeconds: 18) { url, _ in
            url?.path.contains("/reader/") == true
        }
        guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }
        guard readerReady else {
            statusMessage = "\(statusPrefix)Timed out waiting for Flipster issue viewer."
            return (0, "reader timeout")
        }
        await interruptibleSleep(seconds: 2.5)
        guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }

        // Read the issue heading strictly from the reader title element (avoiding broad <header> nav chrome)
        let headingJS = """
        (function() {
            const h1 = document.querySelector('h1, [data-testid*="title" i], [aria-label*="issue" i]');
            const t = (h1 && h1.innerText || '').trim();
            if (t.length >= 4 && t.length <= 160) return t;
            return (document.title || '').trim();
        })();
        """
        if let heading = try? await wv.evaluateJavaScript(headingJS) as? String {
            activeIssueHeading = heading.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Skip expensive PDF export if we already have this exact dated issue on disk (unless forceRedownload)
        if !forceRedownload,
           let headingDate = extractIssueDateLabel(fromHeading: activeIssueHeading),
           let existingIssue = findExistingIssue(magazineName: magazineName, issueDateLabel: headingDate, in: context),
           !existingIssue.articles.isEmpty {
            statusMessage = "\(statusPrefix)Already up to date: \(existingIssue.title)."
            debugSummary = "skipped-existing:\(existingIssue.issueKey)"
            return (0, "up to date")
        }

        // Step 7: Open Flipster's `⋮` menu -> Print -> "Print all pages" -> Print, and await PDF capture
        statusMessage = "\(statusPrefix)Exporting full issue PDF from Flipster…"
        var restrictedReason: String?
        let pdfData: Data? = await withCheckedContinuation { continuation in
            self.pdfContinuation = continuation

            Task { @MainActor in
                // Click the three-dots menu / Print button
                let menuRes = await self.retryJS(on: wv, attempts: 8, intervalSeconds: 1.0, js: Self.openPrintDialogJS)
                let confirmRes: String
                if menuRes.hasPrefix("restricted:") {
                    confirmRes = menuRes
                } else {
                    confirmRes = await self.retryJS(on: wv, attempts: 10, intervalSeconds: 1.0, js: Self.selectPrintAllAndSubmitJS)
                }
                self.debugSummary = "\(clickedResult) | \(clickedRead) | \(menuRes) | \(confirmRes)"

                if confirmRes.hasPrefix("restricted:") {
                    restrictedReason = confirmRes
                    if let pending = self.pdfContinuation {
                        self.pdfContinuation = nil
                        pending.resume(returning: nil)
                    }
                    return
                }

                // If Print wasn't even submitted, fail fast instead of hanging 75s
                let waitSeconds: Double = confirmRes.hasPrefix("submitted:") ? 75.0 : 8.0
                await self.interruptibleSleep(seconds: waitSeconds)
                if let pending = self.pdfContinuation {
                    self.pdfContinuation = nil
                    pending.resume(returning: nil)
                }
            }
        }

        guard !isPullCancelled && !Task.isCancelled else { return (0, "cancelled") }

        if let restrictedReason {
            statusMessage = "\(statusPrefix)\(magazineName) restricts “Print all pages” on Flipster. You can still read it in the Browse SFPL tab."
            debugSummary += " | \(restrictedReason)"
            return (0, "print restricted")
        }

        guard let pdfData, !pdfData.isEmpty else {
            statusMessage = "\(statusPrefix)Flipster didn’t return a PDF. Try Browse SFPL and tap ⋮ → Print → Print all pages."
            return (0, "no PDF")
        }

        // Step 8: Parse the PDF natively with PDFKit into Explore IssuePlaylist + Articles
        statusMessage = "\(statusPrefix)Parsing issue into Clean Reader Mode…"
        let added = await importPDFData(
            pdfData,
            magazineName: magazineName,
            issueHeading: activeIssueHeading,
            sourceURL: wv.url?.absoluteString ?? Self.flipsterEZProxyURL.absoluteString,
            in: context
        )
        return (added, added > 0 ? "+\(added) pieces" : "0 pieces")
    }

    /// Re-parses a locally cached Flipster PDF from `Documents/FlipsterPDFs/` without re-downloading.
    func cachedFlipsterPDFs() -> [(name: String, url: URL)] {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return []
        }
        let pdfDir = docs.appendingPathComponent("FlipsterPDFs", isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: pdfDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        // Deduplicate by canonical publication key (keeping the most recently modified cached PDF)
        var bestByKey: [String: (name: String, url: URL, modDate: Date)] = [:]
        for url in urls where url.pathExtension.lowercased() == "pdf" && !url.lastPathComponent.hasPrefix("sfpl-pdf-") {
            let rawSlug = url.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "-latest", with: "")
                .replacingOccurrences(of: "-", with: " ")
            let name = normalizeMagazineName(rawSlug, fallbackHeading: "")
            let key = Self.canonicalPubComparisonKey(name)
            let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if let existing = bestByKey[key] {
                if modDate > existing.modDate {
                    bestByKey[key] = (name, url, modDate)
                }
            } else {
                bestByKey[key] = (name, url, modDate)
            }
        }
        return bestByKey.values
            .sorted { $0.name < $1.name }
            .map { (name: $0.name, url: $0.url) }
    }

    func reparseCachedPDF(at url: URL, magazineName: String, in context: ModelContext) async -> Int {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            statusMessage = "Cached PDF could not be read."
            return 0
        }
        isImporting = true
        activeMagazineName = magazineName
        statusMessage = "Re-parsing cached \(magazineName) PDF…"
        defer {
            isImporting = false
            activeMagazineName = nil
        }
        return await importPDFData(
            data,
            magazineName: magazineName,
            issueHeading: "",
            sourceURL: Self.flipsterEZProxyURL.absoluteString,
            in: context
        )
    }

    private func findExistingIssue(
        magazineName: String,
        issueDateLabel: String,
        in context: ModelContext
    ) -> IssuePlaylist? {
        let cleanMagName = normalizeMagazineName(magazineName, fallbackHeading: "")
        let targetKey = Self.canonicalPubComparisonKey(cleanMagName)
        let allPubs = (try? context.fetch(FetchDescriptor<Publication>())) ?? []
        guard let pub = allPubs.first(where: { Self.canonicalPubComparisonKey($0.name) == targetKey }) else {
            return nil
        }
        let expectedKey = "sfpl-pdf-\(pub.id.uuidString)-\(issueDateLabel.lowercased())"
        return pub.issues.first { issue in
            issue.issueKey.lowercased() == expectedKey
                || issue.title.lowercased().contains(issueDateLabel.lowercased())
        }
    }

    // MARK: - PDFKit Magazine Parser (Cover + TOC Outline / Smart Article Splitter)

    /// Parses a Flipster magazine PDF (either from headless pull OR intercepted when user taps Print in Flipster)
    /// into a native Explore `IssuePlaylist` with crisp cover artwork, k-means colors, and offline Clean Reader articles.
    func importPDFData(
        _ data: Data,
        magazineName: String,
        issueHeading: String = "",
        sourceURL: String = "",
        in context: ModelContext
    ) async -> Int {
        guard let pdf = PDFDocument(data: data), pdf.pageCount > 0 else {
            statusMessage = "Downloaded file wasn’t a valid PDF."
            return 0
        }

        // 1. Normalize magazine name, cache latest downloaded PDF under canonical slug, and render cover JPEG
        let cleanMagName = normalizeMagazineName(magazineName, fallbackHeading: issueHeading)
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let pdfDir = docs.appendingPathComponent("FlipsterPDFs", isDirectory: true)
            try? FileManager.default.createDirectory(at: pdfDir, withIntermediateDirectories: true)
            let slug = cleanMagName.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            try? data.write(to: pdfDir.appendingPathComponent("\(slug)-latest.pdf"))
        }

        let coverFileURL = saveCoverImage(from: pdf, magazineName: cleanMagName)
        let coverURLString = coverFileURL?.absoluteString

        // 2. Find or create matching Publication using strict normalized matching so different magazines
        //    (e.g. "The New Yorker" vs "NY Review of Books") can never collide or overwrite each other.
        let allPubs = (try? context.fetch(FetchDescriptor<Publication>())) ?? []
        let targetKey = Self.canonicalPubComparisonKey(cleanMagName)
        let publication: Publication
        if let existing = allPubs.first(where: { Self.canonicalPubComparisonKey($0.name) == targetKey }) {
            publication = existing
        } else {
            let created = Publication(
                name: cleanMagName,
                shortName: String(cleanMagName.prefix(11)),
                category: .magazine,
                feedURL: "",
                homeURL: sourceURL,
                accentHex: "#5C4033",
                iconSystemName: "book.pages",
                requiresSubscription: false,
                hasUnviewedIssue: true,
                sortOrder: (allPubs.map(\.sortOrder).max() ?? 10) + 1
            )
            context.insert(created)
            publication = created
        }

        let issueLabel = extractIssueDateLabel(from: issueHeading, pdf: pdf)
        let displayTitle = "\(publication.name) · \(issueLabel) (SFPL)"
        let issueKey = "sfpl-pdf-\(publication.id.uuidString)-\(issueLabel.lowercased())"

        // Also cache a per-issue PDF copy so past issues retain their own offline magazine pages
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let pdfDir = docs.appendingPathComponent("FlipsterPDFs", isDirectory: true)
            let safeKey = issueKey.lowercased()
                .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            try? data.write(to: pdfDir.appendingPathComponent("\(safeKey).pdf"))
        }

        // Match existing issue by canonical issueKey, displayTitle, or equivalent normalized date label
        // (so e.g. "Jan 2027" and "JANUARY 2027" or "Jan 14, 2027" and "January 14, 2027" always merge cleanly)
        let matchingIssues = publication.issues.filter { existing in
            if existing.issueKey.lowercased() == issueKey.lowercased()
                || existing.title.lowercased() == displayTitle.lowercased() {
                return true
            }
            if existing.issueKey.hasPrefix("sfpl-pdf-"),
               let existingDate = extractIssueDateLabel(fromHeading: existing.title) {
                return existingDate.lowercased() == issueLabel.lowercased()
            }
            return false
        }

        let issue: IssuePlaylist
        if let primary = matchingIssues.first {
            primary.issueKey = issueKey
            primary.title = displayTitle
            primary.publishedAt = Date()
            // Remove any stale duplicate issue with an old un-normalized date variant
            for extra in matchingIssues.dropFirst() {
                DefaultPublications.deleteIssue(extra, in: context)
            }
            issue = primary
        } else {
            issue = IssuePlaylist(
                title: displayTitle,
                subtitle: "\(pdf.pageCount) pages · SFPL",
                issueKey: issueKey,
                publishedAt: Date(),
                coverImageURL: coverURLString,
                accentHex: publication.accentHex,
                isSavedToLibrary: false,
                publication: publication
            )
            context.insert(issue)
            publication.issues.append(issue)
        }

        if let coverURLString {
            issue.coverImageURL = coverURLString
        }

        let palette = await ColorExtractor.shared.palette(
            forImageURL: coverURLString,
            fallbackHex: publication.accentHex
        )

        // 3. Extract structured articles from PDFOutline (preferred) or intelligent page-range chunking
        let magSlug = cleanMagName.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
        let extractedArticles = await extractArticlesFromPDF(pdf, magazineSlug: magSlug)
        guard !extractedArticles.isEmpty else {
            statusMessage = "Imported cover, but PDF had no selectable text layer."
            try? context.save()
            return 0
        }

        // Update matching articles in place on re-pull so Article.id (DiaryEntry links), read state,
        // reading progress, saved flags, and attached quotes are preserved 100% intact.
        func normalizedPieceKey(_ title: String) -> String {
            title.lowercased()
                .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var existingByTitle: [String: Article] = [:]
        var previousArticles = issue.articles
        for old in previousArticles {
            let key = normalizedPieceKey(old.title)
            if !key.isEmpty && existingByTitle[key] == nil {
                existingByTitle[key] = old
            }
        }

        var keptArticleIDs: Set<UUID> = []
        var updatedArticles: [Article] = []
        var addedCount = 0

        for (idx, piece) in extractedArticles.enumerated() {
            let proseOnly = PDFInlineFigureMarker.stripMarkers(from: piece.plainText)
            let words = proseOnly.split(whereSeparator: \.isWhitespace).count
            let excerpt = String(proseOnly.prefix(200)).replacingOccurrences(of: "\n", with: " ")
            let articleURL = sourceURL.isEmpty
                ? "sfpl://flipster/\(issueKey)/page/\(piece.startPage)"
                : "\(sourceURL)#page=\(piece.startPage)"
            let key = normalizedPieceKey(piece.title)

            if let existing = existingByTitle.removeValue(forKey: key) {
                existing.url = articleURL
                existing.title = piece.title
                existing.author = piece.author
                existing.publicationName = publication.name
                existing.excerpt = excerpt
                existing.coverImageURL = coverURLString
                existing.keyColorHex = palette.primaryHex
                existing.secondaryColorHex = palette.secondaryHex
                existing.orderInIssue = idx
                existing.estimatedMinutes = max(2, words / 220)
                existing.offlineState = .downloaded
                existing.cachedPlainText = piece.plainText
                existing.downloadedAt = Date()
                existing.issue = issue
                keptArticleIDs.insert(existing.id)
                updatedArticles.append(existing)
            } else {
                let article = Article(
                    url: articleURL,
                    title: piece.title,
                    author: piece.author,
                    publicationName: publication.name,
                    excerpt: excerpt,
                    coverImageURL: coverURLString,
                    keyColorHex: palette.primaryHex,
                    secondaryColorHex: palette.secondaryHex,
                    publishedAt: Date(),
                    orderInIssue: idx,
                    estimatedMinutes: max(2, words / 220),
                    offlineState: .downloaded,
                    cachedPlainText: piece.plainText,
                    issue: issue
                )
                article.downloadedAt = Date()
                context.insert(article)
                keptArticleIDs.insert(article.id)
                updatedArticles.append(article)
            }
            addedCount += 1
        }

        // Remove stale old articles not matched above, while preserving any that have quotes or read/saved history
        for old in previousArticles where !keptArticleIDs.contains(old.id) {
            if !old.quotes.isEmpty || old.isRead || old.isSaved {
                old.issue = nil
            } else {
                context.delete(old)
            }
        }
        issue.articles = updatedArticles

        issue.subtitle = "\(issue.articles.count) pieces · Offline (SFPL)"
        publication.hasUnviewedIssue = true
        publication.lastRefreshedAt = Date()
        try? context.save()
        if cleanMagName == "The New Yorker" {
            DefaultPublications.migrateLegacyNewYorkerIfNeeded(in: context)
        }

        lastStatusMagazineName = publication.name
        statusMessage = addedCount > 0
            ? "Added \(addedCount) offline pieces to \(displayTitle) on Explore!"
            : "\(displayTitle) is already on your Explore shelf."
        return addedCount
    }

    // MARK: - PDF Article Splitting Helpers

    private struct ExtractedPDFPiece {
        var title: String
        var author: String
        var startPage: Int
        var plainText: String
    }

    private struct PrintedPageMap {
        var consensusOffset: Int
        var exactPrintedToPDF: [Int: Int]
        var pagesWithFolio: Set<Int>
        var learnedRunningHeaders: Set<String> = []

        func pdfIndex(forPrintedPage printed: Int, pageCount: Int) -> Int {
            if let exact = exactPrintedToPDF[printed] {
                return exact
            }
            return max(1, min(pageCount - 1, printed + consensusOffset))
        }
    }

    private struct TOCEntry {
        var printedPage: Int
        var title: String
        var author: String
        var isInsetPoem: Bool = false
    }

    private func extractArticlesFromPDF(_ pdf: PDFDocument, magazineSlug: String = "magazine") async -> [ExtractedPDFPiece] {
        let pageMap = buildPrintedPageMap(pdf)

        // Strategy A: Use the PDF's embedded Table of Contents (PDFOutline) when available
        if let root = pdf.outlineRoot {
            var outlineItems: [(title: String, pageIndex: Int)] = []
            collectOutline(node: root, pdf: pdf, into: &outlineItems)

            let filtered = outlineItems
                .filter { item in
                    let t = item.title.lowercased()
                    return item.title.count >= 3
                        && !["cover", "front cover", "back cover", "contents", "table of contents"].contains(t)
                }
                .sorted { $0.pageIndex < $1.pageIndex }

            if filtered.count >= 2 {
                var pieces: [ExtractedPDFPiece] = []
                for i in 0..<filtered.count {
                    let start = filtered[i].pageIndex
                    let end = (i + 1 < filtered.count) ? max(start, filtered[i + 1].pageIndex - 1) : (pdf.pageCount - 1)
                    let clampedEnd = min(pdf.pageCount - 1, max(start, min(end, start + 28)))
                    let rawText = await extractStructuredArticleText(
                        in: pdf,
                        fromPage: start,
                        throughPage: clampedEnd,
                        pageMap: pageMap,
                        magazineSlug: magazineSlug
                    )
                    if PDFInlineFigureMarker.stripMarkers(from: rawText).count >= 180 {
                        pieces.append(
                            ExtractedPDFPiece(
                                title: filtered[i].title,
                                author: "",
                                startPage: start + 1,
                                plainText: rawText
                            )
                        )
                    }
                }
                if !pieces.isEmpty {
                    return pieces
                }
            }
        }

        // Strategy B: General geometry-first Table of Contents parser (handles tabular/dot-leader TOCs like
        // The New Yorker & NYRB AND multi-column vertical card / callout TOCs like The Atlantic & National Review)
        let tocPieces = await extractArticlesFromPrintedTOC(pdf, pageMap: pageMap, magazineSlug: magazineSlug)
        if tocPieces.count >= 3 {
            return tocPieces
        }

        // Strategy C: Fallback — scan non-ad pages for substantial text articles & group consecutive pages
        var pieces: [ExtractedPDFPiece] = []
        var currentTitle: String?
        var currentStartPage = 1
        var currentPagesText: [String] = []

        func flushCurrent() {
            guard let title = currentTitle else { return }
            let joined = cleanPDFText(currentPagesText.joined(separator: "\n\n"))
            if joined.count >= 220 {
                pieces.append(
                    ExtractedPDFPiece(
                        title: title,
                        author: "",
                        startPage: currentStartPage,
                        plainText: joined
                    )
                )
            }
            currentTitle = nil
            currentPagesText = []
        }

        for pageIndex in 1..<pdf.pageCount {
            guard let page = pdf.page(at: pageIndex),
                  !isAdvertisementOrClassifiedsPage(page, pdfIndex: pageIndex, pageMap: pageMap),
                  let raw = page.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  raw.count >= 140 else {
                continue
            }

            let lines = raw
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0.count >= 3 && !$0.allSatisfy(\.isNumber) }

            let candidateHeading = lines.first { line in
                line.count >= 6 && line.count <= 90
                    && !line.lowercased().contains("the new yorker")
                    && !line.lowercased().hasPrefix("http")
            }

            let looksLikeNewArticle = (currentTitle == nil)
                || (currentPagesText.count >= 6)
                || (candidateHeading != nil && currentPagesText.count >= 2 && (lines.first?.count ?? 999) <= 55)

            if looksLikeNewArticle {
                flushCurrent()
                currentTitle = candidateHeading ?? "Page \(pageIndex + 1)"
                currentStartPage = pageIndex + 1
                currentPagesText = [raw]
            } else {
                currentPagesText.append(raw)
            }
        }
        flushCurrent()
        return pieces
    }

    // MARK: - General Geometry-First TOC & Printed Page Map Engine

    private static func compactComparisonKey(_ text: String) -> String {
        text.lowercased().replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
    }

    /// Collapses faux-bold / shadow overprint duplicates (2x, 3x, or 4x) that PDFKit merges onto one line
    /// (e.g. "By Ashley Parker By Ashley Parker", "74 74 74", "747474", or "Telephone Made T elephone Made").
    private static func collapseDuplicateHalfLine(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = trimmed.split(separator: " ").map(String.init)

        // Single-token numeric overprint (e.g. "7474" or "747474" when iOS PDFKit glues faux-bold digits with no space).
        // Require partLen >= 2 (for 2x) or count >= 3 (for 3x) so real page numbers like 11, 22, 33, 44 are never touched!
        if words.count == 1 && trimmed.allSatisfy(\.isNumber) && trimmed.count >= 3 {
            for repeats in [3, 2, 4] where trimmed.count % repeats == 0 {
                let partLen = trimmed.count / repeats
                if repeats == 2 && partLen < 2 { continue }
                let part = String(trimmed.prefix(partLen))
                if String(repeating: part, count: repeats) == trimmed {
                    return part
                }
            }
            return trimmed
        }

        // Single-token short letter overprint (e.g. "WW", "OO", "pepe" when iOS PDFKit glues faux-bold knockout chars).
        // Must be letters only so real double-digit page numbers like 11, 22, 33, 44, 55, 66 are never collapsed!
        if words.count == 1 && trimmed.count >= 2 && trimmed.count <= 6 && trimmed.count % 2 == 0 && trimmed.allSatisfy(\.isLetter) {
            let halfLen = trimmed.count / 2
            let firstHalf = String(trimmed.prefix(halfLen))
            let secondHalf = String(trimmed.suffix(halfLen))
            if firstHalf == secondHalf {
                // Keep lowercase "oo"/"ee"/"mm"/"ll" and valid English doubled words, but collapse uppercase "OO"/"WW" drop-cap overprints
                let keepExact: Set<String> = ["II", "ii", "oo", "ee", "mm", "ll", "mama", "papa", "nana", "coco", "dodo", "lulu", "tutu", "yoyo", "gogo", "momo", "nono", "soso", "booboo", "bonbon", "cancan", "murmur", "tartar", "dumdum"]
                if !keepExact.contains(trimmed) && !keepExact.contains(trimmed.lowercased()) || (trimmed == "OO") {
                    return firstHalf
                }
            }
        }

        // Character-level 2x/3x compact overprint deduplication: handles glued seams like
        // "AMONG T H EAMONG THE" -> "AMONG THE", "BY IDR EES K A HLOONBY IDREES KAHLOON" -> "BY IDREES KAHLOON",
        // "SUB UR B TO SUB UR B.SUBURB TO SUBURB." -> "SUBURB TO SUBURB."
        let fullCompact = compactComparisonKey(trimmed)
        for repeats in [3, 2] where fullCompact.count >= repeats * 3 && fullCompact.count % repeats == 0 {
            let partLen = fullCompact.count / repeats
            let firstPart = String(fullCompact.prefix(partLen))
            if String(repeating: firstPart, count: repeats) == fullCompact {
                // Build exact character-level prefix AND suffix whose compactComparisonKey == firstPart,
                // then pick the cleaner copy (fewer intra-word spaces!).
                var prefixEnd = trimmed.startIndex
                var pCompact = ""
                for idx in trimmed.indices {
                    let ch = trimmed[idx]
                    if !ch.isWhitespace { pCompact.append(ch.lowercased()) }
                    if pCompact.count == partLen {
                        prefixEnd = trimmed.index(after: idx)
                        break
                    }
                }
                let prefixCand = String(trimmed[..<prefixEnd]).trimmingCharacters(in: .whitespacesAndNewlines)

                var suffixStart = trimmed.endIndex
                var sCompactCount = 0
                for idx in trimmed.indices.reversed() {
                    let ch = trimmed[idx]
                    if !ch.isWhitespace { sCompactCount += 1 }
                    if sCompactCount == partLen {
                        suffixStart = idx
                        break
                    }
                }
                let suffixCand = String(trimmed[suffixStart...]).trimmingCharacters(in: .whitespacesAndNewlines)

                let candidates = [prefixCand, suffixCand].filter { compactComparisonKey($0) == firstPart && !$0.isEmpty }
                if let best = candidates.min(by: { $0.count < $1.count }) {
                    return best
                }
            }
        }

        guard words.count >= 2 else { return trimmed }

        for repeats in [3, 2, 4] {
            if words.count >= repeats && words.count % repeats == 0 {
                let chunkLen = words.count / repeats
                let chunks = (0..<repeats).map { idx in
                    words[(idx * chunkLen)..<((idx + 1) * chunkLen)].joined(separator: " ")
                }
                let firstKey = compactComparisonKey(chunks[0])
                if !firstKey.isEmpty && chunks.dropFirst().allSatisfy({ compactComparisonKey($0) == firstKey }) {
                    return chunks.min(by: { $0.count < $1.count }) ?? chunks[0]
                }
            }
        }

        // Collapse consecutive 2-word or 3-word phrase overprint repeats inside a line
        // (e.g. "BY JAMIE BY JAMIE THOMPSON" -> "BY JAMIE THOMPSON").
        var dedupWords = words
        for spanLen in [3, 2] {
            var i = 0
            while i + spanLen * 2 <= dedupWords.count {
                let leftKey = compactComparisonKey(dedupWords[i..<(i + spanLen)].joined(separator: " "))
                let rightKey = compactComparisonKey(dedupWords[(i + spanLen)..<(i + spanLen * 2)].joined(separator: " "))
                if !leftKey.isEmpty && leftKey == rightKey {
                    dedupWords.removeSubrange((i + spanLen)..<(i + spanLen * 2))
                } else {
                    i += 1
                }
            }
        }
        if dedupWords.count < words.count {
            return dedupWords.joined(separator: " ")
        }
        return trimmed
    }

    /// Collapses spaced-out display words like "C O N T E N T S" -> "CONTENTS".
    private static func collapseSpacedLetters(_ text: String) -> String {
        let parts = text.split(separator: " ")
        if parts.count >= 4 && parts.allSatisfy({ $0.count == 1 }) {
            return parts.joined()
        }
        return text
    }

    private static func normalizedRunningMarginKey(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"\d+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[^a-z]"#, with: "", options: .regularExpression)
    }

    /// Extracts deduplicated visual lines with bounds and font metrics from a PDF page,
    /// stripping faux-bold/knockout overprints (both exact and sub-line ghost selections),
    /// multi-line `\n` hyphen artifacts, and vertical margin credits.
    private func extractVisualLines(from page: PDFPage) -> [PDFVisualLine] {
        let media = page.bounds(for: .mediaBox)
        guard let full = page.selection(for: media) else { return [] }
        let rawLines = full.selectionsByLine()

        var result: [PDFVisualLine] = []
        for sel in rawLines {
            var rawStr = (sel.string ?? "")
                .replacingOccurrences(of: "\u{00A0}", with: " ")
                .replacingOccurrences(of: "\u{00AD}", with: "")
                .replacingOccurrences(of: "\u{FFFC}", with: "")
                // Strip non-printing ASCII control chars (e.g. \x08 backspace in National Review TOC rows)
                .replacingOccurrences(of: #"[\x00-\x08\x0B\x0C\x0E-\x1F]"#, with: " ", options: .regularExpression)
            // If PDFKit emitted a multi-line selection containing a hyphenated wrap ("news-\npaper"),
            // rejoin before collapsing whitespace so it never turns into "news- paper".
            if rawStr.contains("\n") || rawStr.contains("\r") {
                rawStr = rawStr
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: #"([A-Za-z]{2,})[\x{2010}\x{2011}-]\s*\n\s*([a-z]{2,})"#, with: "$1$2", options: .regularExpression)
                    .replacingOccurrences(of: "\n", with: " ")
            }
            let rawText = rawStr
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }

            let text = Self.collapseDuplicateHalfLine(rawText)
            // Skip print-production placeholder tokens (e.g. "TK 2024" in The Atlantic proofs)
            if text.range(of: #"^TK\s*\d{4}$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                continue
            }
            let b = sel.bounds(for: page)
            guard b.width > 1 && b.height > 1 else { continue }
            // Skip rotated vertical gutter illustration credits (tall & narrow along page edge)
            if b.width < 24 && b.height > b.width * 2.5 { continue }

            let metrics = dominantFontMetrics(for: sel)
            let ck = Self.compactComparisonKey(text)

            // Deduplicate overlapping faux-bold/overprint lines at the same (x, y)
            if let dupIdx = result.firstIndex(where: { existing in
                abs(existing.bounds.minX - b.minX) <= 3.5
                    && abs(existing.bounds.minY - b.minY) <= 3.5
                    && Self.compactComparisonKey(existing.text) == ck
            }) {
                result[dupIdx].overprintCount += 1
                result[dupIdx].isBold = true
                if text.count < result[dupIdx].text.count {
                    result[dupIdx].text = text
                }
                continue
            }

            result.append(
                PDFVisualLine(
                    text: text,
                    bounds: b,
                    fontSize: metrics.size,
                    fontName: metrics.fontName,
                    isBold: metrics.isBold,
                    isItalic: metrics.isItalic,
                    overprintCount: 1
                )
            )
        }

        // Second pass: drop narrower sub-line knockout/shadow ghost selections that sit at the exact same
        // vertical band & overlapping horizontal position as a wider line (kills "WW W liftlift lift",
        // "the the the", "bathtubbathtub", ": : : Architects", "o o o Ulysses").
        guard result.count >= 2 else { return result }
        var dropIndices: Set<Int> = []
        let compactKeys = result.map { Self.compactComparisonKey($0.text) }

        for i in result.indices {
            if dropIndices.contains(i) { continue }
            let a = result[i]
            // Never let tall multi-line composite boxes (like TOC cards "64A New Age of Sail", h=102.5)
            // swallow real single-line tokens ("64") that sit inside them!
            guard a.bounds.height <= 42.0 else { continue }
            let aKey = compactKeys[i]
            for j in result.indices where j != i && !dropIndices.contains(j) {
                let b = result[j]
                let bKey = compactKeys[j]
                // Check same visual line height (vertical overlap >= 60% of shorter box)
                let yInter = min(a.bounds.maxY, b.bounds.maxY) - max(a.bounds.minY, b.bounds.minY)
                let minH = max(1.0, min(a.bounds.height, b.bounds.height))
                guard yInter >= minH * 0.60 else { continue }

                // Check horizontal overlap >= 45% of narrower box's width (prevents dropping adjacent non-overlapping tokens)
                let xInter = min(a.bounds.maxX, b.bounds.maxX) - max(a.bounds.minX, b.bounds.minX)
                let bW = max(1.0, b.bounds.width)
                guard xInter >= bW * 0.45 else { continue }

                // Drop tiny punctuation-only ghost fragments (e.g. ":" overlapping a 2-line selection)
                if bKey.isEmpty || bKey.allSatisfy({ !$0.isLetter && !$0.isNumber }) {
                    if a.bounds.width > b.bounds.width || aKey.count > bKey.count {
                        dropIndices.insert(j)
                        continue
                    }
                }

                // Exact same compact text at overlapping X/Y (e.g. overhanging drop-shadow "to" vs "to")
                if aKey == bKey {
                    let aWins = (a.bounds.width < b.bounds.width) || (a.bounds.width == b.bounds.width && i < j)
                    if aWins {
                        dropIndices.insert(j)
                    }
                    continue
                }

                // Narrower ghost selection whose text is a prefix/substring of the wider line at the same X span
                // (also handles slightly stuttered left-edge knockout ghosts like "en e" over "enforced")
                let aIsWider = a.bounds.width >= b.bounds.width * 1.15 && aKey.count > bKey.count
                if aIsWider && !bKey.isEmpty {
                    let nearLeftEdge = abs(b.bounds.minX - a.bounds.minX) <= 28.0
                    let nearRightEdge = abs(b.bounds.maxX - a.bounds.maxX) <= 28.0
                    let fullyInsideX = xInter >= bW * 0.70
                    let isShortLeftGhost = nearLeftEdge && fullyInsideX && b.bounds.width <= 24.0
                        && bKey.count <= 6 && aKey.hasPrefix(String(bKey.prefix(min(2, bKey.count))))
                    if (nearLeftEdge && aKey.hasPrefix(bKey))
                        || (nearRightEdge && aKey.hasSuffix(bKey))
                        || (fullyInsideX && aKey.contains(bKey))
                        || isShortLeftGhost {
                        dropIndices.insert(j)
                    }
                }
            }
        }

        if dropIndices.isEmpty { return result }
        return result.enumerated().compactMap { dropIndices.contains($0.offset) ? nil : $0.element }
    }

    private func isMarginFolioCandidate(_ line: PDFVisualLine, pageBounds: CGRect) -> Bool {
        // Large display numerals/headlines (e.g. a 128pt bottom-of-page TOC callout number) are never margin folios
        guard line.fontSize <= 14.0 && line.bounds.height <= 24.0 else { return false }
        let nearBottom = line.bounds.minY < pageBounds.minY + pageBounds.height * 0.095
        let nearTop = line.bounds.maxY > pageBounds.maxY - pageBounds.height * 0.085
        return nearBottom || nearTop
    }

    private func extractFolioNumber(from line: PDFVisualLine, maxPage: Int) -> Int? {
        let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let compactDigits = t.replacingOccurrences(of: " ", with: "")
        if compactDigits.allSatisfy(\.isNumber),
           compactDigits.count <= 3,
           let n = Int(compactDigits), n >= 1, n <= maxPage {
            return n
        }
        if let m = Self.regexGroups(in: t, pattern: #"^(\d{1,3})\s+[A-Za-z]{3,}"#),
           let n = Int(m[0]), n >= 1, n <= maxPage {
            return n
        }
        if let m = Self.regexGroups(in: t, pattern: #"[A-Za-z]{3,}.*\s+(\d{1,3})$"#),
           let n = Int(m[0]), n >= 1, n <= maxPage {
            return n
        }
        return nil
    }

    /// Scans page margins across the whole PDF to map printed page numbers directly to 0-based PDF page indices
    /// AND automatically learn recurring running headers/footers (e.g. "NATIONAL REVIEW / FEBRUARY 2027",
    /// "NATIONALREVIEW.COM", "Dispatches", "Culture & Critics") for any magazine.
    private func buildPrintedPageMap(_ pdf: PDFDocument) -> PrintedPageMap {
        let maxPlausible = pdf.pageCount + 25
        var observed: [(pdfIdx: Int, folio: Int)] = []
        var pagesWithFolio: Set<Int> = []
        var marginTextPageCounts: [String: Int] = [:]

        for p in 1..<pdf.pageCount {
            guard let page = pdf.page(at: p) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let lines = extractVisualLines(from: page)
            var candidates: [Int] = []
            var seenKeysOnPage: Set<String> = []
            for line in lines where isMarginFolioCandidate(line, pageBounds: bounds) {
                if let num = extractFolioNumber(from: line, maxPage: maxPlausible), abs(p - num) <= 20 {
                    candidates.append(num)
                }
                let mKey = Self.normalizedRunningMarginKey(line.text)
                if mKey.count >= 5 && mKey.count <= 70 && !seenKeysOnPage.contains(mKey) {
                    seenKeysOnPage.insert(mKey)
                    marginTextPageCounts[mKey, default: 0] += 1
                }
            }
            if let best = candidates.min(by: { abs(p - $0) < abs(p - $1) }) {
                observed.append((p, best))
                pagesWithFolio.insert(p)
            }
        }

        let learnedHeaders = Set(marginTextPageCounts.filter { $0.value >= 3 }.keys)

        var offsetVotes: [Int: Int] = [:]
        for (idx, item) in observed.enumerated() {
            let diff = item.pdfIdx - item.folio
            var weight = 1
            if idx > 0 && (observed[idx - 1].pdfIdx - observed[idx - 1].folio) == diff { weight += 2 }
            if idx + 1 < observed.count && (observed[idx + 1].pdfIdx - observed[idx + 1].folio) == diff { weight += 2 }
            offsetVotes[diff, default: 0] += weight
        }
        let consensus = offsetVotes.max(by: { $0.value < $1.value })?.key ?? 0
        var exactMap: [Int: Int] = [:]
        for item in observed {
            if abs((item.pdfIdx - item.folio) - consensus) <= 2, exactMap[item.folio] == nil {
                exactMap[item.folio] = item.pdfIdx
            }
        }
        return PrintedPageMap(
            consensusOffset: consensus,
            exactPrintedToPDF: exactMap,
            pagesWithFolio: pagesWithFolio,
            learnedRunningHeaders: learnedHeaders
        )
    }

    private func extractArticlesFromPrintedTOC(
        _ pdf: PDFDocument,
        pageMap initialPageMap: PrintedPageMap,
        magazineSlug: String
    ) async -> [ExtractedPDFPiece] {
        let maxPage = pdf.pageCount + 12
        let scanLimit = min(pdf.pageCount - 1, 14)
        guard scanLimit >= 1 else { return [] }

        struct PageTOCResult {
            var pageIndex: Int
            var hasHeader: Bool
            var entries: [TOCEntry]
            var score: Int
        }

        func scoreEntries(_ list: [TOCEntry]) -> Int {
            let uniquePages = Set(list.map(\.printedPage)).count
            let withAuthors = list.filter { !$0.author.isEmpty }.count
            return uniquePages * 10 + withAuthors * 3
        }

        var pageResults: [PageTOCResult] = []
        for pageIndex in 1...scanLimit {
            guard let page = pdf.page(at: pageIndex) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let lines = extractVisualLines(from: page)
            if pageIsContributorsOrLetters(lines, pageBounds: bounds) { continue }

            let hasHeader = pageHasContentsHeader(lines, pageBounds: bounds)
            let tabular = extractTabularTOC(from: lines, on: page, pageBounds: bounds, maxPage: maxPage)
            let cards = extractCardTOC(from: lines, pageBounds: bounds, maxPage: maxPage)

            let best = scoreEntries(cards) >= scoreEntries(tabular) ? cards : tabular
            let totalScore = scoreEntries(best) + (hasHeader ? 25 : 0)
            if best.count >= 3 || (hasHeader && best.count >= 2) {
                pageResults.append(
                    PageTOCResult(
                        pageIndex: pageIndex,
                        hasHeader: hasHeader,
                        entries: best,
                        score: totalScore
                    )
                )
            }
        }

        guard !pageResults.isEmpty else { return [] }

        // Select the strongest contiguous TOC spread (1 to 3 consecutive pages)
        var bestSpread: [PageTOCResult] = []
        var bestSpreadScore = -1
        for i in 0..<pageResults.count {
            var spread = [pageResults[i]]
            var j = i + 1
            while j < pageResults.count
                    && pageResults[j].pageIndex == spread.last!.pageIndex + 1
                    && spread.count < 3 {
                spread.append(pageResults[j])
                j += 1
            }
            let totalScore = spread.map(\.score).reduce(0, +)
            if totalScore > bestSpreadScore {
                bestSpreadScore = totalScore
                bestSpread = spread
            }
        }

        // Deduplicate by (printedPage, shortNormalizedTitle) while dropping non-article front-matter like "Contributors"
        var deduped: [TOCEntry] = []
        for pr in bestSpread {
            for e in pr.entries {
                let lowerTitle = e.title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if ["contributors", "masthead", "contents", "table of contents"].contains(lowerTitle) {
                    continue
                }
                let titlePrefix = String(Self.compactComparisonKey(e.title).prefix(18))
                if let existingIdx = deduped.firstIndex(where: {
                    $0.printedPage == e.printedPage
                        && (String(Self.compactComparisonKey($0.title).prefix(18)) == titlePrefix
                            || $0.title.lowercased().contains(lowerTitle)
                            || lowerTitle.contains($0.title.lowercased()))
                }) {
                    if deduped[existingIdx].author.isEmpty && !e.author.isEmpty {
                        deduped[existingIdx] = e
                    }
                } else {
                    deduped.append(e)
                }
            }
        }
        let sorted = deduped.sorted { a, b in
            if a.printedPage != b.printedPage { return a.printedPage < b.printedPage }
            return a.title < b.title
        }
        guard sorted.count >= 3 else { return [] }

        // Use margin-folio PrintedPageMap when available; fall back to title-keyword voting if a PDF lacks folios
        var pageMap = initialPageMap
        if pageMap.exactPrintedToPDF.count < 3 {
            var offsetVotes: [Int: Int] = [:]
            for entry in sorted {
                let keywords = entry.title
                    .components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { $0.count >= 4 }
                    .prefix(3)
                guard !keywords.isEmpty else { continue }
                let searchMin = max(1, entry.printedPage - 4)
                let searchMax = min(pdf.pageCount - 1, entry.printedPage + 4)
                guard searchMin <= searchMax else { continue }
                for pdfIdx in searchMin...searchMax {
                    guard let pageText = pdf.page(at: pdfIdx)?.string?.lowercased() else { continue }
                    let hits = keywords.filter { pageText.contains($0.lowercased()) }.count
                    if hits >= min(2, keywords.count) {
                        offsetVotes[pdfIdx - entry.printedPage, default: 0] += 1
                        break
                    }
                }
            }
            pageMap.consensusOffset = offsetVotes.max(by: { $0.value < $1.value })?.key ?? 0
        }

        // Slice each article cleanly. Inset poems only take 1 page and never truncate the surrounding long feature!
        var pieces: [ExtractedPDFPiece] = []
        for i in 0..<sorted.count {
            let entry = sorted[i]
            let startIdx = pageMap.pdfIndex(forPrintedPage: entry.printedPage, pageCount: pdf.pageCount)
            let endIdx: Int
            if entry.isInsetPoem {
                endIdx = startIdx
            } else if let nextNonPoem = sorted[(i + 1)...].first(where: { !$0.isInsetPoem && $0.printedPage > entry.printedPage }) {
                let nextStartIdx = pageMap.pdfIndex(forPrintedPage: nextNonPoem.printedPage, pageCount: pdf.pageCount)
                endIdx = max(startIdx, min(pdf.pageCount - 1, nextStartIdx - 1, startIdx + 28))
            } else {
                endIdx = max(startIdx, min(pdf.pageCount - 1, startIdx + 12))
            }

            let structured = await extractStructuredArticleText(
                in: pdf,
                fromPage: startIdx,
                throughPage: endIdx,
                pageMap: pageMap,
                magazineSlug: magazineSlug
            )
            // Keep articles & poems with meaningful readable text (skip single-panel comics / blank spreads)
            if PDFInlineFigureMarker.stripMarkers(from: structured).count >= 250 {
                pieces.append(
                    ExtractedPDFPiece(
                        title: entry.title,
                        author: entry.author,
                        startPage: entry.printedPage,
                        plainText: structured
                    )
                )
            }
        }
        return pieces
    }

    private func pageHasContentsHeader(_ lines: [PDFVisualLine], pageBounds: CGRect) -> Bool {
        for line in lines where line.bounds.midY > pageBounds.minY + pageBounds.height * 0.65 {
            let collapsed = Self.collapseSpacedLetters(line.text).lowercased()
            if collapsed.contains("contents") || collapsed.contains("in this issue") {
                return true
            }
        }
        return false
    }

    private func pageIsContributorsOrLetters(_ lines: [PDFVisualLine], pageBounds: CGRect) -> Bool {
        for line in lines where line.bounds.midY > pageBounds.minY + pageBounds.height * 0.80 && line.fontSize >= 16 {
            let lower = Self.collapseSpacedLetters(line.text).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if lower == "contributors" || lower == "letters" || lower == "masthead" || lower == "the mail" {
                return true
            }
        }
        return false
    }

    /// Splits lines into vertical columns separated by empty horizontal gutters (`>= 8pt`),
    /// ignoring full-width fine-print footers/mastheads so centered titles & inline numbers stay in their true column.
    private func clusterLinesIntoVerticalGutterColumns(_ lines: [PDFVisualLine], pageBounds: CGRect) -> [[PDFVisualLine]] {
        let nonFooter = lines.filter { l in
            !(l.bounds.width > pageBounds.width * 0.62 && l.fontSize <= 7.5)
        }
        guard !nonFooter.isEmpty else { return [] }

        // Group lines whose horizontal intervals [minX, maxX] overlap (with a small 2pt tolerance,
        // leaving any >= 8pt column gutter cleanly separated).
        struct XSpanGroup {
            var minX: CGFloat
            var maxX: CGFloat
            var lines: [PDFVisualLine]
        }

        let sorted = nonFooter.sorted { $0.bounds.minX < $1.bounds.minX }
        var groups: [XSpanGroup] = []
        for l in sorted {
            // Skip massive page-spanning headers like "CONTENTS" from bridging separate columns
            if l.bounds.width > pageBounds.width * 0.58 { continue }
            var mergedIdx: Int?
            for idx in groups.indices {
                let overlaps = l.bounds.minX <= groups[idx].maxX + 3.0 && l.bounds.maxX >= groups[idx].minX - 3.0
                if overlaps {
                    mergedIdx = idx
                    break
                }
            }
            if let idx = mergedIdx {
                groups[idx].minX = min(groups[idx].minX, l.bounds.minX)
                groups[idx].maxX = max(groups[idx].maxX, l.bounds.maxX)
                groups[idx].lines.append(l)
            } else {
                groups.append(XSpanGroup(minX: l.bounds.minX, maxX: l.bounds.maxX, lines: [l]))
            }
        }

        // Second merge pass in case a wide line bridged two earlier fragments inside the same column
        var consolidated: [XSpanGroup] = []
        for g in groups.sorted(by: { $0.minX < $1.minX }) {
            if let lastIdx = consolidated.indices.last,
               g.minX <= consolidated[lastIdx].maxX + 3.0 {
                consolidated[lastIdx].maxX = max(consolidated[lastIdx].maxX, g.maxX)
                consolidated[lastIdx].lines.append(contentsOf: g.lines)
            } else {
                consolidated.append(g)
            }
        }
        return consolidated.map(\.lines)
    }

    private static func leadingInlineTOCPage(in text: String, maxPage: Int) -> (page: Int, remainder: String)? {
        guard let m = regexGroups(in: text, pattern: #"^(\d{1,3})\s+([A-Za-z“"‘'].+)$"#),
              let p = Int(m[0]), p >= 2, p <= maxPage else {
            return nil
        }
        let rem = m[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let remLower = rem.lowercased()
        // Reject street addresses / years / metrics ("19 West 44th Street", "12 issues", "30 day")
        let blockedStarts = ["west ", "east ", "north ", "south ", "issues", "pp.", "percent", "million", "billion", "years", "months", "days", "day "]
        if blockedStarts.contains(where: { remLower.hasPrefix($0) }) { return nil }
        guard rem.count >= 2 && !isDateOrBoilerplateLine(rem) else { return nil }
        return (p, rem)
    }

    /// Extractor 1: Horizontal row / tabular / dot-leader TOCs (The New Yorker, NYRB, LRB, Paris Review, Economist, etc.).
    private func extractTabularTOC(from lines: [PDFVisualLine], on page: PDFPage, pageBounds: CGRect, maxPage: Int) -> [TOCEntry] {
        let bodyLines = lines.filter { !isMarginFolioCandidate($0, pageBounds: pageBounds) }
        guard !bodyLines.isEmpty else { return [] }

        // Guard: if this page has 2+ distinct vertical columns that EACH have >= 3 numbered TOC entries
        // (and no dot-leader table), it's a multi-column vertical TOC (like National Review)—never mash columns horizontally!
        let hasDotLeadersOnPage = bodyLines.contains {
            $0.text.contains(". . .") || $0.text.contains("...") || $0.text.contains("···")
        }
        if !hasDotLeadersOnPage {
            let gutterCols = clusterLinesIntoVerticalGutterColumns(bodyLines, pageBounds: pageBounds)
            let colsWithPageStarts = gutterCols.filter { col in
                let hits = col.filter {
                    (Int($0.text).map { $0 >= 2 && $0 <= maxPage } ?? false)
                        || (Self.leadingInlineTOCPage(in: $0.text, maxPage: maxPage) != nil)
                }.count
                return hits >= 3
            }.count
            if colsWithPageStarts >= 2 {
                return []
            }
        }

        // Isolate right-margin sidebar ads (e.g. a narrow ad column at x > 74% of page with no page numbers)
        let sidebarX = pageBounds.minX + pageBounds.width * 0.74
        let rightLines = bodyLines.filter { $0.bounds.minX >= sidebarX }
        let leftLines = bodyLines.filter { $0.bounds.minX < sidebarX }
        let rightHasPageNums = rightLines.contains { Int($0.text) != nil }
        let filteredLines: [PDFVisualLine]
        if !rightLines.isEmpty && leftLines.count >= 10 && !rightHasPageNums {
            let leftMaxX = leftLines.map(\.bounds.maxX).max() ?? 0
            let rightMinX = rightLines.map(\.bounds.minX).min() ?? pageBounds.maxX
            filteredLines = (rightMinX - leftMaxX > 25) ? leftLines : bodyLines
        } else {
            filteredLines = bodyLines
        }

        // Reconstruct visual horizontal rows by midY (recovers column alignment when PDFKit emits columns out of order)
        let sorted = filteredLines.sorted { a, b in
            if abs(a.bounds.midY - b.bounds.midY) > 4.5 { return a.bounds.midY > b.bounds.midY }
            return a.bounds.minX < b.bounds.minX
        }
        var rows: [[PDFVisualLine]] = []
        for line in sorted {
            if var last = rows.last, let first = last.first, abs(first.bounds.midY - line.bounds.midY) <= 4.5 {
                last.append(line)
                rows[rows.count - 1] = last
            } else {
                rows.append([line])
            }
        }

        // Pre-pass: if this page uses dot-leader 2-column rows (e.g. Author | Title), detect the consistent
        // title-column left X coordinate so even rows where iOS PDFKit merged Author+Title into one selection
        // can be split cleanly at that exact column boundary via `page.selection(for:)`.
        var observedTitleColXs: [CGFloat] = []
        for row in rows {
            let cells = row.sorted { $0.bounds.minX < $1.bounds.minX }
            guard cells.contains(where: { $0.text.contains(". . .") || $0.text.contains("...") || $0.text.contains("···") }) else { continue }
            let nonDot = cells.filter { c in
                Int(c.text) == nil
                    && !c.text.replacingOccurrences(of: #"[\.\·•…\s]"#, with: "", options: .regularExpression).isEmpty
                    && !(c.text.first?.isNumber == true && c.text.contains(". ."))
            }
            var groups: [[PDFVisualLine]] = []
            for c in nonDot {
                if var last = groups.last, let prev = last.last, (c.bounds.minX - prev.bounds.maxX) < 10.0 {
                    last.append(c)
                    groups[groups.count - 1] = last
                } else {
                    groups.append([c])
                }
            }
            if groups.count >= 2, let titleX = groups[1].first?.bounds.minX {
                observedTitleColXs.append(titleX)
            }
        }
        let consensusTitleColX: CGFloat? = {
            guard observedTitleColXs.count >= 3 else { return nil }
            let s = observedTitleColXs.sorted()
            return s[s.count / 2]
        }()

        var entries: [TOCEntry] = []
        var inPoemsSection = false

        for row in rows {
            let cells = row.sorted { $0.bounds.minX < $1.bounds.minX }
            let fullRowText = cells.map(\.text).joined(separator: " ")
            let upper = fullRowText.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)

            if upper.hasPrefix("ADVERTISEMENT")
                || upper.hasPrefix("DRAWINGS ")
                || upper == "COVER"
                || upper.hasPrefix("COVER ")
                || upper.contains(".COM/ONLINE") {
                break
            }
            if upper == "POEMS" || upper == "POETRY" {
                inPoemsSection = true
                continue
            } else if upper == fullRowText && upper.count >= 4 && upper.count <= 32
                        && upper.rangeOfCharacter(from: .decimalDigits) == nil {
                inPoemsSection = false
            }

            // Dot-leader multi-column row (e.g. NYRB: "6 . . . Susan Tallman   Where's Fido?")
            let hasDotLeader = cells.contains {
                $0.text.contains(". . .") || $0.text.contains("...") || $0.text.contains("···")
            }
            if hasDotLeader {
                var cleanedCells: [PDFVisualLine] = []
                var pageNum: Int?
                for c in cells {
                    let t = c.text
                    if pageNum == nil,
                       let m = Self.regexGroups(in: t, pattern: #"^(\d{1,3})\s*(?:[\.\·•…]\s*){2,}(.*)$"#),
                       let p = Int(m[0]), p >= 1, p <= maxPage {
                        pageNum = p
                        let rest = m[1].trimmingCharacters(in: .whitespacesAndNewlines)
                        if !rest.isEmpty {
                            var copy = c
                            copy.text = rest
                            cleanedCells.append(copy)
                        }
                        continue
                    }
                    if pageNum == nil, let p = Int(t), p >= 1, p <= maxPage {
                        pageNum = p
                        continue
                    }
                    let stripped = t.replacingOccurrences(of: #"[\.\·•…\s]"#, with: "", options: .regularExpression)
                    if stripped.isEmpty { continue }
                    cleanedCells.append(c)
                }

                if let p = pageNum, !cleanedCells.isEmpty {
                    var colGroups: [[PDFVisualLine]] = []
                    for c in cleanedCells {
                        if var last = colGroups.last, let prev = last.last, (c.bounds.minX - prev.bounds.maxX) < 10.0 {
                            last.append(c)
                            colGroups[colGroups.count - 1] = last
                        } else {
                            colGroups.append([c])
                        }
                    }
                    var colTexts = colGroups.map {
                        $0.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    }

                    // If iOS PDFKit merged Author + Title into a single selection across `consensusTitleColX`,
                    // split it cleanly using PDFKit's geometric `page.selection(for:)` rect!
                    if colTexts.count == 1, let splitX = consensusTitleColX {
                        let minX = cleanedCells.map(\.bounds.minX).min() ?? 0
                        let maxX = cleanedCells.map(\.bounds.maxX).max() ?? 0
                        let minY = cleanedCells.map(\.bounds.minY).min() ?? 0
                        let maxY = cleanedCells.map(\.bounds.maxY).max() ?? 0
                        if minX < splitX - 18 && maxX > splitX + 10 {
                            let leftRect = CGRect(x: minX - 1, y: minY - 1, width: max(1, (splitX - 5) - minX), height: (maxY - minY) + 2)
                            let rightRect = CGRect(x: splitX - 4, y: minY - 1, width: max(1, maxX - (splitX - 4) + 2), height: (maxY - minY) + 2)
                            let leftRaw = (page.selection(for: leftRect)?.string ?? "")
                                .replacingOccurrences(of: #"^\s*\d{1,3}\s*"#, with: "", options: .regularExpression)
                                .replacingOccurrences(of: #"[\.\·•…]{2,}"#, with: " ", options: .regularExpression)
                                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let rightRaw = (page.selection(for: rightRect)?.string ?? "")
                                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if !leftRaw.isEmpty && !rightRaw.isEmpty {
                                colTexts = [leftRaw, rightRaw]
                            }
                        }
                    }

                    if colTexts.count >= 2 && Self.looksLikePersonName(colTexts[0]) {
                        let author = colTexts[0]
                        let title = cleanTOCTitle(colTexts.dropFirst().joined(separator: " "))
                        if title.count >= 3 && !Self.isDateOrBoilerplateLine(title) {
                            let isPoem = inPoemsSection || title.lowercased() == "poem" || title.lowercased().hasPrefix("poem:")
                            entries.append(TOCEntry(printedPage: p, title: title, author: author, isInsetPoem: isPoem))
                            continue
                        }
                    } else if !colTexts.isEmpty {
                        let allText = cleanTOCTitle(colTexts.joined(separator: " "))
                        if allText.count >= 3 && !Self.isDateOrBoilerplateLine(allText) {
                            let isPoem = inPoemsSection || allText.lowercased() == "poem"
                            entries.append(TOCEntry(printedPage: p, title: allText, author: "", isInsetPoem: isPoem))
                            continue
                        }
                    }
                }
            }

            let rowStr = fullRowText
                .replacingOccurrences(of: #"(\s*[\.\·•…]){3,}"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Pattern A: "<Author> <pageNum> <Title>" (e.g. The New Yorker)
            if let m = Self.regexGroups(in: rowStr, pattern: #"^([A-Za-z][^\d]{2,48}?)\s+(\d{1,3})\s+(.+)$"#),
               let p = Int(m[1]), p >= 2, p <= maxPage {
                let rawAuthor = Self.stripLeadingSectionLabel(from: m[0].trimmingCharacters(in: .whitespacesAndNewlines))
                let rawTitle = m[2].trimmingCharacters(in: .whitespacesAndNewlines)
                if rawTitle.count >= 3
                    && !Self.isDateOrBoilerplateLine(rawAuthor)
                    && !Self.isDateOrBoilerplateLine(rawTitle)
                    && Self.looksLikePersonName(rawAuthor) {
                    entries.append(TOCEntry(printedPage: p, title: cleanTOCTitle(rawTitle), author: rawAuthor, isInsetPoem: inPoemsSection))
                    continue
                }
            }
            // Pattern B: "<pageNum> <Title>"
            if let m = Self.regexGroups(in: rowStr, pattern: #"^(\d{1,3})\s+(.+)$"#),
               let p = Int(m[0]), p >= 2, p <= maxPage {
                let rawTitle = m[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if rawTitle.count >= 3 && rawTitle.count <= 120 && !Self.isDateOrBoilerplateLine(rawTitle) {
                    entries.append(TOCEntry(printedPage: p, title: cleanTOCTitle(rawTitle), author: "", isInsetPoem: inPoemsSection))
                    continue
                }
            }
            // Pattern C: "<Title> <pageNum>"
            if let m = Self.regexGroups(in: rowStr, pattern: #"^([A-Za-z][^\d]{3,90}?)\s+(\d{1,3})$"#),
               let p = Int(m[1]), p >= 2, p <= maxPage {
                let rawTitle = m[0].trimmingCharacters(in: .whitespacesAndNewlines)
                if rawTitle.count >= 4 && !Self.isDateOrBoilerplateLine(rawTitle) {
                    entries.append(TOCEntry(printedPage: p, title: cleanTOCTitle(rawTitle), author: "", isInsetPoem: inPoemsSection))
                    continue
                }
            }
        }
        return entries
    }

    /// Extractor 2: Multi-column vertical card & horizontal callout TOCs (The Atlantic, National Review, Wired, NatGeo, etc.).
    /// Supports both standalone page-number headers (`31` above title) and inline leading page numbers
    /// (`12 SIZING UP THE 119TH CONGRESS`, `50 ATHWART  James Lileks`, `51 BEFORE THE GULAG`).
    private func extractCardTOC(from lines: [PDFVisualLine], pageBounds: CGRect, maxPage: Int) -> [TOCEntry] {
        let bodyLines = lines.filter {
            !isMarginFolioCandidate($0, pageBounds: pageBounds)
                && !($0.bounds.width > pageBounds.width * 0.62 && $0.fontSize <= 7.5)
        }
        guard !bodyLines.isEmpty else { return [] }

        // Drop composite duplicate bounding boxes where PDFKit merged a giant display page number with its neighboring title
        let cleanLines = bodyLines.filter { line in
            !(line.bounds.height > 60 && line.bounds.width > 160 && line.text.first?.isNumber == true)
        }

        // Cluster by true vertical X-gutters first; fall back to minX clustering when a page has wide overlapping banners
        let gutterColumns = clusterLinesIntoVerticalGutterColumns(cleanLines, pageBounds: pageBounds)
        let columns: [[PDFVisualLine]]
        if gutterColumns.count >= 2 {
            columns = gutterColumns
        } else {
            let sortedX = cleanLines.sorted { $0.bounds.minX < $1.bounds.minX }
            let colThreshold = max(32.0, pageBounds.width * 0.09)
            var fallbackCols: [[PDFVisualLine]] = []
            for line in sortedX {
                var placed = false
                for i in 0..<fallbackCols.count {
                    let colMinX = fallbackCols[i].map(\.bounds.minX).min() ?? 0
                    if abs(line.bounds.minX - colMinX) < colThreshold {
                        fallbackCols[i].append(line)
                        placed = true
                        break
                    }
                }
                if !placed { fallbackCols.append([line]) }
            }
            columns = fallbackCols
        }

        func splitCompactDeptTitleAndAuthor(_ raw: String) -> (title: String, author: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // Case 1: ALL-CAPS department title followed by Mixed-Case Author ("ATHWART  James Lileks", "THE LONG VIEW  Rob Long")
            if let m = Self.regexGroups(in: trimmed, pattern: #"^([A-Z0-9][A-Z0-9 &.’'-]{2,36}?)\s+([A-Z][a-z]+(?:\s+[A-Z]\.?)?(?:\s+[A-Z][a-zA-Z’'-]+){1,3})$"#),
               Self.looksLikePersonName(m[1]) {
                return (cleanTOCTitle(m[0]), m[1].trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return (cleanTOCTitle(trimmed), "")
        }

        func parseCardLines(_ cardLines: [PDFVisualLine], startedWithInlinePage: Bool = false) -> (title: String, author: String, isPoem: Bool)? {
            guard !cardLines.isEmpty else { return nil }
            var author = ""
            var isPoem = false
            var nonByline: [PDFVisualLine] = []

            for (idx, l) in cardLines.enumerated() {
                if let m = Self.regexGroups(
                    in: l.text,
                    pattern: #"^(a\s+poem\s+by|by|photographs?\s+by|reported\s+by|interview\s+by)\s+(.+)$"#,
                    caseInsensitive: true
                ) {
                    if m[0].lowercased().contains("poem") { isPoem = true }
                    if author.isEmpty { author = m[1].trimmingCharacters(in: .whitespacesAndNewlines) }
                    continue
                }
                // "<Reviewer> reviews <Book>" or "<Author> on <Topic>" (e.g. National Review Books, Arts & Manners)
                if idx >= 1, author.isEmpty,
                   let m = Self.regexGroups(in: l.text, pattern: #"^([A-Z][A-Za-z.\-’'\s]{3,40}?)\s+(?:reviews|on)\b"#),
                   Self.looksLikePersonName(m[0]) {
                    author = m[0].trimmingCharacters(in: .whitespacesAndNewlines)
                    continue
                }
                // Split across two lines: "<Author Name>" followed immediately by "reviews ..." / "on ..."
                if idx >= 1, idx + 1 < cardLines.count, author.isEmpty,
                   Self.looksLikePersonName(l.text) {
                    let nextLower = cardLines[idx + 1].text.lowercased()
                    if nextLower.hasPrefix("reviews ") || nextLower.hasPrefix("on ") {
                        author = l.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        continue
                    }
                }
                if Self.isDateOrBoilerplateLine(l.text) { continue }
                nonByline.append(l)
            }
            guard !nonByline.isEmpty else { return nil }

            let sizes = nonByline.map(\.fontSize).sorted()
            let medSize = sizes[sizes.count / 2]

            // Skip small ALL-CAPS department kickers ONLY when card did not start with an inline ALL-CAPS title
            let contentLines: [PDFVisualLine]
            if startedWithInlinePage {
                contentLines = nonByline
            } else {
                contentLines = nonByline.filter { l in
                    let hasLetters = l.text.unicodeScalars.contains { CharacterSet.letters.contains($0) }
                    let isSmallAllCaps = hasLetters
                        && l.text == l.text.uppercased()
                        && l.fontSize <= medSize * 0.82
                        && l.text.count <= 34
                    return !isSmallAllCaps
                }
            }
            guard !contentLines.isEmpty else { return nil }

            func isAllCapsLine(_ text: String) -> Bool {
                let hasLetters = text.unicodeScalars.contains { CharacterSet.letters.contains($0) }
                return hasLetters && text == text.uppercased()
            }

            var titleLines: [String] = []
            if startedWithInlinePage && isAllCapsLine(contentLines[0].text) {
                // Inline ALL-CAPS multi-line title (e.g. "SIZING UP THE" + "119TH CONGRESS", "HOW JAMES BROWN" + "MADE IT FUNKY")
                titleLines.append(contentLines[0].text)
                for l in contentLines.dropFirst() {
                    if isAllCapsLine(l.text) && titleLines.count < 3 {
                        titleLines.append(l.text)
                    } else {
                        break
                    }
                }
            } else if let firstBoldIdx = contentLines.firstIndex(where: { $0.isBold && !$0.isItalic }) {
                let boldSize = contentLines[firstBoldIdx].fontSize
                for l in contentLines[firstBoldIdx...] {
                    if l.isBold && !l.isItalic && abs(l.fontSize - boldSize) <= 1.5 {
                        titleLines.append(l.text)
                    } else {
                        break
                    }
                }
            } else {
                let first = contentLines[0]
                titleLines.append(first.text)
                for l in contentLines.dropFirst() {
                    if abs(l.fontSize - first.fontSize) <= 1.2
                        && l.isItalic == first.isItalic
                        && isAllCapsLine(l.text) == isAllCapsLine(first.text)
                        && titleLines.count < 3 {
                        titleLines.append(l.text)
                    } else {
                        break
                    }
                }
            }

            let joined = titleLines.reduce("") { acc, piece in
                let r = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !r.isEmpty else { return acc }
                if acc.isEmpty { return r }
                return acc.hasSuffix("-") ? (acc + r) : (acc + " " + r)
            }
            var finalTitle = cleanTOCTitle(joined)
            var finalAuthor = author
            if finalAuthor.isEmpty && startedWithInlinePage && titleLines.count == 1 {
                let split = splitCompactDeptTitleAndAuthor(joined)
                finalTitle = split.title
                finalAuthor = split.author
            }
            if finalTitle.lowercased() == "poetry" || finalTitle.lowercased() == "poem" {
                isPoem = true
            }
            guard finalTitle.count >= 3 && finalTitle.count <= 130 && !Self.isDateOrBoilerplateLine(finalTitle) else { return nil }
            return (finalTitle, finalAuthor, isPoem)
        }

        var entries: [TOCEntry] = []
        for rawCol in columns {
            // Merge same-Y horizontal fragments inside the SAME column (e.g. "11 THE LONG VIEW" + "Rob Long")
            let ySorted = rawCol.sorted { a, b in
                if abs(a.bounds.midY - b.bounds.midY) > 3.5 { return a.bounds.maxY > b.bounds.maxY }
                return a.bounds.minX < b.bounds.minX
            }
            var col: [PDFVisualLine] = []
            for item in ySorted {
                if var prev = col.last,
                   abs(prev.bounds.midY - item.bounds.midY) <= 3.5,
                   Int(prev.text) == nil, Int(item.text) == nil {
                    prev.text = prev.text + "  " + item.text
                    prev.bounds = prev.bounds.union(item.bounds)
                    col[col.count - 1] = prev
                } else {
                    col.append(item)
                }
            }

            var i = 0
            while i < col.count {
                let line = col[i]

                // Case A: Standalone page number above a card (e.g. The Atlantic, National Review FEATURES)
                if let pageNum = Int(line.text), pageNum >= 2, pageNum <= maxPage {
                    var cardLines: [PDFVisualLine] = []
                    var j = i + 1
                    var prevY = line.bounds.minY
                    while j < col.count {
                        let cand = col[j]
                        if Int(cand.text) != nil || Self.leadingInlineTOCPage(in: cand.text, maxPage: maxPage) != nil { break }
                        let vGap = prevY - cand.bounds.maxY
                        if vGap > 34.0 { break }
                        // Stop at a small section header sitting directly above the next page number
                        if (cand.isItalic && cand.fontSize <= 8.5 || (cand.text == cand.text.uppercased() && cand.text.count <= 32)),
                           j + 1 < col.count,
                           (Int(col[j + 1].text) != nil || Self.leadingInlineTOCPage(in: col[j + 1].text, maxPage: maxPage) != nil) {
                            break
                        }
                        cardLines.append(cand)
                        prevY = cand.bounds.minY
                        j += 1
                    }

                    if let parsed = parseCardLines(cardLines, startedWithInlinePage: false) {
                        entries.append(TOCEntry(printedPage: pageNum, title: parsed.title, author: parsed.author, isInsetPoem: parsed.isPoem))
                        i = j
                        continue
                    } else if line.fontSize >= 24.0 {
                        // Horizontal feature callout (e.g. large display page number to the left of title + byline)
                        let rightBand = cleanLines.filter { cand in
                            cand.bounds.minX > line.bounds.maxX + 8
                                && cand.bounds.minX < line.bounds.maxX + 260
                                && cand.bounds.midY <= line.bounds.maxY + 12
                                && cand.bounds.midY >= line.bounds.minY - 12
                                && Int(cand.text) == nil
                        }.sorted { $0.bounds.maxY > $1.bounds.maxY }
                        if let parsed = parseCardLines(rightBand, startedWithInlinePage: false) {
                            entries.append(TOCEntry(printedPage: pageNum, title: parsed.title, author: parsed.author, isInsetPoem: parsed.isPoem))
                        }
                    }
                } else if let inline = Self.leadingInlineTOCPage(in: line.text, maxPage: maxPage) {
                    // Case B: Inline leading page number ("12 SIZING UP THE", "50 ATHWART  James Lileks", "51 BEFORE THE GULAG")
                    var firstCopy = line
                    firstCopy.text = inline.remainder
                    var cardLines: [PDFVisualLine] = [firstCopy]
                    var j = i + 1
                    var prevY = line.bounds.minY
                    while j < col.count {
                        let cand = col[j]
                        if Int(cand.text) != nil || Self.leadingInlineTOCPage(in: cand.text, maxPage: maxPage) != nil { break }
                        let vGap = prevY - cand.bounds.maxY
                        if vGap > 18.0 { break }
                        // Stop at a standalone section kicker directly above the next page number ("ARTICLES", "DEPARTMENTS & COLUMNS")
                        let isAllCapsHeader = cand.text == cand.text.uppercased() && cand.text.count <= 32
                        if isAllCapsHeader, j + 1 < col.count,
                           (Int(col[j + 1].text) != nil || Self.leadingInlineTOCPage(in: col[j + 1].text, maxPage: maxPage) != nil) {
                            break
                        }
                        cardLines.append(cand)
                        prevY = cand.bounds.minY
                        j += 1
                    }

                    if cardLines.count == 1 {
                        let split = splitCompactDeptTitleAndAuthor(inline.remainder)
                        if split.title.count >= 3 && !Self.isDateOrBoilerplateLine(split.title) {
                            let isPoem = split.title.lowercased() == "poetry" || split.title.lowercased() == "poem"
                            entries.append(TOCEntry(printedPage: inline.page, title: split.title, author: split.author, isInsetPoem: isPoem))
                        }
                    } else if let parsed = parseCardLines(cardLines, startedWithInlinePage: true) {
                        entries.append(TOCEntry(printedPage: inline.page, title: parsed.title, author: parsed.author, isInsetPoem: parsed.isPoem))
                    }
                    i = j
                    continue
                }
                i += 1
            }
        }
        return entries
    }

    private static func regexGroups(in text: String, pattern: String, caseInsensitive: Bool = false) -> [String]? {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1 else {
            return nil
        }
        return (1..<match.numberOfRanges).compactMap { idx in
            guard let r = Range(match.range(at: idx), in: text) else { return nil }
            return String(text[r])
        }
    }

    private static func looksLikePersonName(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 4 && t.count <= 48 else { return false }
        if t.contains("?") || t.contains("!") || t.contains(":") || t.contains("“") || t.contains("\"") {
            return false
        }
        if t.rangeOfCharacter(from: .decimalDigits) != nil { return false }
        let words = t.split(separator: " ")
        guard words.count >= 2 && words.count <= 6 else { return false }
        let lowerAllowed: Set<String> = ["and", "de", "la", "le", "van", "von", "of", "the", "&"]
        return words.allSatisfy { w in
            guard let first = w.first else { return false }
            return first.isUppercase || lowerAllowed.contains(w.lowercased())
        }
    }

    private static func isDateOrBoilerplateLine(_ text: String) -> Bool {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.isEmpty { return true }
        let months = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
        if months.contains(where: { lower.hasPrefix($0 + " ") }) { return true }
        if lower.contains("volume ") || lower.contains("issue ") || lower.hasPrefix("vol.") { return true }
        if lower.hasPrefix("advertisement") || lower.hasPrefix("photograph by") || lower.hasPrefix("illustration by") { return true }
        if lower.contains(".com") || lower.contains(".org") || lower.contains("subscribe") { return true }
        return false
    }

    private static func stripLeadingSectionLabel(from raw: String) -> String {
        let words = raw.split(separator: " ")
        var startIdx = 0
        while startIdx < words.count {
            let w = String(words[startIdx])
            let hasLetter = w.unicodeScalars.contains { CharacterSet.letters.contains($0) }
            if hasLetter && w == w.uppercased() && w.count > 1 {
                startIdx += 1
            } else {
                break
            }
        }
        let remainder = words[startIdx...].joined(separator: " ")
        return remainder.isEmpty ? raw : remainder
    }

    private func cleanTOCTitle(_ raw: String) -> String {
        var t = raw
            .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Fix possessive apostrophe kerning in TOC titles too ("The Leopard ’s Long Shadow" -> "The Leopard’s Long Shadow")
        t = t.replacingOccurrences(
            of: #"([A-Za-z]{2,})\s+([’'](?:s|t|re|ll|ve|d|m))\b"#,
            with: "$1$2",
            options: .regularExpression
        )
        if t == t.uppercased() && t.count >= 4 {
            let minorWords: Set<String> = ["a", "an", "and", "as", "at", "but", "by", "for", "from", "in", "nor", "of", "on", "or", "the", "to", "with"]
            let acronyms: Set<String> = ["CEO", "US", "USA", "UK", "EU", "UN", "AI", "FBI", "CIA", "GOP", "NYC", "DC", "NYT", "NR", "NYRB", "TV", "II", "III", "IV"]
            let words = t.split(separator: " ").map(String.init)
            t = words.enumerated().map { idx, w in
                let core = w.trimmingCharacters(in: .punctuationCharacters)
                if acronyms.contains(core) { return w }
                // Ordinals like "119TH" -> "119th"
                if core.range(of: #"^\d+(?:ST|ND|RD|TH)$"#, options: .regularExpression) != nil {
                    return w.lowercased()
                }
                let lower = w.lowercased()
                if idx > 0 && idx < words.count - 1 && minorWords.contains(lower) {
                    return lower
                }
                return w.capitalized
            }.joined(separator: " ")
        }
        return t
    }

    private func isAdvertisementOrClassifiedsPage(_ page: PDFPage, pdfIndex: Int, pageMap: PrintedPageMap?) -> Bool {
        guard let raw = page.string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let lower = raw.lowercased()
        let compactStart = Self.compactComparisonKey(String(raw.prefix(120)))
        if compactStart.hasPrefix("advertisement")
            || compactStart.hasPrefix("theclassifieds")
            || compactStart.hasPrefix("classifieds") {
            return true
        }
        if (lower.contains("responsibly.") || lower.contains("desk diary") || lower.contains("every cover has a story"))
            && raw.count < 1200 {
            return true
        }
        let hasFolio = pageMap?.pagesWithFolio.contains(pdfIndex) ?? true
        if !hasFolio {
            // Full-page publisher book catalogs / product ads without editorial page folios
            if raw.range(of: #"\b97[89]\d{10}\b"#, options: .regularExpression) != nil {
                return true
            }
            if raw.count < 950 && (lower.contains(".com") || lower.contains(".org") || lower.contains("© ")) {
                return true
            }
        }
        return false
    }

    private func collectOutline(node: PDFOutline, pdf: PDFDocument, into items: inout [(title: String, pageIndex: Int)]) {
        if let label = node.label?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty,
           let page = node.destination?.page {
            let idx = pdf.index(for: page)
            if idx != NSNotFound {
                items.append((label, idx))
            }
        }
        for i in 0..<node.numberOfChildren {
            if let child = node.child(at: i) {
                collectOutline(node: child, pdf: pdf, into: &items)
            }
        }
    }

    // MARK: - Geometry-Aware PDF Column, Paragraph & Subsection Extractor

    private struct PDFVisualLine {
        var text: String
        var bounds: CGRect
        var fontSize: CGFloat
        var fontName: String = ""
        var isBold: Bool
        var isItalic: Bool
        var overprintCount: Int = 1
    }

    private struct PositionedParagraph {
        var text: String
        var anchorY: CGFloat
        var isHeading: Bool = false
    }

    /// Uses PDFKit's line geometry (`selectionsByLine`), `CGPDFPageLayoutScanner` image/box maps,
    /// and `PDFTextPolishService` (Tier 1 dictionary + Tier 2 surgical FoundationModels) to:
    /// 1. Deduplicate faux-bold/knockout overprints and strip learned running headers/footers & partial-page ads
    /// 2. Crop actual magazine photos/illustrations and match adjacent captions out of the body stream
    /// 3. Order multi-column text using X-interval clustering (keeping drop-cap wraps in their true column)
    /// 4. Re-attach split drop caps, stitch sentences across breaks, insert figures cleanly between paragraphs,
    ///    and polish typography/ligatures/pull-quotes.
    private func extractStructuredArticleText(
        in pdf: PDFDocument,
        fromPage start: Int,
        throughPage end: Int,
        pageMap: PrintedPageMap? = nil,
        magazineSlug: String = "magazine"
    ) async -> String {
        guard start <= end else { return "" }

        var pageLineSets: [(pageIndex: Int, page: PDFPage, pageBounds: CGRect, lines: [PDFVisualLine])] = []
        var fontSizeHistogram: [Int: Int] = [:]
        var fontFamilyHistogram: [String: Int] = [:]

        for p in start...end {
            guard let page = pdf.page(at: p) else { continue }
            if isAdvertisementOrClassifiedsPage(page, pdfIndex: p, pageMap: pageMap) {
                continue
            }

            let mediaBounds = page.bounds(for: .mediaBox)
            let extracted = extractVisualLines(from: page)
            var visualLines: [PDFVisualLine] = []

            for line in extracted {
                // Skip running headers, page folios, learned magazine headers/URLs, and isolated page numbers
                if isMarginFolio(line, pageBounds: mediaBounds, learnedHeaders: pageMap?.learnedRunningHeaders ?? []) {
                    continue
                }
                visualLines.append(line)

                // Accumulate character-weighted font size & family histograms
                if line.text.count >= 20 {
                    let bucket = Int((line.fontSize * 2.0).rounded())
                    fontSizeHistogram[bucket, default: 0] += line.text.count
                    let fam = PDFLayoutEngine.normalizedFontFamily(line.fontName)
                    if !fam.isEmpty {
                        fontFamilyHistogram[fam, default: 0] += line.text.count
                    }
                }
            }

            // Keep full-page editorial photo spreads (which have a printed page folio even if no body text!)
            // so their images stitch seamlessly with adjacent facing pages (e.g. Patrick Braxton p. 74-75).
            if !visualLines.isEmpty || (pageMap?.pagesWithFolio.contains(p) == true) {
                pageLineSets.append((p, page, mediaBounds, visualLines))
            }
        }

        guard !pageLineSets.isEmpty else { return "" }

        let modalBucket = fontSizeHistogram.max(by: { $0.value < $1.value })?.key ?? 20
        let bodyFontSize = CGFloat(modalBucket) / 2.0
        let dominantBodyFontFamily = fontFamilyHistogram.max(by: { $0.value < $1.value })?.key ?? ""

        var allParagraphs: [String] = []
        var allFigureCandidates: [PDFLayoutEngine.FigureCandidate] = []
        var pageParaMap: [Int: (startParaIdx: Int, entries: [(globalIndex: Int, anchorY: CGFloat, isHeading: Bool)])] = [:]

        for (pageIndex, page, pageBounds, rawLines) in pageLineSets {
            // 1. Scan CGPDF image XObjects, trim text-column overlap, and match full multi-line captions
            //    so captions NEVER splice mid-sentence.
            let descriptors = rawLines.enumerated().map { idx, l in
                PDFLayoutEngine.LineDescriptor(
                    index: idx,
                    text: l.text,
                    bounds: l.bounds,
                    fontSize: l.fontSize,
                    fontName: l.fontName,
                    isBold: l.isBold,
                    isItalic: l.isItalic
                )
            }
            let scanResult = PDFLayoutEngine.scanPageFigureCandidates(
                from: page,
                pageIndex: pageIndex,
                lines: descriptors,
                bodyFontSize: bodyFontSize,
                dominantBodyFontFamily: dominantBodyFontFamily,
                pageBounds: pageBounds
            )
            allFigureCandidates.append(contentsOf: scanResult.candidates)

            // Filter out lines consumed by matched figure captions
            let proseLines = rawLines.enumerated().compactMap { idx, l -> PDFVisualLine? in
                scanResult.consumedLineIndices.contains(idx) ? nil : l
            }

            let pageParagraphs = buildParagraphs(
                from: proseLines,
                page: page,
                pageBounds: pageBounds,
                bodyFontSize: bodyFontSize,
                dominantBodyFontFamily: dominantBodyFontFamily
            )

            let startParaIdx = allParagraphs.count
            var pageParaIndicesWithY: [(globalIndex: Int, anchorY: CGFloat, isHeading: Bool)] = []

            for (idx, para) in pageParagraphs.enumerated() {
                if idx == 0,
                   let prevLast = allParagraphs.last,
                   !PDFInlineFigureMarker.isFigureBlock(prevLast),
                   shouldStitchAcrossPageBreak(previous: prevLast, next: para.text) {
                    allParagraphs[allParagraphs.count - 1] = joinWrappedLines(prevLast, para.text)
                    pageParaIndicesWithY.append((allParagraphs.count - 1, para.anchorY, para.isHeading))
                } else {
                    allParagraphs.append(para.text)
                    pageParaIndicesWithY.append((allParagraphs.count - 1, para.anchorY, para.isHeading))
                }
            }
            pageParaMap[pageIndex] = (startParaIdx, pageParaIndicesWithY)
        }

        // 2. Materialize single-page figures AND stitch facing-page 2-page panoramic spreads into one image!
        let materializedFigures = PDFLayoutEngine.materializeFiguresWithSpreadStitching(
            from: allFigureCandidates,
            magazineSlug: magazineSlug
        )

        var pendingPageFigures: [(afterParagraphIndex: Int, figure: PDFLayoutEngine.ExtractedFigure)] = []
        for fig in materializedFigures {
            let mapped = pageParaMap[fig.pageIndex]
            let entries = mapped?.entries ?? []
            let startIdx = mapped?.startParaIdx ?? 0
            let insertAfter: Int
            if let closest = entries
                .filter({ !$0.isHeading })
                .min(by: { abs($0.anchorY - fig.anchorY) < abs($1.anchorY - fig.anchorY) }) {
                insertAfter = closest.globalIndex
            } else if let lastHead = entries.last {
                insertAfter = lastHead.globalIndex
            } else {
                insertAfter = max(0, startIdx - 1)
            }
            pendingPageFigures.append((insertAfter, fig))
        }

        // Insert cropped inline figures cleanly between paragraphs (descending index order preserves offsets)
        if !pendingPageFigures.isEmpty {
            let sortedInserts = pendingPageFigures.sorted { lhs, rhs in
                if lhs.afterParagraphIndex != rhs.afterParagraphIndex {
                    return lhs.afterParagraphIndex > rhs.afterParagraphIndex
                }
                return lhs.figure.anchorY < rhs.figure.anchorY
            }
            for item in sortedInserts {
                let marker = PDFInlineFigureMarker.encode(
                    url: item.figure.imageURLString,
                    caption: item.figure.caption
                )
                let targetIdx = min(allParagraphs.count, max(0, item.afterParagraphIndex + 1))
                allParagraphs.insert(marker, at: targetIdx)
            }
        }

        // Split inline department markers / sign-offs while preserving figure blocks untouched
        var splitBlocks: [String] = []
        for para in allParagraphs {
            if PDFInlineFigureMarker.isFigureBlock(para) {
                splitBlocks.append(para)
                continue
            }
            for piece in splitInlineSubsections(para) {
                let cleaned = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    splitBlocks.append(cleaned)
                }
            }
        }

        // Run Tier 1 (UITextChecker deterministic de-kerning/ligature/pull-quote cleanup)
        // + Tier 2 (surgical FoundationModels pass ONLY on flagged anomalies)
        let finalBlocks = await PDFTextPolishService.shared.polishArticleParagraphs(splitBlocks)
        return finalBlocks.joined(separator: "\n\n")
    }

    private func dominantFontMetrics(for selection: PDFSelection) -> (size: CGFloat, fontName: String, isBold: Bool, isItalic: Bool) {
        guard let attr = selection.attributedString, attr.length > 0 else {
            return (10.0, "", false, false)
        }
        var bestSize: CGFloat = 10.0
        var bestFontName = ""
        var bestBold = false
        var bestItalic = false
        var maxChars = 0

        attr.enumerateAttribute(.font, in: NSRange(location: 0, length: attr.length), options: []) { value, range, _ in
            guard let font = value as? UIFont, range.length > maxChars else { return }
            maxChars = range.length
            bestSize = font.pointSize
            bestFontName = font.fontName
            let traits = font.fontDescriptor.symbolicTraits
            let nameLower = font.fontName.lowercased()
            bestBold = traits.contains(.traitBold) || nameLower.contains("bold") || nameLower.contains("semibold") || nameLower.contains("black")
            bestItalic = traits.contains(.traitItalic) || nameLower.contains("italic") || nameLower.contains("oblique")
        }
        return (bestSize, bestFontName, bestBold, bestItalic)
    }

    private func isMarginFolio(_ line: PDFVisualLine, pageBounds: CGRect, learnedHeaders: Set<String> = []) -> Bool {
        let text = line.text
        let lower = text.lowercased()
        let marginKey = Self.normalizedRunningMarginKey(text)

        // Learned cross-page running headers/footers (works automatically for National Review, Economist, etc.)
        if !learnedHeaders.isEmpty && isMarginFolioCandidate(line, pageBounds: pageBounds) {
            if learnedHeaders.contains(marginKey) {
                return true
            }
        }

        // Explicit magazine folio lines anywhere on the page
        if text.range(
            of: #"^\d{0,3}\s*THE NEW YORKER,?\s+[A-Z]+\s+\d{1,2},?\s+\d{4}\s*\d{0,3}$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        let knownMastheads: Set<String> = [
            "the new yorker", "the atlantic", "the new york review",
            "the new york review of books", "new york review of books",
            "the paris review", "harper’s magazine", "harper's magazine",
            "national review", "nationalreview.com"
        ]
        if knownMastheads.contains(lower) {
            return true
        }
        // Running footer URLs/sponsor banners anywhere in margin bands
        if isMarginFolioCandidate(line, pageBounds: pageBounds) {
            let compactDigits = text.replacingOccurrences(of: " ", with: "")
            if compactDigits.allSatisfy(\.isNumber) || text.count <= 4 {
                return true
            }
            if lower.contains("new yorker")
                || lower.contains("atlantic")
                || lower.contains("new york review")
                || lower.contains("paris review")
                || lower.contains("national review")
                || lower.contains("nationalreview.com")
                || lower.contains("sponsored by ")
                || lower.hasPrefix("volume ") {
                return true
            }
            // Running margin date folio like "JANUARY 2027", "36 JANUARY 2027", "THE WEEK FEBRUARY 2027"
            // (Skip photo captions like "Patrick Braxton, October 2026" which have a comma after a person's name!)
            if text.count <= 44 && !text.contains(",") && text.range(
                of: #"(?:jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)[a-z.,/&\-\s\d]{0,16}\d{4}"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil {
                return true
            }
        }
        return false
    }

    private func buildParagraphs(
        from lines: [PDFVisualLine],
        page: PDFPage,
        pageBounds: CGRect,
        bodyFontSize: CGFloat,
        dominantBodyFontFamily: String = ""
    ) -> [PositionedParagraph] {
        // 1. Separate captions/credits, centered faux-bold pull-quotes, & top-of-page headlines from column body lines
        var topHeadlines: [PDFVisualLine] = []
        var columnCandidates: [PDFVisualLine] = []

        // First find the Y band of any big headline on the page so its kicker/deck/byline stay grouped at top
        let maxHeadlineSize = lines.map(\.fontSize).max() ?? bodyFontSize
        let headlineMinY = lines
            .filter { $0.fontSize >= max(bodyFontSize * 1.45, maxHeadlineSize * 0.65) && $0.bounds.midY > pageBounds.minY + pageBounds.height * 0.45 }
            .map(\.bounds.minY)
            .min()

        for line in lines {
            // Skip vertical/rotated margin illustration credits along the outer gutter (e.g. x=14..29, tall & narrow)
            if line.bounds.width < 24 && line.bounds.height > line.bounds.width * 2.5 {
                continue
            }

            // Skip standalone captions/credits (including non-italic art captions, "Above:", "Left:", "Opposite page:", etc.)
            let lineFamily = PDFLayoutEngine.normalizedFontFamily(line.fontName)
            if PDFLayoutEngine.looksLikeStandaloneCaptionOrCredit(
                line.text,
                fontSize: line.fontSize,
                bodyFontSize: bodyFontSize,
                isItalic: line.isItalic,
                fontFamily: lineFamily,
                bodyFontFamily: dominantBodyFontFamily
            ) {
                continue
            }

            // Skip short standalone italic photo captions (smaller than body font) so they don't interrupt sentences
            if line.isItalic && line.fontSize < bodyFontSize * 0.94 && line.text.count < 140 {
                continue
            }

            // Skip centered ALL-CAPS multi-overprint pull-quote lines embedded inside a column
            // (e.g. The Atlantic's 3x faux-bold pull-quote lines like "THERE EXISTED / FOR MANY / YEARS AN...")
            if line.overprintCount >= 2
                && line.text == line.text.uppercased()
                && line.text.count <= 26
                && abs(line.fontSize - bodyFontSize) <= 1.5
                && line.bounds.width < pageBounds.width * 0.22 {
                continue
            }

            let isWideHeadline = line.bounds.width > pageBounds.width * 0.42
                && line.fontSize > bodyFontSize * 1.18
                && line.bounds.midY > pageBounds.minY + pageBounds.height * 0.45

            // Keep kickers ("ANNALS OF COMMUNICATIONS", "GOINGS ON"), decks, and "BY ..." bylines
            // that sit near/above the main headline grouped at the top before Column 1 starts
            let nearTopHeadline: Bool = {
                guard let hMinY = headlineMinY else { return false }
                let inHeaderBand = line.bounds.minY >= hMinY - 75
                return inHeaderBand && (
                    isLikelyHeadingLine(line, bodyFontSize: bodyFontSize)
                    || line.fontSize > bodyFontSize * 1.08
                    || line.text.hasPrefix("BY ")
                )
            }()

            if isWideHeadline || nearTopHeadline {
                topHeadlines.append(line)
            } else {
                columnCandidates.append(line)
            }
        }

        // Sort top headlines top-to-bottom (higher maxY first in PDF coordinates)
        topHeadlines.sort { a, b in
            if abs(a.bounds.maxY - b.bounds.maxY) > 3.0 { return a.bounds.maxY > b.bounds.maxY }
            return a.bounds.minX < b.bounds.minX
        }

        // 2. Detect horizontal band splits on multi-subsection pages (e.g. Talk of the Town / Goings On)
        let bandSplitYs = detectHorizontalBandSplits(in: columnCandidates, pageBounds: pageBounds, bodyFontSize: bodyFontSize)

        var horizontalBands: [[PDFVisualLine]] = []
        if bandSplitYs.isEmpty {
            horizontalBands = [columnCandidates]
        } else {
            var upperBound = CGFloat.greatestFiniteMagnitude
            for splitY in bandSplitYs {
                let band = columnCandidates.filter { $0.bounds.midY < upperBound && $0.bounds.midY >= splitY }
                if !band.isEmpty { horizontalBands.append(band) }
                upperBound = splitY
            }
            let bottomBand = columnCandidates.filter { $0.bounds.midY < upperBound }
            if !bottomBand.isEmpty { horizontalBands.append(bottomBand) }
        }

        var paragraphs: [PositionedParagraph] = []

        // Emit wide top headlines first (grouping adjacent lines of the same font size into one heading)
        if !topHeadlines.isEmpty {
            var currentHeading = topHeadlines[0].text
            var prev = topHeadlines[0]
            for line in topHeadlines.dropFirst() {
                let vGap = prev.bounds.minY - line.bounds.maxY
                let sameStyle = abs(line.fontSize - prev.fontSize) < 1.5 && vGap < prev.bounds.height * 0.8
                if sameStyle {
                    currentHeading = joinWrappedLines(currentHeading, line.text)
                } else {
                    paragraphs.append(PositionedParagraph(text: currentHeading, anchorY: prev.bounds.midY, isHeading: true))
                    currentHeading = line.text
                }
                prev = line
            }
            paragraphs.append(PositionedParagraph(text: currentHeading, anchorY: prev.bounds.midY, isHeading: true))
        }

        // Process each horizontal band completely (Col 1 -> Col 2 -> Col 3) before moving to the next band below
        for bandLines in horizontalBands {
            let bandParas = extractColumnsInOrder(from: bandLines, page: page, pageBounds: pageBounds, bodyFontSize: bodyFontSize)
            paragraphs.append(contentsOf: bandParas)
        }

        return paragraphs
    }

    /// Detects horizontal page splits where a new subsection starts mid-page (a large vertical gap >= 22pt
    /// immediately above a subsection heading in the leftmost column, with body text continuing above that Y
    /// in columns to the right).
    private func detectHorizontalBandSplits(
        in lines: [PDFVisualLine],
        pageBounds: CGRect,
        bodyFontSize: CGFloat
    ) -> [CGFloat] {
        let leftColMaxX = pageBounds.minX + pageBounds.width * 0.40
        let leftLines = lines
            .filter { $0.bounds.minX < leftColMaxX }
            .sorted { $0.bounds.maxY > $1.bounds.maxY }

        guard leftLines.count >= 4 else { return [] }

        var splits: [CGFloat] = []
        for i in 1..<leftLines.count {
            let above = leftLines[i - 1]
            let curr = leftLines[i]
            let gap = above.bounds.minY - curr.bounds.maxY

            guard gap >= 22.0,
                  isLikelyHeadingLine(curr, bodyFontSize: bodyFontSize),
                  !curr.text.hasPrefix("BY ") else {
                continue
            }

            let splitY = curr.bounds.maxY + (gap * 0.5)
            let hasRightColumnAbove = lines.contains {
                $0.bounds.minX >= leftColMaxX && $0.bounds.midY > splitY
            }
            if hasRightColumnAbove {
                splits.append(splitY)
            }
        }
        return splits.sorted(by: >)
    }

    private func extractColumnsInOrder(
        from bandLines: [PDFVisualLine],
        page: PDFPage,
        pageBounds: CGRect,
        bodyFontSize: CGFloat
    ) -> [PositionedParagraph] {
        // Two-pass X-interval column clustering:
        // Pass 1 seeds true vertical columns from full-width body lines (so drop-cap-indented lines at the top of
        // a column like National Review p. 50 x=145..333 attach cleanly to the column x=64..333 instead of forming a fake column!).
        let columnGapThreshold = max(36.0, pageBounds.width * 0.12)
        struct ColumnBucket {
            var lines: [PDFVisualLine]
            var leftX: CGFloat
            var rightX: CGFloat
        }

        let seedCandidates = bandLines
            .filter { abs($0.fontSize - bodyFontSize) <= 1.8 && $0.text.count >= 24 }
            .sorted { $0.bounds.width > $1.bounds.width }

        var buckets: [ColumnBucket] = []
        var placedIndices: Set<Int> = []

        func horizontalOverlapRatio(_ a: CGRect, left: CGFloat, right: CGFloat) -> CGFloat {
            let inter = min(a.maxX, right) - max(a.minX, left)
            guard inter > 0 else { return 0 }
            return inter / max(1.0, a.width)
        }

        // Seed columns from widest body lines first (sorted left to right)
        for line in seedCandidates.sorted(by: { $0.bounds.minX < $1.bounds.minX }) {
            let matchIdx = buckets.indices.first { idx in
                let b = buckets[idx]
                let closeLeft = abs(line.bounds.minX - b.leftX) < columnGapThreshold
                let sameRightWrap = abs(line.bounds.maxX - b.rightX) <= 22.0
                    && horizontalOverlapRatio(line.bounds, left: b.leftX, right: b.rightX) >= 0.55
                return closeLeft || sameRightWrap
            }
            if let idx = matchIdx {
                buckets[idx].lines.append(line)
                buckets[idx].leftX = min(buckets[idx].leftX, line.bounds.minX)
                buckets[idx].rightX = max(buckets[idx].rightX, line.bounds.maxX)
            } else {
                buckets.append(ColumnBucket(lines: [line], leftX: line.bounds.minX, rightX: line.bounds.maxX))
            }
        }

        // Clear seed lines and re-assign ALL bandLines cleanly in a single pass against the seeded column X-spans
        for idx in buckets.indices { buckets[idx].lines.removeAll(keepingCapacity: true) }

        for (rawIdx, line) in bandLines.enumerated() {
            // Best matching column: highest X-interval overlap, or closest minX within columnGapThreshold
            var bestIdx: Int?
            var bestScore: CGFloat = 0
            for idx in buckets.indices {
                let b = buckets[idx]
                let ov = horizontalOverlapRatio(line.bounds, left: b.leftX, right: b.rightX)
                let sameRight = abs(line.bounds.maxX - b.rightX) <= 24.0
                let closeLeft = abs(line.bounds.minX - b.leftX) < columnGapThreshold
                if ov >= 0.45 || (sameRight && ov >= 0.30) || closeLeft {
                    let score = ov * 100.0 + (sameRight ? 25.0 : 0.0) - abs(line.bounds.minX - b.leftX) * 0.2
                    if score > bestScore {
                        bestScore = score
                        bestIdx = idx
                    }
                }
            }
            if let idx = bestIdx {
                buckets[idx].lines.append(line)
                placedIndices.insert(rawIdx)
            } else {
                buckets.append(ColumnBucket(lines: [line], leftX: line.bounds.minX, rightX: line.bounds.maxX))
                placedIndices.insert(rawIdx)
            }
        }

        var columns = buckets.filter { !$0.lines.isEmpty }.map(\.lines)
        columns.sort { ($0.map(\.bounds.minX).min() ?? 0) < ($1.map(\.bounds.minX).min() ?? 0) }

        var columnOutputParagraphs: [PositionedParagraph] = []
        for var col in columns {
            col.sort { a, b in
                if abs(a.bounds.maxY - b.bounds.maxY) > 2.5 {
                    return a.bounds.maxY > b.bounds.maxY
                }
                return a.bounds.minX < b.bounds.minX
            }

            // Merge distinct non-overlapping fragments on the exact same Y inside the same column (e.g. "to" + "go. He was...")
            // Require matching font family + close font size + tight gap so captions never glue onto adjacent body columns!
            var mergedCol: [PDFVisualLine] = []
            for item in col {
                if var prev = mergedCol.last,
                   abs(prev.bounds.midY - item.bounds.midY) <= 3.0,
                   abs(prev.fontSize - item.fontSize) <= 0.8,
                   PDFLayoutEngine.normalizedFontFamily(prev.fontName) == PDFLayoutEngine.normalizedFontFamily(item.fontName),
                   item.bounds.minX >= prev.bounds.maxX - 4.0,
                   (item.bounds.minX - prev.bounds.maxX) <= 14.0 {
                    prev.text = joinWrappedLines(prev.text, item.text)
                    prev.bounds = prev.bounds.union(item.bounds)
                    mergedCol[mergedCol.count - 1] = prev
                } else {
                    mergedCol.append(item)
                }
            }
            col = mergedCol

            // Re-attach split 1-letter drop caps ("O" + "n the eighth day..." -> "On the eighth day...")
            // AND detach drop caps glued onto subheads ("YBuilt for Trouble" + "ou may not..." -> "Built for Trouble" + "You may not...")
            col = reattachDropCaps(in: col, bodyFontSize: bodyFontSize)

            let bodyLinesInCol = col.filter { abs($0.fontSize - bodyFontSize) <= 1.8 && $0.text.count >= 18 }
            let sortedMinXs = bodyLinesInCol.map(\.bounds.minX).sorted()
            let sortedMaxXs = bodyLinesInCol.map(\.bounds.maxX).sorted()
            let colLeftX = sortedMinXs.isEmpty ? (col.map(\.bounds.minX).min() ?? 0) : sortedMinXs[sortedMinXs.count / 5]
            let colRightX = sortedMaxXs.isEmpty ? (col.map(\.bounds.maxX).max() ?? 0) : sortedMaxXs[(sortedMaxXs.count * 4) / 5]

            // Vector/graphic drop-cap recovery via offline Vision OCR + 32x32 glyph template matching:
            // When a magazine draws a giant vector outline drop cap ("F" in "Father’s Day") with no PDF text glyph,
            // the opening line is indented >= 22pt to the right of `colLeftX` and starts lowercase ("ather’s Day...").
            for idx in col.indices {
                let line = col[idx]
                guard abs(line.fontSize - bodyFontSize) <= 2.0,
                      line.bounds.minX - colLeftX >= 22.0,
                      let firstChar = line.text.first, firstChar.isLowercase else {
                    continue
                }
                let isParaOpening: Bool = {
                    if idx == 0 { return true }
                    let prev = col[idx - 1]
                    let vGap = prev.bounds.minY - line.bounds.maxY
                    return isLikelyHeadingLine(prev, bodyFontSize: bodyFontSize)
                        || endsLikeSentence(prev.text)
                        || vGap > max(8.0, line.bounds.height) * 0.85
                }()
                guard isParaOpening else { continue }

                // Find the first full-width (non-indented) line below this opening line so the drop-cap crop
                // stops cleanly ABOVE the body text beneath the drop cap!
                let stopAboveY: CGFloat? = col[(idx + 1)...]
                    .first(where: { ($0.bounds.minX - colLeftX) < 12.0 && $0.bounds.maxY < line.bounds.minY })?
                    .bounds.maxY

                // Restrict candidate letters to A-Z that form a valid English word with the decapitated stem
                let firstStem = String(line.text.prefix(while: { $0.isLetter }))
                let validCandidates: [Character] = firstStem.isEmpty ? [] : Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ").filter { ch in
                    PDFTextPolishService.shared.isValidEnglishWord(String(ch) + firstStem)
                }

                if let letter = PDFLayoutEngine.recognizeVectorDropCap(
                    on: page,
                    leftOf: line.bounds,
                    pageBounds: pageBounds,
                    stopAboveY: stopAboveY,
                    candidateLetters: validCandidates
                ) {
                    col[idx].text = String(letter) + line.text
                }
            }

            var colParagraphs: [PositionedParagraph] = []
            var currentPara = ""
            var currentParaStartY: CGFloat = 0
            var currentParaIsHeading = false
            var prevLine: PDFVisualLine?

            func flushPara() {
                let trimmed = currentPara.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !looksLikePartialPageAdBlock(trimmed) {
                    colParagraphs.append(
                        PositionedParagraph(
                            text: trimmed,
                            anchorY: currentParaStartY,
                            isHeading: currentParaIsHeading
                        )
                    )
                }
                currentPara = ""
                currentParaIsHeading = false
            }

            for line in col {
                let isHeading = isLikelyHeadingLine(line, bodyFontSize: bodyFontSize)
                let prevWasHeading = prevLine.map { isLikelyHeadingLine($0, bodyFontSize: bodyFontSize) } ?? false

                if let prev = prevLine {
                    let vGap = prev.bounds.minY - line.bounds.maxY
                    let lineH = max(8.0, min(prev.bounds.height, line.bounds.height))

                    let isSplitDeptPrefix = prev.text == prev.text.uppercased()
                        && prev.text.count <= 16
                        && !prev.text.contains("|")
                        && line.text.range(of: #"^[A-Z][A-Z0-9 &.’'-]{2,24}\s*\|"#, options: .regularExpression) != nil

                    if isSplitDeptPrefix {
                        currentPara = joinWrappedLines(currentPara, line.text)
                        prevLine = line
                        continue
                    }

                    let isIndentedStart = (line.bounds.minX - colLeftX) >= 5.5
                        && (line.bounds.minX - colLeftX) <= 38.0
                        && abs(line.fontSize - bodyFontSize) <= 1.6
                        && endsLikeSentence(prev.text)
                    let hasLargeVerticalGap = vGap > lineH * 0.85
                    let prevEndedShortSentence = (colRightX - prev.bounds.maxX) >= 16.0
                        && endsLikeSentence(prev.text)
                        && startsLikeNewSentence(line.text)
                    let prevEndedSubsection = prev.text.hasSuffix("♦")
                        || prev.text.range(of: #"—[A-Z][A-Za-z.\- ]{2,30}$"#, options: .regularExpression) != nil
                    let styleChanged = isHeading != prevWasHeading
                        || (abs(line.fontSize - prev.fontSize) >= 2.2)
                    let currIsDeptMarker = line.text.range(of: #"^[A-Z][A-Z0-9 &.’'-]{2,28}\s*\|"#, options: .regularExpression) != nil
                        || line.text.hasPrefix("BY ")

                    let continueSameHeading = isHeading && prevWasHeading
                        && abs(line.fontSize - prev.fontSize) < 1.5
                        && vGap < lineH * 0.75
                        && !line.text.hasPrefix("BY ")
                    let prevEndsWithHyphen = (prev.text.hasSuffix("-") || prev.text.hasSuffix("\u{2010}") || prev.text.hasSuffix("\u{2011}"))
                        && line.text.first?.isLowercase == true

                    if !continueSameHeading && !prevEndsWithHyphen && (
                        isIndentedStart
                        || hasLargeVerticalGap
                        || prevEndedShortSentence
                        || prevEndedSubsection
                        || styleChanged
                        || currIsDeptMarker
                    ) {
                        flushPara()
                    }
                }

                if currentPara.isEmpty {
                    currentPara = line.text
                    currentParaStartY = line.bounds.midY
                    currentParaIsHeading = isHeading
                } else {
                    currentPara = joinWrappedLines(currentPara, line.text)
                }
                prevLine = line
            }
            flushPara()

            for (cIdx, p) in colParagraphs.enumerated() {
                if cIdx == 0,
                   let prevLast = columnOutputParagraphs.last,
                   shouldStitchAcrossPageBreak(previous: prevLast.text, next: p.text) {
                    columnOutputParagraphs[columnOutputParagraphs.count - 1].text = joinWrappedLines(prevLast.text, p.text)
                } else {
                    columnOutputParagraphs.append(p)
                }
            }
        }

        return columnOutputParagraphs
    }

    /// Re-attaches standalone 1-letter drop caps ("O" + "n the eighth day...") and detaches
    /// drop caps merged with subheads ("YBuilt for Trouble" + "ou may not...").
    private func reattachDropCaps(in col: [PDFVisualLine], bodyFontSize: CGFloat) -> [PDFVisualLine] {
        guard col.count >= 2 else { return col }
        var lines = col
        var i = 0
        while i < lines.count - 1 {
            let curr = lines[i]
            let next = lines[i + 1]
            let nextStartsLower = next.text.first?.isLowercase == true

            // Case 1: Standalone single uppercase letter drop cap ("O" -> "n the eighth day...")
            if curr.text.count == 1,
               let ch = curr.text.first, ch.isUppercase,
               nextStartsLower,
               abs(next.fontSize - bodyFontSize) <= 2.0 {
                lines[i + 1].text = String(ch) + next.text
                lines.remove(at: i)
                continue
            }

            // Case 2: Tall drop-cap box merged by PDFKit with subhead ("YBuilt for Trouble" -> "ou may not believe...")
            if nextStartsLower,
               curr.bounds.height > 48.0,
               curr.text.count >= 4,
               let first = curr.text.first, first.isUppercase,
               let second = curr.text.dropFirst().first, second.isUppercase,
               let third = curr.text.dropFirst(2).first, third.isLowercase {
                lines[i].text = String(curr.text.dropFirst())
                lines[i + 1].text = String(first) + next.text
            }
            i += 1
        }
        return lines
    }

    /// Filters isolated partial-page publisher ads / classifieds blocks on shared editorial pages
    /// (e.g. NYRB half-page book catalog blurbs containing ISBNs, URLs + phone numbers, or classifieds notices).
    private func looksLikePartialPageAdBlock(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("to place an ad") || lower.contains("the classifieds") { return true }
        if lower.range(of: #"\b97[89][-\d]{10,14}\b"#, options: .regularExpression) != nil { return true }
        if lower.contains("author’s website:") || lower.contains("author's website:") { return true }
        if lower.contains("available on amazon") && text.count < 450 { return true }
        if text.count < 260,
           lower.range(of: #"\b\d{3}[-.]\d{3}[-.]\d{4}\b"#, options: .regularExpression) != nil,
           (lower.contains(".com") || lower.contains(".org") || lower.contains(".edu") || lower.contains("@")) {
            return true
        }
        if text.count < 200,
           (lower.contains("for more information on this unique program")
            || lower.contains("copyright © ")
            || lower.contains("all rights reserved. nothing in this publication")
            || lower.contains("the cover date of the next issue")) {
            return true
        }
        return false
    }

    private func isLikelyHeadingLine(_ line: PDFVisualLine, bodyFontSize: CGFloat) -> Bool {
        if line.fontSize >= bodyFontSize * 1.18 { return true }
        let t = line.text
        if t.hasPrefix("BY ") && t.count <= 48 { return true }
        let hasLetter = t.unicodeScalars.contains { CharacterSet.letters.contains($0) }
        if hasLetter && t == t.uppercased() && t.count >= 3 && t.count <= 55 && !t.contains("|") {
            return true
        }
        return false
    }

    private func endsLikeSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespaces).last else { return false }
        return [".", "?", "!", "”", "\"", "’", "♦"].contains(last)
    }

    private func startsLikeNewSentence(_ text: String) -> Bool {
        guard let first = text.trimmingCharacters(in: .whitespaces).first else { return false }
        return first.isUppercase || first == "“" || first == "\"" || first == "‘"
    }

    private func shouldStitchAcrossPageBreak(previous: String, next: String) -> Bool {
        guard previous.count >= 25, next.count >= 12 else { return false }
        if previous == previous.uppercased() || next == next.uppercased() { return false }
        // Don't stitch if previous clearly finished a sentence or author signoff
        if previous.hasSuffix("♦") { return false }
        if previous.range(of: #"—[A-Z][A-Za-z.\- ]{2,30}$"#, options: .regularExpression) != nil { return false }
        // Stitch if previous ends mid-word (hyphen), OR ends mid-sentence (comma/no terminal punctuation)
        // and next starts lowercase or with a mid-sentence quote continuation like “and ...
        if previous.hasSuffix("-") { return true }
        if !endsLikeSentence(previous) {
            let trimmedNext = next.trimmingCharacters(in: .whitespaces)
            if let first = trimmedNext.first, first.isLowercase {
                return true
            }
            if trimmedNext.hasPrefix("“") || trimmedNext.hasPrefix("\"") {
                let afterQuote = trimmedNext.dropFirst()
                if let second = afterQuote.first, second.isLowercase {
                    return true
                }
            }
        }
        return false
    }

    private func joinWrappedLines(_ left: String, _ right: String) -> String {
        let l = left.trimmingCharacters(in: .whitespaces)
        var r = right.trimmingCharacters(in: .whitespaces)
        guard !l.isEmpty else { return r }
        guard !r.isEmpty else { return l }

        // Deduplicate single overlapping punctuation/letter at the seam of a PDFKit multi-line split
        // (e.g. National Review p. 50 "...true:" + ": Architects..." or "...dedicated to" + "o Ulysses...")
        if let lLast = l.last, let rFirst = r.first, lLast == rFirst {
            if [":", ";", ","].contains(lLast) {
                r = String(r.dropFirst()).trimmingCharacters(in: .whitespaces)
            } else if lLast.isLowercase, r.dropFirst().first == " " {
                r = String(r.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
        }
        guard !r.isEmpty else { return l }

        // Handle ASCII & Unicode hyphenated word wraps ("-", "‐", "‑") across PDF column lines
        let endsWithHyphen = l.hasSuffix("-") || l.hasSuffix("\u{2010}") || l.hasSuffix("\u{2011}")
        if endsWithHyphen, let firstScalar = r.unicodeScalars.first, CharacterSet.lowercaseLetters.contains(firstScalar) {
            let prefixWord = l.dropLast().split(separator: " ").last.map { String($0).lowercased() } ?? ""
            let suffixWord = r.split(separator: " ").first.map { String($0).trimmingCharacters(in: .punctuationCharacters).lowercased() } ?? ""
            let joinedCandidate = prefixWord + suffixWord
            let keepHyphenPrefixes: Set<String> = [
                "self", "non", "anti", "co", "ex", "mid", "all", "well", "high", "low",
                "full", "half", "long", "short", "white", "black", "blue", "red", "camo",
                "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
                "cross", "bog", "lower", "upper", "twelve", "eight", "ten", "dorm"
            ]
            // Only keep the hyphen if the prefix is a compound prefix AND the joined word isn't a real single word (e.g. "Mid-dle" -> "Middle")
            if keepHyphenPrefixes.contains(prefixWord) && !PDFTextPolishService.shared.isValidEnglishWord(joinedCandidate) {
                return String(l.dropLast()) + "-" + r
            }
            return String(l.dropLast()) + r
        }
        return l + " " + r
    }

    private func splitInlineSubsections(_ paragraph: String) -> [String] {
        // Split inline "—Author Name" signoffs followed by another subsection (common in Goings On / Talk of the Town)
        var text = paragraph.replacingOccurrences(
            of: #"(—[A-Z][a-z]+(?:\s+[A-Z]\.?)?\s+[A-Z][a-z]+)\s+([A-Z])"#,
            with: "$1\n\n$2",
            options: .regularExpression
        )
        // Split inline "DEPARTMENT | " starts (e.g. "TELEVISION | ", "OFF BROADWAY | ", "MOVIES | ")
        text = text.replacingOccurrences(
            of: #"\s+([A-Z][A-Z0-9 &.’'-]{2,24}\s*\|)"#,
            with: "\n\n$1",
            options: .regularExpression
        )
        // Split dinkus "♦" section dividers
        text = text.replacingOccurrences(of: " ♦ ", with: "\n\n♦\n\n")
        return text.components(separatedBy: "\n\n")
    }

    /// Cleans hyphenated line breaks and single-column PDF newlines into flowing editorial paragraphs.
    private func cleanPDFText(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        // Rejoin words broken across PDF column lines with a trailing hyphen
        text = text.replacingOccurrences(of: #"([A-Za-z])-\n([a-z])"#, with: "$1$2", options: .regularExpression)

        let rawBlocks = text.components(separatedBy: "\n\n")
        var paragraphs: [String] = []
        for block in rawBlocks {
            let lines = block
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            let joined = lines.joined(separator: " ")
                .replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            if joined.count >= 4 {
                paragraphs.append(joined)
            }
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private func saveCoverImage(from pdf: PDFDocument, magazineName: String) -> URL? {
        let candidateIndices = pdf.pageCount > 1 ? [0, 1] : [0]
        var bestImage: UIImage?

        for pageIdx in candidateIndices {
            guard let page = pdf.page(at: pageIdx) else { continue }
            if let rendered = renderPDFPageCover(page), !isMostlyBlankWhite(rendered) {
                bestImage = rendered
                break
            } else if bestImage == nil, let rendered = renderPDFPageCover(page) {
                bestImage = rendered
            }
        }

        guard let coverImage = bestImage,
              let jpegData = coverImage.jpegData(compressionQuality: 0.88) else {
            return nil
        }

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard let coversDir = docs?.appendingPathComponent("Covers", isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)

        let slug = magazineName.lowercased().replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
        let fileURL = coversDir.appendingPathComponent("sfpl-\(slug)-\(Int(Date().timeIntervalSince1970)).jpg")
        do {
            try jpegData.write(to: fileURL)
            return fileURL
        } catch {
            return nil
        }
    }

    /// Renders a PDF page onto an opaque white canvas preserving exact aspect ratio so magazines with
    /// transparent backgrounds or unusual crop boxes always produce a crisp cover JPEG.
    private func renderPDFPageCover(_ page: PDFPage) -> UIImage? {
        let cropBox = page.bounds(for: .cropBox)
        let mediaBox = page.bounds(for: .mediaBox)
        let box = (cropBox.width > 50 && cropBox.height > 50) ? cropBox : mediaBox
        guard box.width > 0, box.height > 0 else { return nil }

        let targetWidth: CGFloat = 600
        let scale = targetWidth / box.width
        let targetSize = CGSize(width: targetWidth, height: max(200, min(1100, (box.height * scale).rounded())))

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))

            let cgCtx = ctx.cgContext
            cgCtx.saveGState()
            cgCtx.translateBy(x: 0, y: targetSize.height)
            cgCtx.scaleBy(x: targetSize.width / box.width, y: -(targetSize.height / box.height))
            cgCtx.translateBy(x: -box.origin.x, y: -box.origin.y)
            page.draw(with: (cropBox.width > 50 && cropBox.height > 50) ? .cropBox : .mediaBox, to: cgCtx)
            cgCtx.restoreGState()
        }
    }

    private func isMostlyBlankWhite(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return true }
        let w = 24, h = 32
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var nonWhite = 0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if pixels[i] < 240 || pixels[i + 1] < 240 || pixels[i + 2] < 240 {
                nonWhite += 1
            }
        }
        return Double(nonWhite) / Double(w * h) < 0.015
    }

    private static func canonicalPubComparisonKey(_ name: String) -> String {
        var s = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("the ") { s = String(s.dropFirst(4)) }
        s = s.replacingOccurrences(of: "new york review of books", with: "ny review of books")
        s = s.replacingOccurrences(of: "nyrb", with: "ny review of books")
        s = s.replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespaces)
    }

    private func normalizeMagazineName(_ raw: String, fallbackHeading: String) -> String {
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let genericInputs: Set<String> = ["", "flipster", "ebsco", "ebscohost", "viewer", "document", "print", "pdf", "untitled"]
        // Always prioritize the explicit magazine name the user requested; only fall back to scraped
        // page headings when `raw` is empty or generic (so another magazine in Flipster chrome never hijacks it).
        let primary = genericInputs.contains(trimmedRaw.lowercased()) ? fallbackHeading : trimmedRaw
        let lower = primary.lowercased()

        if lower.contains("new york review") || lower.contains("ny review") || lower == "nyrb" {
            return "NY Review of Books"
        }
        if lower.contains("new yorker") { return "The New Yorker" }
        if lower.contains("paris review") { return "The Paris Review" }
        if lower.contains("london review") || lower == "lrb" { return "London Review of Books" }
        if lower.contains("bookforum") { return "Bookforum" }
        if lower.contains("atlantic") { return "The Atlantic" }
        if lower.contains("economist") { return "The Economist" }
        if lower.contains("national geographic") { return "National Geographic" }
        if lower.contains("harper's") || lower.contains("harpers") { return "Harper’s Magazine" }

        let chosen = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        if chosen.isEmpty { return "Magazine" }
        // Nicely title-case all-lowercase user input like "new york review of books"
        if chosen == chosen.lowercased() {
            return chosen.capitalized
        }
        return chosen
    }

    /// Extracts a magazine issue date from a Flipster heading or printed text.
    /// Handles weekly dates (`Dec 28, 2026`, `28 Dec 2026`), double issues (`Dec 21 & 28, 2026`,
    /// `January/February 2027`), monthly dates (`January 2027`), and seasonal quarterlies (`Spring 2027`).
    private func extractIssueDateLabel(fromHeading text: String) -> String? {
        let monthToken = #"(?:Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|Jul(?:y)?|Aug(?:ust)?|Sep(?:t(?:ember)?)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?)\.?"#
        let patterns: [String] = [
            // Double issue day range: "Dec 21 & 28, 2026" or "Dec 21–28, 2026"
            #"\b\#(monthToken)\s+\d{1,2}\s*(?:&|and|[-–/])\s*\d{1,2},?\s+\d{4}\b"#,
            // Full US date: "Dec 28, 2026" or "December 28, 2026"
            #"\b\#(monthToken)\s+\d{1,2},?\s+\d{4}\b"#,
            // Day-first date: "28 December 2026"
            #"\b\d{1,2}\s+\#(monthToken),?\s+\d{4}\b"#,
            // Bimonthly range: "January/February 2027" or "Jan–Feb 2027"
            #"\b\#(monthToken)\s*[/–\-&]\s*\#(monthToken)\s+\d{4}\b"#,
            // Monthly issue: "January 2027" or "Mar. 2027"
            #"\b\#(monthToken)\s+\d{4}\b"#,
            // Seasonal quarterly: "Spring 2027", "Winter 2026/2027"
            #"\b(?:Spring|Summer|Fall|Autumn|Winter)\s+\d{4}(?:\s*[/\-]\s*\d{2,4})?\b"#
        ]

        for pattern in patterns {
            if let range = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                let rawMatch = String(text[range])
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return Self.normalizeIssueDateLabel(rawMatch)
            }
        }
        return nil
    }

    /// Canonicalizes extracted issue date labels so live Flipster headings ("Dec 28, 2026", "Jan 2027", "Jan 14, 2027")
    /// and printed PDF covers ("DEC. 28, 2026", "JANUARY 2027", "January 14, 2027") always produce the exact same
    /// clean display title and `issueKey` (preventing duplicate issues on re-pull or cached PDF re-parse).
    private static func normalizeIssueDateLabel(_ raw: String) -> String {
        let monthShort: [String: String] = [
            "jan": "Jan", "january": "Jan",
            "feb": "Feb", "february": "Feb",
            "mar": "Mar", "march": "Mar",
            "apr": "Apr", "april": "Apr",
            "may": "May",
            "jun": "Jun", "june": "Jun",
            "jul": "Jul", "july": "Jul",
            "aug": "Aug", "august": "Aug",
            "sep": "Sep", "sept": "Sep", "september": "Sep",
            "oct": "Oct", "october": "Oct",
            "nov": "Nov", "november": "Nov",
            "dec": "Dec", "december": "Dec"
        ]
        let monthFull: [String: String] = [
            "jan": "January", "january": "January",
            "feb": "February", "february": "February",
            "mar": "March", "march": "March",
            "apr": "April", "april": "April",
            "may": "May",
            "jun": "June", "june": "June",
            "jul": "July", "july": "July",
            "aug": "August", "august": "August",
            "sep": "September", "sept": "September", "september": "September",
            "oct": "October", "october": "October",
            "nov": "November", "november": "November",
            "dec": "December", "december": "December"
        ]

        let cleaned = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Double-issue day range: "Dec 21 & 28, 2026"
        if let m = regexGroups(in: cleaned, pattern: #"^([A-Za-z]+)\.?\s+(\d{1,2})\s*(?:&|and|[-–/])\s*(\d{1,2}),?\s+(\d{4})$"#, caseInsensitive: true),
           let mon = monthShort[m[0].lowercased()] {
            return "\(mon) \(m[1]) & \(m[2]), \(m[3])"
        }
        // 2. Full US date: "DEC. 28, 2026" / "January 14, 2027" -> "Dec 28, 2026" / "Jan 14, 2027"
        if let m = regexGroups(in: cleaned, pattern: #"^([A-Za-z]+)\.?\s+(\d{1,2}),?\s+(\d{4})$"#, caseInsensitive: true),
           let mon = monthShort[m[0].lowercased()] {
            return "\(mon) \(m[1]), \(m[2])"
        }
        // 3. Day-first date: "28 December 2026" -> "Dec 28, 2026"
        if let m = regexGroups(in: cleaned, pattern: #"^(\d{1,2})\s+([A-Za-z]+)\.?,?\s+(\d{4})$"#, caseInsensitive: true),
           let mon = monthShort[m[1].lowercased()] {
            return "\(mon) \(m[0]), \(m[2])"
        }
        // 4. Bimonthly range: "JANUARY/FEBRUARY 2027" -> "Jan/Feb 2027"
        if let m = regexGroups(in: cleaned, pattern: #"^([A-Za-z]+)\.?\s*[/–\-&]\s*([A-Za-z]+)\.?\s+(\d{4})$"#, caseInsensitive: true),
           let mon1 = monthShort[m[0].lowercased()],
           let mon2 = monthShort[m[1].lowercased()] {
            return "\(mon1)/\(mon2) \(m[2])"
        }
        // 5. Monthly issue: "Jan 2027" / "JANUARY 2027" -> "January 2027"
        if let m = regexGroups(in: cleaned, pattern: #"^([A-Za-z]+)\.?\s+(\d{4})$"#, caseInsensitive: true),
           let mon = monthFull[m[0].lowercased()] {
            return "\(mon) \(m[1])"
        }
        // 6. Seasonal quarterly: "SPRING 2027" -> "Spring 2027"
        return cleaned.capitalized
    }

    private func extractIssueDateLabel(from heading: String, pdf: PDFDocument) -> String {
        // 1. Check Flipster issue heading (e.g. "New Yorker, Dec 28, 2026, Issue 41 Volume 102" or "The Atlantic, Jan/Feb 2027")
        if let label = extractIssueDateLabel(fromHeading: heading) {
            return label
        }
        // 2. Scan first 4 PDF pages for printed issue date (cover, masthead, or TOC)
        let scanPages = min(pdf.pageCount, 4)
        for idx in 0..<scanPages {
            if let text = pdf.page(at: idx)?.string,
               let label = extractIssueDateLabel(fromHeading: text) {
                return label
            }
        }
        // 3. Check PDF document title metadata (skipping generic EBSCO/Flipster filenames)
        if let titleAttr = pdf.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String {
            let trimmed = titleAttr.trimmingCharacters(in: .whitespacesAndNewlines)
            if let label = extractIssueDateLabel(fromHeading: trimmed) {
                return label
            }
            let genericTitles: Set<String> = ["print", "document", "flipster", "ebsco", "untitled", "magazine"]
            if !trimmed.isEmpty && !genericTitles.contains(trimmed.lowercased()) {
                return trimmed
            }
        }
        return DateFormatters.monthYear.string(from: Date()) + " Issue"
    }

    // MARK: - Headless WKWebView Setup & Automation JS

    private func makeHeadlessWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let userContent = WKUserContentController()
        userContent.add(self, name: "flipsterPDF")
        userContent.addUserScript(
            WKUserScript(source: Self.pdfCaptureStartJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )
        config.userContentController = userContent

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.isUserInteractionEnabled = false
        wv.isAccessibilityElement = false
        wv.accessibilityElementsHidden = true
        wv.alpha = 0.01
        wv.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

        // Attach behind the root view so iOS WebKit does not throttle JS timers / OAuth redirects
        // without ghosting over the visible UI or hijacking accessibility / touch hit-testing
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
           let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first {
            window.insertSubview(wv, at: 0)
        }
        return wv
    }

    private func cleanupHeadlessWebView() {
        headlessWebView?.stopLoading()
        headlessWebView?.configuration.userContentController.removeScriptMessageHandler(forName: "flipsterPDF")
        headlessWebView?.removeFromSuperview()
        headlessWebView = nil
    }

    private func interruptibleSleep(seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline && !isPullCancelled && !Task.isCancelled {
            let remaining = deadline.timeIntervalSinceNow
            let slice = min(0.25, max(0.05, remaining))
            try? await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
        }
    }

    private func waitForJSReady(
        on webView: WKWebView,
        timeoutSeconds: Double,
        jsBuilder: () -> String
    ) async -> String {
        let js = jsBuilder()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline && !isPullCancelled && !Task.isCancelled {
            if let res = try? await webView.evaluateJavaScript(js) as? String, !res.isEmpty {
                return res
            }
            await interruptibleSleep(seconds: 0.6)
        }
        return ""
    }

    private func waitForCondition(
        on webView: WKWebView,
        timeoutSeconds: Double,
        predicate: (URL?, Bool) -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline && !isPullCancelled && !Task.isCancelled {
            if predicate(webView.url, !webView.isLoading) {
                return true
            }
            await interruptibleSleep(seconds: 0.5)
        }
        return false
    }

    private func retryJS(on webView: WKWebView, attempts: Int, intervalSeconds: Double, js: String) async -> String {
        var last = ""
        for _ in 0..<attempts {
            if isPullCancelled || Task.isCancelled { return "cancelled" }
            if let res = try? await webView.evaluateJavaScript(js) as? String {
                last = res
                if res.hasPrefix("clicked:")
                    || res.hasPrefix("submitted:")
                    || res.hasPrefix("already:")
                    || res.hasPrefix("restricted:") {
                    return res
                }
            }
            await interruptibleSleep(seconds: intervalSeconds)
        }
        return last
    }

    static let autoLoginSFPLBodyJS = """
        const userInput = document.getElementById('barcode')
            || document.querySelector('input[name="user"], input[type="text"]');
        const pinInput = document.getElementById('pin')
            || document.querySelector('input[name="pin"], input[type="password"]');
        if (!userInput || !pinInput) return 'missing-inputs';

        userInput.focus();
        userInput.value = barcode;
        userInput.dispatchEvent(new Event('input', { bubbles: true }));
        userInput.dispatchEvent(new Event('change', { bubbles: true }));

        pinInput.focus();
        pinInput.value = pin;
        pinInput.dispatchEvent(new Event('input', { bubbles: true }));
        pinInput.dispatchEvent(new Event('change', { bubbles: true }));

        const submitBtn = document.querySelector('button[type="submit"], input[type="submit"]');
        if (submitBtn) {
            submitBtn.click();
            return 'clicked-submit';
        }
        const form = document.forms['getbarcode'] || document.querySelector('form');
        if (form) {
            form.submit();
            return 'form-submit';
        }
        return 'no-submit';
    """

    private static func clickMagazineResultJS(magazineName: String) -> String {
        let cleaned = magazineName.lowercased()
            .replacingOccurrences(of: #"^the\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "'", with: "\\'")
        let stopWords: Set<String> = ["the", "of", "and", "in", "for", "a", "an"]
        let words = cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 && !stopWords.contains($0) }
        let wordsJSON = "[" + words.map { "'\($0)'" }.joined(separator: ",") + "]"
        return """
        (function() {
            const target = '\(cleaned)'.replace(/[^a-z0-9]+/g, ' ').trim();
            const words = \(wordsJSON);
            const links = Array.from(document.querySelectorAll('a, button'));
            const scored = [];
            for (const el of links) {
                const rawText = (el.innerText || el.getAttribute('aria-label') || '').trim();
                const lower = rawText.toLowerCase();
                if (!lower || lower.includes('search') || lower.length > 140) continue;
                const norm = lower.replace(/^the\\s+/, '').replace(/[^a-z0-9]+/g, ' ').trim();
                const matches = words.length === 0 ? norm.includes(target) : words.every(w => norm.includes(w));
                if (!matches) continue;

                let score = 0;
                if (norm === target) score += 120;
                else if (norm.startsWith(target)) score += 50;
                score -= Math.max(0, norm.length - target.length) * 2;
                const href = (el.getAttribute('href') || '').toLowerCase();
                if (href.includes('/details/')) score += 40;
                if (el.closest('main, [role="main"], [class*="result" i]')) score += 20;
                scored.push({ el, score, label: rawText });
            }
            scored.sort((a, b) => b.score - a.score);
            if (scored.length > 0) {
                const best = scored[0];
                best.el.click();
                return 'clicked:' + best.label.slice(0, 50) + '(score=' + best.score + ')';
            }
            return 'waiting:' + location.pathname;
        })();
        """
    }

    private static let clickReadNowJS = """
    (function() {
        if (location.pathname.includes('/reader/')) return 'already:reader';
        const btns = Array.from(document.querySelectorAll('a, button'));
        const readBtn = btns.find(el => {
            const t = (el.innerText || el.getAttribute('aria-label') || '').toLowerCase().trim();
            return t === 'read now' || t.includes('read this issue') || t.includes('read now');
        });
        if (readBtn) {
            readBtn.click();
            return 'clicked:' + (readBtn.innerText || '').trim();
        }
        return 'waiting:' + location.pathname;
    })();
    """

    private static let openPrintDialogJS = """
    (function() {
        const bodyText = (document.body && document.body.innerText || '').toLowerCase();
        if (bodyText.includes('print all pages') || bodyText.includes('select pages to print')) {
            return 'already:print-dialog';
        }
        const allButtons = Array.from(document.querySelectorAll('button, [role="menuitem"], [role="button"], a'));
        const printItem = allButtons.find(b => {
            const t = (b.innerText || b.getAttribute('aria-label') || b.getAttribute('title') || '').toLowerCase().trim();
            return t === 'print' || t === 'print magazine' || t.startsWith('print ');
        });
        if (printItem) {
            printItem.click();
            return 'clicked:print-item';
        }
        // Look for overflow / kebab menu button by aria-label OR by top-right toolbar position (the ⋮ icon)
        const moreBtn = allButtons.find(b => {
            const aria = (b.getAttribute('aria-label') || b.getAttribute('title') || b.getAttribute('data-testid') || b.className || '').toLowerCase();
            return aria.includes('more') || aria.includes('menu') || aria.includes('options') || aria.includes('kebab') || aria.includes('overflow') || aria.includes('actions');
        }) || allButtons.find(b => {
            if (b.disabled) return false;
            const r = b.getBoundingClientRect();
            return r.width > 16 && r.width < 80 && r.top >= 0 && r.top < 90 && r.right > window.innerWidth - 75;
        });
        if (moreBtn) {
            const label = (moreBtn.getAttribute('aria-label') || moreBtn.className || moreBtn.tagName || '').toString().slice(0, 40);
            moreBtn.click();
            return 'clicked:more(' + label + ')';
        }
        const summary = allButtons.slice(0, 12).map(b => (b.getAttribute('aria-label') || b.innerText || b.className || '').toString().trim().slice(0, 25)).join(',');
        return 'waiting:menu[' + summary + ']';
    })();
    """

    private static let selectPrintAllAndSubmitJS = """
    (function() {
        const bodyText = (document.body && document.body.innerText || '').toLowerCase();
        const modalOpen = bodyText.includes('print all pages')
            || bodyText.includes('select pages to print')
            || bodyText.includes('print current page')
            || bodyText.includes('pages in range');

        if (!modalOpen) {
            const menuItems = Array.from(document.querySelectorAll('button, [role="menuitem"], li, a'));
            const printItem = menuItems.find(el => {
                const t = (el.innerText || el.getAttribute('aria-label') || '').toLowerCase().trim();
                return t === 'print' || t.startsWith('print');
            });
            if (printItem) {
                const disabled = printItem.disabled || printItem.getAttribute('aria-disabled') === 'true';
                if (disabled) return 'restricted:print-menu-disabled';
                printItem.click();
                return 'opened-print-modal';
            }
            const visible = menuItems.filter(el => el.getBoundingClientRect().height > 0).slice(0, 12)
                .map(el => (el.innerText || el.getAttribute('aria-label') || '').trim().slice(0, 22)).filter(Boolean).join(',');
            return 'waiting:modal[' + visible + ']';
        }

        // Look specifically for "Print all pages" (never blindly click an arbitrary radio like "Pages in range")
        const radios = Array.from(document.querySelectorAll('input[type="radio"]'));
        const allRadio = radios.find(r => {
            const parentText = (r.closest('label, div, li')?.innerText || '').toLowerCase();
            return parentText.includes('all pages');
        });

        if (allRadio) {
            if (allRadio.disabled || allRadio.getAttribute('aria-disabled') === 'true') {
                return 'restricted:print-all-disabled';
            }
            if (!allRadio.checked) {
                allRadio.click();
                return 'selected-all-pages';
            }
        } else {
            const labels = Array.from(document.querySelectorAll('label, span, div'));
            const allPagesLabel = labels.find(el => (el.innerText || '').toLowerCase().trim() === 'print all pages');
            if (allPagesLabel) {
                allPagesLabel.click();
            } else if (radios.length > 0 || bodyText.includes('print current page') || bodyText.includes('pages in range')) {
                return 'restricted:no-print-all-option';
            }
        }

        // Click the modal's bottom "Print" download button
        const buttons = Array.from(document.querySelectorAll('button, a'));
        const submitPrint = buttons.reverse().find(b => {
            const t = (b.innerText || '').toLowerCase().trim();
            return t === 'print' && !b.disabled;
        });
        if (submitPrint) {
            submitPrint.click();
            return 'submitted:print-all(radios=' + radios.length + ')';
        }
        return 'waiting:submit';
    })();
    """

    private func isDuplicateManualCapture(_ data: Data) -> Bool {
        let prefix = data.prefix(256)
        let now = Date()
        if let last = lastManualCaptureFingerprint,
           last.size == data.count,
           last.prefix == prefix,
           now.timeIntervalSince(last.capturedAt) < 12.0 {
            return true
        }
        lastManualCaptureFingerprint = (size: data.count, prefix: prefix, capturedAt: now)
        return false
    }

    private func deliverHeadlessPDFCapture(_ data: Data) {
        if let pending = pdfContinuation {
            handledCaptureForCurrentPull = true
            pdfContinuation = nil
            pending.resume(returning: data)
            return
        }
        // Ignore secondary Blob/WKDownload callbacks from the same pull that already captured its PDF
        if activePullID != nil && handledCaptureForCurrentPull {
            return
        }
        guard !isDuplicateManualCapture(data) else { return }
        if let ctx = activeModelContext {
            handledCaptureForCurrentPull = true
            let query = activeMagazineQuery
            let heading = activeIssueHeading
            let url = headlessWebView?.url?.absoluteString ?? ""
            Task {
                _ = await self.importPDFData(
                    data,
                    magazineName: query,
                    issueHeading: heading,
                    sourceURL: url,
                    in: ctx
                )
            }
        }
    }

    /// Also lets the visible SFPL WebView hand a captured PDF directly into the importer.
    func handleCapturedPDFData(_ data: Data, fallbackTitle: String, sourceURL: String, in context: ModelContext) {
        if let pending = pdfContinuation {
            handledCaptureForCurrentPull = true
            pdfContinuation = nil
            pending.resume(returning: data)
            return
        }
        guard !isDuplicateManualCapture(data) else { return }
        Task {
            _ = await importPDFData(
                data,
                magazineName: fallbackTitle,
                issueHeading: fallbackTitle,
                sourceURL: sourceURL,
                in: context
            )
        }
    }
}

// MARK: - WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate

extension FlipsterImportService: WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "flipsterPDF",
              let dict = message.body as? [String: Any],
              let b64 = dict["base64"] as? String,
              let data = Data(base64Encoded: b64) else { return }

        deliverHeadlessPDFCapture(data)
    }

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

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        if mime.contains("pdf") || !navigationResponse.canShowMIMEType {
            decisionHandler(.download)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("flipster-\(UUID().uuidString).pdf")
        self.downloadTempURL = dest
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let dest = self.downloadTempURL,
              let data = try? Data(contentsOf: dest) else { return }
        try? FileManager.default.removeItem(at: dest)
        self.downloadTempURL = nil
        deliverHeadlessPDFCapture(data)
    }
}
