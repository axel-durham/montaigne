import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Unified Kindle Hub:
/// - "Amazon Sync": live authenticated WKWebView for Highlights, Reading Days, and Live Progress
/// - "Import & Tools": file imports (`My Clippings.txt`, Amazon ReadingSession CSV, Kindle HTML)
///   plus library maintenance (deduplication, cover/title lookup, and clearing today's import)
struct KindleSyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var syncService = KindleSyncService.shared

    enum HubSection: String, CaseIterable {
        case amazonSync = "Amazon Sync"
        case tools = "Import & Tools"
    }

    enum KindlePage: String, CaseIterable {
        case notebook = "Highlights"
        case insights = "Reading Days"
        case liveLibrary = "Live Progress"

        var url: URL {
            switch self {
            case .notebook: return KindleSyncService.notebookURL
            case .insights: return KindleSyncService.readingInsightsURL
            case .liveLibrary: return KindleSyncService.cloudLibraryURL
            }
        }

        var actionTitle: String {
            switch self {
            case .notebook: return "Sync Highlights"
            case .insights: return "Sync Reading Days"
            case .liveLibrary: return "Check Live Progress"
            }
        }

        var hintText: String {
            switch self {
            case .notebook:
                return "Sign into Amazon below until your books appear, then tap Sync Highlights. Recent highlights also auto-sync in the background."
            case .insights:
                return "Load your Reading Insights calendar below, then tap Sync Reading Days to match reading days with your Kindle books."
            case .liveLibrary:
                return "Saves your Kindle % progress baseline and auto-logs future reading days with book titles & covers whenever you open Montaigne."
            }
        }
    }

    enum FileImportKind {
        case clippings
        case readingSessionsCSV
        case notebookHTML

        var contentTypes: [UTType] {
            switch self {
            case .clippings: return [.plainText]
            case .readingSessionsCSV: return [.commaSeparatedText, .plainText]
            case .notebookHTML: return [.html, .plainText]
            }
        }
    }

    @State private var hubSection: HubSection = .amazonSync
    @State private var selectedPage: KindlePage = .notebook
    @State private var webView: WKWebView?
    @State private var activeImportKind: FileImportKind?
    @State private var showingFileImporter = false
    @State private var showingClearTodayConfirm = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Kindle Section", selection: $hubSection) {
                    ForEach(HubSection.allCases, id: \.self) { section in
                        Text(section.rawValue).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(AppTheme.cardSurface)

                Divider()

                switch hubSection {
                case .amazonSync:
                    amazonSyncBody
                case .tools:
                    toolsBody
                }
            }
            .navigationTitle("Kindle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: activeImportKind?.contentTypes ?? [.plainText, .commaSeparatedText, .html],
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let fileURL = urls.first else { return }
                Task {
                    _ = await syncService.importKindleFile(from: fileURL, in: modelContext)
                }
            }
            .confirmationDialog(
                "Clear Kindle items stamped on today?",
                isPresented: $showingClearTodayConfirm,
                titleVisibility: .visible
            ) {
                Button("Clear Today’s Kindle Import", role: .destructive) {
                    syncService.clearKindleEntriesFromToday(in: modelContext)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes Kindle quotes and reading entries logged on today’s date so you can re-import them cleanly.")
            }
        }
    }

    // MARK: - Amazon Sync Tab

    private var amazonSyncBody: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    ForEach(KindlePage.allCases, id: \.self) { page in
                        let isSelected = selectedPage == page
                        Button {
                            selectedPage = page
                        } label: {
                            Text(page.rawValue)
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity)
                                .background(isSelected ? AppTheme.accentSage.opacity(0.16) : AppTheme.paperBackground)
                                .foregroundStyle(isSelected ? AppTheme.accentSage : AppTheme.secondaryInk)
                                .clipShape(Capsule())
                                .overlay(
                                    Capsule()
                                        .stroke(isSelected ? AppTheme.accentSage.opacity(0.45) : AppTheme.subtleBorder, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Button {
                    Task { await runSync() }
                } label: {
                    HStack(spacing: 6) {
                        if syncService.isSyncing {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text(selectedPage.actionTitle)
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.accentSage)
                .disabled(syncService.isSyncing || webView == nil)

                Text(syncService.progressMessage.isEmpty ? selectedPage.hintText : syncService.progressMessage)
                    .font(.caption)
                    .foregroundStyle(syncService.progressMessage.isEmpty ? AppTheme.secondaryInk : AppTheme.accentSage)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .background(AppTheme.cardSurface)

            Divider()

            AuthenticatedWebView(
                url: selectedPage.url,
                enableSelectionBridge: false,
                onWebViewReady: { wv in
                    self.webView = wv
                }
            )
        }
    }

    // MARK: - Import & Tools Tab

    private var toolsBody: some View {
        List {
            if !syncService.progressMessage.isEmpty || syncService.isSyncing {
                Section {
                    HStack(spacing: 10) {
                        if syncService.isSyncing {
                            ProgressView()
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(AppTheme.accentSage)
                        }
                        Text(syncService.progressMessage.isEmpty ? "Working…" : syncService.progressMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.primaryInk)
                    }
                }
            }

            Section {
                Button {
                    activeImportKind = .clippings
                    showingFileImporter = true
                } label: {
                    toolRow(
                        icon: "doc.text",
                        tint: AppTheme.accentSage,
                        title: "Import My Clippings.txt",
                        subtitle: "Exact highlight dates & sideloaded EPUB notes from a USB Kindle"
                    )
                }

                Button {
                    activeImportKind = .readingSessionsCSV
                    showingFileImporter = true
                } label: {
                    toolRow(
                        icon: "calendar.badge.clock",
                        tint: AppTheme.accentTerracotta,
                        title: "Import Amazon Reading Sessions CSV",
                        subtitle: "Full historical reading days from Amazon Privacy Data Export"
                    )
                }

                Button {
                    activeImportKind = .notebookHTML
                    showingFileImporter = true
                } label: {
                    toolRow(
                        icon: "doc.richtext",
                        tint: Color(hex: "#3D5A80"),
                        title: "Import Kindle Notebook HTML",
                        subtitle: "Exported single-book HTML notebook from the Kindle app"
                    )
                }
            } header: {
                Text("Import from File")
            }

            Section {
                Button {
                    Task {
                        await syncService.enrichMissingTitlesAndCovers(in: modelContext)
                    }
                } label: {
                    toolRow(
                        icon: "wand.and.stars",
                        tint: Color(hex: "#6B4E71"),
                        title: "Clean Up Duplicates & Fix Covers",
                        subtitle: "Merges duplicate highlights/books and fetches missing covers & Libby titles"
                    )
                }
                .disabled(syncService.isSyncing)

                Button(role: .destructive) {
                    showingClearTodayConfirm = true
                } label: {
                    Label("Clear Today’s Kindle Import", systemImage: "trash")
                        .font(.subheadline.weight(.medium))
                }
                .disabled(syncService.isSyncing)
            } header: {
                Text("Library Maintenance")
            } footer: {
                Text("Once signed into Amazon under Amazon Sync, Montaigne automatically checks Kindle reading progress every 2 hours and recent highlights every 6 hours in the background.")
            }
        }
    }

    private func toolRow(icon: String, tint: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(tint)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryInk)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryInk)
            }
        }
        .padding(.vertical, 2)
    }

    private func runSync() async {
        guard let webView else { return }
        switch selectedPage {
        case .notebook:
            _ = await syncService.syncHighlights(from: webView, in: modelContext)
        case .insights:
            _ = await syncService.syncReadingInsights(from: webView, in: modelContext)
        case .liveLibrary:
            _ = await syncService.syncLiveProgress(from: webView, in: modelContext)
        }
    }
}
