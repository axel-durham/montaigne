import SwiftData
import SwiftUI

/// Configure Notion Quotes Sync:
/// - Stores your Notion Internal Integration Secret in Keychain
/// - Pre-populated with your "Montaigne Quotes" Notion database ID
/// - One-tap full backfill + automatic incremental sync whenever you save or import quotes
struct NotionSyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Quote.createdAt, order: .reverse) private var allQuotes: [Quote]

    @ObservedObject private var notionSync = NotionSyncService.shared

    @State private var tokenInput: String = NotionKeychainStore.integrationToken ?? ""
    @State private var databaseIDInput: String = NotionKeychainStore.databaseID
    @State private var autoSyncEnabled: Bool = NotionKeychainStore.autoSyncEnabled
    @State private var savedBanner = NotionKeychainStore.hasToken

    private var hasValidToken: Bool {
        !tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                // Live sync status / progress banner
                if notionSync.isSyncing || !notionSync.statusMessage.isEmpty || notionSync.lastError != nil {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                if notionSync.isSyncing {
                                    ProgressView()
                                } else if notionSync.lastError != nil {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                } else {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(AppTheme.accentSage)
                                }

                                Text(
                                    notionSync.lastError
                                        ?? (notionSync.statusMessage.isEmpty ? "Working…" : notionSync.statusMessage)
                                )
                                .font(.caption)
                                .foregroundStyle(notionSync.lastError != nil ? .orange : AppTheme.primaryInk)
                            }

                            if notionSync.isSyncing && notionSync.totalInRun > 0 {
                                ProgressView(value: notionSync.syncProgress)
                                    .tint(AppTheme.accentTerracotta)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                // Sync Actions
                Section {
                    Button {
                        saveSettings()
                        Task {
                            _ = await notionSync.syncAllQuotes(in: modelContext)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                                .font(.title2)
                                .foregroundStyle(AppTheme.accentTerracotta)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Sync All Quotes to Notion")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text(syncSubtitle)
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            if notionSync.isSyncing {
                                ProgressView()
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .disabled(!hasValidToken || notionSync.isSyncing)

                    Toggle("Auto-sync new quotes & Kindle imports", isOn: $autoSyncEnabled)
                        .onChange(of: autoSyncEnabled) { _, newValue in
                            NotionKeychainStore.autoSyncEnabled = newValue
                        }

                    Button {
                        saveSettings()
                        Task {
                            _ = await notionSync.syncAndCleanNotion(in: modelContext)
                        }
                    } label: {
                        Label("Clean Up Partial Kindle Notes in Notion", systemImage: "sparkles")
                            .font(.subheadline)
                    }
                    .disabled(!hasValidToken || notionSync.isSyncing)

                    Link(destination: NotionKeychainStore.databaseWebURL) {
                        Label("Open Montaigne Quotes in Notion", systemImage: "arrow.up.right.square")
                            .font(.subheadline)
                    }
                } header: {
                    Text("Sync")
                } footer: {
                    Text("Montaigne checks existing Notion rows by fingerprint so syncing never creates duplicate quotes.")
                }

                // Notion Integration Credentials
                Section {
                    SecureField("Notion Internal Integration Secret (ntn_…)", text: $tokenInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Notion Database ID or URL", text: $databaseIDInput)
                        .font(.caption.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    HStack(spacing: 14) {
                        Button {
                            saveSettings()
                            Task {
                                _ = await notionSync.testConnection()
                            }
                        } label: {
                            Label(
                                savedBanner ? "Save & Test" : "Connect Notion",
                                systemImage: "checkmark.shield"
                            )
                        }
                        .disabled(!hasValidToken || notionSync.isSyncing)

                        Spacer()

                        Button("Auto-Find DB") {
                            saveSettings()
                            Task {
                                if await notionSync.autoDetectDatabase() {
                                    databaseIDInput = NotionKeychainStore.databaseID
                                }
                            }
                        }
                        .font(.caption.weight(.medium))
                        .disabled(!hasValidToken || notionSync.isSyncing)
                    }

                    if NotionKeychainStore.hasToken {
                        Button("Disconnect & Clear Token", role: .destructive) {
                            NotionKeychainStore.clearToken()
                            NotionKeychainStore.clearSyncCache()
                            tokenInput = ""
                            savedBanner = false
                            notionSync.statusMessage = ""
                            notionSync.lastError = nil
                            notionSync.connectedDatabaseTitle = nil
                        }
                        .font(.caption)
                    }
                } header: {
                    Text("Notion Connection")
                } footer: {
                    Text("Your secret stays strictly in iOS Keychain and talks directly to api.notion.com.")
                }

                // Quick 1-time setup guide
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        setupStep(
                            number: "1",
                            text: "Create a free Internal Integration at notion.so/profile/integrations and copy its secret (starts with ntn_)."
                        )
                        setupStep(
                            number: "2",
                            text: "Open your Montaigne Quotes database in Notion → tap ••• → Connections → add your new integration."
                        )
                        setupStep(
                            number: "3",
                            text: "Paste the secret above and tap Sync All Quotes to Notion."
                        )
                    }
                    .padding(.vertical, 4)

                    Link(destination: URL(string: "https://www.notion.so/profile/integrations")!) {
                        Label("Open Notion Integrations Page", systemImage: "key.fill")
                            .font(.subheadline)
                    }
                } header: {
                    Text("One-Time Setup")
                }
            }
            .navigationTitle("Notion Quotes Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var syncSubtitle: String {
        let countText = "\(allQuotes.count) quote\(allQuotes.count == 1 ? "" : "s") in Montaigne"
        if let last = NotionKeychainStore.lastSyncedAt {
            let rel = RelativeDateTimeFormatter()
            rel.unitsStyle = .abbreviated
            return "\(countText) · last synced \(rel.localizedString(for: last, relativeTo: Date()))"
        }
        return countText
    }

    private func saveSettings() {
        let trimmedToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            NotionKeychainStore.saveToken(trimmedToken)
            savedBanner = true
        }
        let normalizedDB = NotionKeychainStore.normalizeDatabaseID(databaseIDInput)
        if !normalizedDB.isEmpty {
            NotionKeychainStore.databaseID = normalizedDB
            databaseIDInput = normalizedDB
        }
        NotionKeychainStore.autoSyncEnabled = autoSyncEnabled
    }

    private func setupStep(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(AppTheme.accentTerracotta)
                .clipShape(Circle())
            Text(text)
                .font(.caption)
                .foregroundStyle(AppTheme.secondaryInk)
        }
    }
}
