import SwiftData
import SwiftUI

/// Accounts & Subscriptions Hub (Magazines & Substack only):
/// - Substack sign-in & automatic subscription import
/// - SF Public Library (Flipster) eMagazine card for offline issues like The New Yorker
/// - Magazine subscriber logins (shared WKWebView cookie store for reading & offline downloads)
struct AccountConnectionsView: View {
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var substackSync = SubstackSyncService.shared

    @State private var activeSignInTarget: SignInTarget?
    @State private var showingSubstackSyncSheet = false
    @State private var showingSFPLSheet = false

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
            colorHex: "#1F2124",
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
            colorHex: "#8B1D1D",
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
                                .frame(width: 36, height: 36)
                                .background(Color(hex: "#FF6719"))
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
                                .foregroundStyle(.tertiary)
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

                // MARK: SF Public Library (Magazines)
                Section {
                    Button {
                        showingSFPLSheet = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "building.columns.fill")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color(hex: "#2C5E7A"))
                                .clipShape(RoundedRectangle(cornerRadius: 9))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("SF Public Library")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text("Pull offline Flipster eMagazines (The New Yorker, NYRB, Atlantic)")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                } header: {
                    Text("Library eMagazines")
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
                    Text("Logins stay on your iPhone inside iOS’s private WebKit cookie store and are reused automatically when reading or downloading magazine issues offline.")
                }
            }
            .navigationTitle("Accounts")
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
            .sheet(isPresented: $showingSFPLSheet) {
                SFPLLibrarySheet()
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
