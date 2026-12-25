import SwiftData
import SwiftUI
import WebKit

/// In-app Substack sign-in & subscription importer powered by a shared authenticated WKWebView.
/// Signing in here also authenticates paid Substack posts across Reader Mode and Offline Downloads.
struct SubstackSyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var syncService = SubstackSyncService.shared

    @State private var webView: WKWebView?
    @State private var currentURL: URL = SubstackSyncService.signInURL
    @State private var hasAutoSynced = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                VStack(spacing: 10) {
                    Button {
                        Task { await runSync() }
                    } label: {
                        HStack(spacing: 8) {
                            if syncService.isSyncing {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(syncService.isSyncing ? "Syncing Substacks…" : "Sync My Substack Subscriptions")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(hex: "#D96A32"))
                    .disabled(syncService.isSyncing || webView == nil)

                    if !syncService.progressMessage.isEmpty {
                        Text(syncService.progressMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("Sign into Substack below, then tap Sync to pull all of your subscribed newsletters into Montaigne.")
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryInk)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if !syncService.debugSummary.isEmpty {
                        Text(syncService.debugSummary)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(AppTheme.cardSurface)

                Divider()

                AuthenticatedWebView(
                    url: currentURL,
                    enableSelectionBridge: false,
                    onPageLoaded: { wv, loadedURL in
                        webView = wv
                        // If Substack redirects to /home or /inbox right after sign-in, auto-sync once
                        if !hasAutoSynced,
                           let path = loadedURL?.path.lowercased(),
                           (path.hasPrefix("/home") || path.hasPrefix("/inbox")) {
                            hasAutoSynced = true
                            Task { await runSync() }
                        }
                    },
                    onWebViewReady: { wv in
                        webView = wv
                    }
                )
            }
            .navigationTitle("Substack Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    private func runSync() async {
        guard let webView else { return }
        _ = await syncService.syncSubscriptions(from: webView, in: modelContext)
    }
}
