import SwiftData
import SwiftUI

/// Central Accounts & Sync Hub:
/// - Substack sign-in & automatic subscription sync
/// - Unified Kindle hub (live progress, highlights, Reading Days, file imports & maintenance)
/// - Magazine subscriber logins (shared WKWebView cookie store for reading & offline downloads)
struct AccountConnectionsView: View {
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var kindleSync = KindleSyncService.shared
    @ObservedObject private var substackSync = SubstackSyncService.shared
    @ObservedObject private var notionSync = NotionSyncService.shared

    @State private var activeSignInTarget: SignInTarget?
    @State private var showingSubstackSyncSheet = false
    @State private var showingKindleSyncSheet = false
    @State private var showingSFPLSheet = false
    @State private var showingNotionSheet = false

    struct SignInTarget: Identifiable {
        let id = UUID()
        let name: String
        let subtitle: String
        let icon: String
        let colorHex: String
        let url: URL
    }

    private let subscriptionTargets: [SignInTarget] = [
        SignInTarget(
            name: "The Atlantic",
            subtitle: "Reuse your subscriber login for monthly issues",
            icon: "text.book.closed",
            colorHex: "#B52B27",
            url: URL(string: "https://accounts.theatlantic.com/login/")!
        ),
        SignInTarget(
            name: "The New York Times",
            subtitle: "Access NYT Magazine, Books & Opinion in-app",
            icon: "newspaper",
            colorHex: "#2A2B2E",
            url: URL(string: "https://myaccount.nytimes.com/auth/login")!
        ),
        SignInTarget(
            name: "The Paris Review",
            subtitle: "Sign in for subscriber essays & interviews",
            icon: "pencil.and.outline",
            colorHex: "#3D5A80",
            url: URL(string: "https://www.theparisreview.org/account")!
        ),
        SignInTarget(
            name: "NY Review of Books",
            subtitle: "Sign in for NYRB issue playlists",
            icon: "scroll",
            colorHex: "#4F5D3A",
            url: URL(string: "https://www.nybooks.com/account/login/")!
        )
    ]

    var body: some View {
        NavigationStack {
            List {
                // MARK: Substack
                Section {
                    Button {
                        showingSubstackSyncSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "envelope.open.fill")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(Color(hex: "#D96A32"))
                                .clipShape(RoundedRectangle(cornerRadius: 9))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Substack Sign-In & Subscriptions")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text("Pull your subscribed newsletters & unlock paid posts")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !substackSync.progressMessage.isEmpty {
                        Text(substackSync.progressMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.accentSage)
                    }
                } header: {
                    Text("Substack")
                }

                // MARK: Kindle
                Section {
                    Button {
                        showingKindleSyncSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "ipad.landscape")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(Color(hex: "#4C5E54"))
                                .clipShape(RoundedRectangle(cornerRadius: 9))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Kindle Sync & Tools")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text("Highlights, live reading progress, file imports & cover cleanup")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !kindleSync.progressMessage.isEmpty {
                        Text(kindleSync.progressMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.accentSage)
                    }
                } header: {
                    Text("Kindle")
                } footer: {
                    Text("Once signed in, Montaigne automatically checks your Kindle reading progress and recent highlights in the background.")
                }

                // MARK: Notion
                Section {
                    Button {
                        showingNotionSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(Color(hex: "#2F3437"))
                                .clipShape(RoundedRectangle(cornerRadius: 9))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Notion Quotes Sync")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text(NotionKeychainStore.hasToken
                                     ? "Connected · search & inspect all quotes in Notion"
                                     : "Push Kindle, Substack & magazine quotes to Notion")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !notionSync.statusMessage.isEmpty {
                        Text(notionSync.statusMessage)
                            .font(.caption)
                            .foregroundStyle(AppTheme.accentSage)
                    }
                } header: {
                    Text("Notion")
                }

                // MARK: SF Public Library
                Section {
                    Button {
                        showingSFPLSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "building.columns.fill")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .background(Color(hex: "#2C5E7A"))
                                .clipShape(RoundedRectangle(cornerRadius: 9))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("SF Public Library")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text("Pull & browse Flipster eMagazines with your SFPL card")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Public Library")
                }

                // MARK: Magazine Logins
                Section {
                    ForEach(subscriptionTargets) { target in
                        Button {
                            activeSignInTarget = target
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: target.icon)
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .background(Color(hex: target.colorHex))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(target.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.primaryInk)
                                    Text(target.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(AppTheme.secondaryInk)
                                }
                                Spacer()
                                Text("Sign in")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color(hex: target.colorHex))
                            }
                        }
                    }
                } header: {
                    Text("Magazine Subscriptions")
                } footer: {
                    Text("Logins stay strictly on your iPhone inside iOS’s private WebKit cookie store and are reused automatically when reading or downloading issues offline.")
                }
            }
            .navigationTitle("Accounts & Sync")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $activeSignInTarget) { target in
                PublicationSignInSheet(title: target.name, url: target.url)
            }
            .sheet(isPresented: $showingSubstackSyncSheet) {
                SubstackSyncSheet()
            }
            .sheet(isPresented: $showingKindleSyncSheet) {
                KindleSyncSheet()
            }
            .sheet(isPresented: $showingSFPLSheet) {
                SFPLLibrarySheet()
            }
            .sheet(isPresented: $showingNotionSheet) {
                NotionSyncSheet()
            }
        }
    }
}

struct PublicationSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let url: URL

    var body: some View {
        NavigationStack {
            AuthenticatedWebView(url: url, enableSelectionBridge: false)
                .navigationTitle("Sign In · \(title)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}
