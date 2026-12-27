import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Unified San Francisco Public Library (SFPL) Hub:
/// - "Auto-Sync": Save your SFPL library card & PIN in on-device iOS Keychain, then pull the latest
///   issue of The New Yorker, The Atlantic, NYRB, or any Flipster magazine headlessly onto Explore.
/// - "Browse Flipster": Direct Flipster / SFPL directory browser with automatic PDF capture whenever
///   you tap Print → Print all pages.
struct SFPLLibrarySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var flipsterImporter = FlipsterImportService.shared

    enum HubMode: String, CaseIterable {
        case autoSync = "Auto-Sync"
        case browse = "Browse SFPL"
    }

    enum SFPLPortal: String, CaseIterable {
        case flipster = "Flipster"
        case directory = "All SFPL"

        var url: URL {
            switch self {
            case .flipster:
                return FlipsterImportService.flipsterEZProxyURL
            case .directory:
                return URL(string: "https://sfpl.org/research-learn/elibrary/emagazines-enews")!
            }
        }

        var hintText: String {
            switch self {
            case .flipster:
                return "Open any issue and tap ⋮ → Print → Print all pages to auto-import it into Explore."
            case .directory:
                return "SFPL eMagazines & eNews directory (Flipster and library subscriptions)."
            }
        }
    }

    @State private var hubMode: HubMode
    @State private var selectedPortal: SFPLPortal
    @State private var barcodeInput: String = SFPLKeychainStore.barcode ?? ""
    @State private var pinInput: String = SFPLKeychainStore.pin ?? ""
    @State private var customMagazineName: String = ""
    @State private var credentialsSavedBanner = false
    @State private var showingPDFImporter = false

    @State private var webView: WKWebView?
    @State private var canGoBack = false
    @State private var isPageLoading = false
    @State private var selectedQuote: String = ""
    @State private var toastMessage: String?

    init(initialMode: HubMode = .autoSync, initialPortal: SFPLPortal = .flipster) {
        _hubMode = State(initialValue: initialMode)
        _selectedPortal = State(initialValue: initialPortal)
    }

    private var hasValidCredentials: Bool {
        !barcodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !pinInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var statusLooksLikeIssue: Bool {
        let lower = flipsterImporter.statusMessage.lowercased()
        return lower.contains("couldn’t")
            || lower.contains("timed out")
            || lower.contains("rejected")
            || lower.contains("cancelled")
            || lower.contains("restricts")
            || lower.contains("didn’t")
            || lower.contains("wasn’t")
            || lower.contains("failed")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("SFPL Mode", selection: $hubMode) {
                    ForEach(HubMode.allCases, id: \.self) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(AppTheme.cardSurface)

                Divider()

                switch hubMode {
                case .autoSync:
                    autoSyncBody
                case .browse:
                    browseBody
                }
            }
            .navigationTitle("SF Public Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if hubMode == .browse {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button {
                            webView?.goBack()
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .disabled(!canGoBack)

                        Button {
                            isPageLoading = true
                            webView?.reload()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showingPDFImporter,
                allowedContentTypes: [.pdf],
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let fileURL = urls.first else { return }
                Task {
                    let accessed = fileURL.startAccessingSecurityScopedResource()
                    defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: fileURL) {
                        let name = fileURL.deletingPathExtension().lastPathComponent
                        _ = await flipsterImporter.importPDFData(data, magazineName: name, in: modelContext)
                    }
                }
            }
        }
    }

    // MARK: - Auto-Sync Tab (Zero Flipster UI)

    private var autoSyncBody: some View {
        List {
            if !flipsterImporter.statusMessage.isEmpty || flipsterImporter.isImporting {
                Section {
                    HStack(spacing: 10) {
                        if flipsterImporter.isImporting {
                            ProgressView()
                        } else if statusLooksLikeIssue {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(AppTheme.accentSage)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(flipsterImporter.statusMessage.isEmpty ? "Working…" : flipsterImporter.statusMessage)
                                .font(.caption)
                                .foregroundStyle(AppTheme.primaryInk)
                            if !flipsterImporter.debugSummary.isEmpty {
                                Text(flipsterImporter.debugSummary)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        Spacer()
                        if flipsterImporter.isImporting {
                            Button("Cancel", role: .destructive) {
                                flipsterImporter.cancelPull()
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                        }
                    }
                }
            }

            Section {
                TextField("14-digit SFPL library card barcode", text: $barcodeInput)
                    .keyboardType(.numberPad)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                SecureField("PIN / Password", text: $pinInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                HStack {
                    Button {
                        saveCredentials()
                    } label: {
                        Label(
                            credentialsSavedBanner ? "Saved to Keychain" : "Save SFPL Card",
                            systemImage: credentialsSavedBanner ? "checkmark.shield.fill" : "key.fill"
                        )
                    }
                    .disabled(!hasValidCredentials)

                    if SFPLKeychainStore.hasCredentials {
                        Spacer()
                        Button("Clear", role: .destructive) {
                            SFPLKeychainStore.clear()
                            barcodeInput = ""
                            pinInput = ""
                            credentialsSavedBanner = false
                        }
                        .font(.caption)
                    }
                }
            } header: {
                Text("SFPL Library Card")
            } footer: {
                Text("Stored strictly in your iPhone’s encrypted Keychain (never leaves your device except when signing into ezproxy.sfpl.org).")
            }

            Section {
                Button {
                    saveCredentials()
                    flipsterImporter.startBatchPull(in: modelContext)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color(hex: "#2C5E7A"))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pull All SFPL Magazines")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.primaryInk)
                            Text("New Yorker, Atlantic & NYRB (skips issues already on Explore)")
                                .font(.caption)
                                .foregroundStyle(AppTheme.secondaryInk)
                        }
                        Spacer()
                        if flipsterImporter.isImporting {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(Color(hex: "#2C5E7A"))
                        }
                    }
                    .padding(.vertical, 2)
                }
                .disabled(!hasValidCredentials || flipsterImporter.isImporting)

                quickPullButton(
                    title: "Pull Latest New Yorker Issue",
                    subtitle: "Downloads the current issue via SFPL Flipster into Explore",
                    magazineName: "The New Yorker",
                    icon: "eyeglasses",
                    colorHex: "#5C4033"
                )

                quickPullButton(
                    title: "Pull Latest Atlantic Issue",
                    subtitle: "Full offline print issue via SFPL Flipster",
                    magazineName: "The Atlantic",
                    icon: "text.book.closed",
                    colorHex: "#B52B27"
                )

                quickPullButton(
                    title: "Pull Latest NYRB Issue",
                    subtitle: "The New York Review of Books via SFPL Flipster",
                    magazineName: "New York Review of Books",
                    icon: "scroll",
                    colorHex: "#4F5D3A"
                )

                HStack {
                    TextField("Any other Flipster magazine…", text: $customMagazineName)
                    Button("Pull") {
                        let query = customMagazineName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !query.isEmpty else { return }
                        saveCredentials()
                        flipsterImporter.startPull(magazineName: query, in: modelContext)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#2C5E7A"))
                    .disabled(
                        !hasValidCredentials
                            || customMagazineName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || flipsterImporter.isImporting
                    )
                }
            } header: {
                Text("Pull to Explore Shelf")
            } footer: {
                Text("Montaigne signs into SFPL Flipster in the background, exports the issue PDF, extracts the cover & articles via PDFKit, and preserves your read state & quotes on re-pulls.")
            }

            let cachedPDFs = flipsterImporter.cachedFlipsterPDFs()
            Section {
                Button {
                    showingPDFImporter = true
                } label: {
                    Label("Import a Flipster Magazine PDF from Files", systemImage: "doc.fill.badge.plus")
                }

                ForEach(cachedPDFs, id: \.url) { item in
                    Button {
                        Task {
                            _ = await flipsterImporter.reparseCachedPDF(
                                at: item.url,
                                magazineName: item.name,
                                in: modelContext
                            )
                        }
                    } label: {
                        Label("Re-parse Cached \(item.name) PDF", systemImage: "arrow.clockwise")
                    }
                    .disabled(flipsterImporter.isImporting)
                }
            } header: {
                Text("Local PDF Tools")
            }
        }
    }

    // MARK: - Browse SFPL Tab (Fallback WebView with Automatic PDF Capture)

    private var browseBody: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        ForEach(SFPLPortal.allCases, id: \.self) { portal in
                            let isSelected = selectedPortal == portal
                            Button {
                                isPageLoading = true
                                selectedPortal = portal
                            } label: {
                                Text(portal.rawValue)
                                    .font(.caption.weight(isSelected ? .semibold : .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity)
                                    .background(isSelected ? Color(hex: "#2C5E7A").opacity(0.16) : AppTheme.paperBackground)
                                    .foregroundStyle(isSelected ? Color(hex: "#2C5E7A") : AppTheme.secondaryInk)
                                    .clipShape(Capsule())
                                    .overlay(
                                        Capsule()
                                            .stroke(isSelected ? Color(hex: "#2C5E7A").opacity(0.45) : AppTheme.subtleBorder, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Text(flipsterImporter.statusMessage.isEmpty ? selectedPortal.hintText : flipsterImporter.statusMessage)
                        .font(.caption)
                        .foregroundStyle(flipsterImporter.statusMessage.isEmpty ? AppTheme.secondaryInk : AppTheme.accentSage)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(AppTheme.cardSurface)

                if isPageLoading {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(Color(hex: "#2C5E7A"))
                } else {
                    Divider()
                }

                AuthenticatedWebView(
                    url: selectedPortal.url,
                    enableSelectionBridge: true,
                    extraStartScripts: [FlipsterImportService.pdfCaptureStartJS],
                    onSelectionChanged: { selected in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            selectedQuote = selected.count >= 4 ? selected : ""
                        }
                    },
                    onPageLoaded: { wv, _ in
                        self.webView = wv
                        self.canGoBack = wv.canGoBack
                        self.isPageLoading = false
                    },
                    onWebViewReady: { wv in
                        self.webView = wv
                        self.canGoBack = wv.canGoBack
                    },
                    onPDFCaptured: { data, title in
                        flipsterImporter.handleCapturedPDFData(
                            data,
                            fallbackTitle: title,
                            sourceURL: webView?.url?.absoluteString ?? "",
                            in: modelContext
                        )
                        showToast("Captured Flipster PDF — adding issue to Explore…")
                    }
                )
            }

            if !selectedQuote.isEmpty {
                Button {
                    saveHighlightedQuote()
                } label: {
                    Label("Save Quote to Diary", systemImage: "quote.opening")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                        .background(Color(hex: "#2C5E7A"))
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
    }

    private func quickPullButton(
        title: String,
        subtitle: String,
        magazineName: String,
        icon: String,
        colorHex: String
    ) -> some View {
        let isPullingThis = flipsterImporter.isImporting && flipsterImporter.activeMagazineName == magazineName
        return Button {
            saveCredentials()
            flipsterImporter.startPull(magazineName: magazineName, in: modelContext)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color(hex: colorHex))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.primaryInk)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                }
                Spacer()
                if isPullingThis {
                    ProgressView()
                } else {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color(hex: "#2C5E7A"))
                }
            }
            .padding(.vertical, 2)
        }
        .disabled(!hasValidCredentials || flipsterImporter.isImporting)
    }

    // MARK: - Actions

    private func saveCredentials() {
        let b = barcodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = pinInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !b.isEmpty && !p.isEmpty else { return }
        SFPLKeychainStore.barcode = b
        SFPLKeychainStore.pin = p
        credentialsSavedBanner = true
    }

    private func saveHighlightedQuote() {
        let trimmed = selectedQuote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let pageTitle = (webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? selectedPortal.rawValue

        let quote = Quote(
            text: trimmed,
            sourceTitle: pageTitle,
            publicationName: "SF Public Library",
            sourceURL: webView?.url?.absoluteString,
            keyColorHex: "#2C5E7A",
            secondaryColorHex: "#B5CDD9",
            sourceKind: .article
        )
        modelContext.insert(quote)
        DiaryManager.recordQuoteSaved(quote, in: modelContext)
        try? modelContext.save()
        NotionSyncService.shared.autoSyncNewQuotesIfEnabled(in: modelContext)

        selectedQuote = ""
        showToast("Saved quote to your Reading Diary")
    }

    private func showToast(_ message: String) {
        withAnimation { toastMessage = message }
        Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            await MainActor.run {
                withAnimation { toastMessage = nil }
            }
        }
    }
}
