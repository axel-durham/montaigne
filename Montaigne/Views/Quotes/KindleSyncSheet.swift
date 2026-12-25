import SwiftData
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// In-app Kindle Sync sheet powered by a live authenticated WKWebView:
/// - "Highlights" tab loads read.amazon.com/notebook to sync all Kindle highlights & book covers
/// - "Reading Days" tab loads amazon.com/kindle/reading/insights to stamp Kindle reading days in the Diary
/// - Also offers a direct file importer for `My Clippings.txt` and Kindle exported `.html` notebooks
struct KindleSyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var syncService = KindleSyncService.shared

    enum KindlePage: String, CaseIterable {
        case notebook = "Highlights"
        case insights = "Reading Days"

        var url: URL {
            switch self {
            case .notebook: return KindleSyncService.notebookURL
            case .insights: return KindleSyncService.readingInsightsURL
            }
        }
    }

    @State private var selectedPage: KindlePage = .notebook
    @State private var webView: WKWebView?
    @State private var showingFileImporter = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    Picker("Kindle View", selection: $selectedPage) {
                        ForEach(KindlePage.allCases, id: \.self) { page in
                            Text(page.rawValue).tag(page)
                        }
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 10) {
                        Button {
                            Task { await runSync() }
                        } label: {
                            HStack(spacing: 6) {
                                if syncService.isSyncing {
                                    ProgressView().tint(.white)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                                Text(selectedPage == .notebook ? "Sync Highlights Now" : "Sync Reading Days")
                            }
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AppTheme.accentSage)
                        .disabled(syncService.isSyncing || webView == nil)

                        Button {
                            showingFileImporter = true
                        } label: {
                            Image(systemName: "doc.badge.plus")
                                .padding(.vertical, 10)
                                .padding(.horizontal, 12)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Import Kindle File")
                    }

                    if !syncService.progressMessage.isEmpty {
                        Text(syncService.progressMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(
                            selectedPage == .notebook
                                ? "Sign into Amazon below until your Kindle books appear, then tap Sync Highlights Now."
                                : "Once your Kindle Reading Insights calendar loads, tap Sync Reading Days to stamp them into your Diary."
                        )
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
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
            .navigationTitle("Kindle Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.plainText, .html],
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let fileURL = urls.first else { return }
                Task {
                    _ = await syncService.importKindleFile(from: fileURL, in: modelContext)
                }
            }
        }
    }

    private func runSync() async {
        guard let webView else { return }
        switch selectedPage {
        case .notebook:
            _ = await syncService.syncHighlights(from: webView, in: modelContext)
        case .insights:
            _ = await syncService.syncReadingInsights(from: webView, in: modelContext)
        }
    }
}
