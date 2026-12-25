import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Central Connections & Sync Hub:
/// - Sign into Substack, The Atlantic, The New York Times, and literary magazines once (shared WKWebView cookies)
/// - Open Kindle Notebook & Kindle Reading Insights sync
/// - Connect Goodreads (live RSS shelves + CSV import)
/// - Import Margins (Book Tracker CSV + Margins Markdown highlights)
struct AccountConnectionsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @ObservedObject private var bookSync = BookTrackerSyncService.shared
    @ObservedObject private var kindleSync = KindleSyncService.shared
    @ObservedObject private var substackSync = SubstackSyncService.shared

    @AppStorage("montaigne_goodreads_user_id") private var goodreadsInput: String = ""

    @State private var activeSignInTarget: SignInTarget?
    @State private var showingSubstackSyncSheet = false
    @State private var showingKindleSyncSheet = false
    @State private var importKind: ImportKind?
    @State private var showingFileImporter = false

    struct SignInTarget: Identifiable {
        let id = UUID()
        let name: String
        let subtitle: String
        let icon: String
        let colorHex: String
        let url: URL
    }

    enum ImportKind {
        case kindleSessionsCSV
        case goodreadsCSV
        case marginsCSV
        case marginsMarkdown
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
            name: "The New Yorker",
            subtitle: "Sign in for weekly magazine issues",
            icon: "eyeglasses",
            colorHex: "#5C4033",
            url: URL(string: "https://www.newyorker.com/auth/login")!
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
                // MARK: Substack Sync (Sign-in + Auto-Import Subscriptions)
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
                                Text("Sign in once to pull all your subscribed newsletters")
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
                } footer: {
                    Text("Pulls your free & paid Substack subscriptions into Explore and reuses your session to read and download subscriber-only posts.")
                }

                // MARK: Kindle Sync (Highlights + Reading Insights)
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
                                Text("Kindle Highlights & Reading Diary")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(AppTheme.primaryInk)
                                Text("Sync read.amazon.com/notebook & Kindle Reading Insights")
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

                    Button {
                        importKind = .kindleSessionsCSV
                        showingFileImporter = true
                    } label: {
                        Label("Import Amazon Reading Sessions CSV", systemImage: "doc.text.magnifyingglass")
                    }
                } header: {
                    Text("Kindle")
                } footer: {
                    Text("Sign into Amazon once inside Montaigne to pull Kindle highlights into Quotes and match Reading Insights days to your Kindle books, or import Amazon’s Privacy Data Export ReadingSession CSV for exact session history.")
                }

                // MARK: Goodreads Sync
                Section {
                    TextField("Goodreads User ID or profile URL", text: $goodreadsInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        Task {
                            _ = await bookSync.syncGoodreadsRSS(userIDInput: goodreadsInput, in: modelContext)
                        }
                    } label: {
                        HStack {
                            Label("Sync Goodreads Shelves Now", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if bookSync.isSyncing { ProgressView() }
                        }
                    }
                    .disabled(goodreadsInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bookSync.isSyncing)

                    Button {
                        importKind = .goodreadsCSV
                        showingFileImporter = true
                    } label: {
                        Label("Import Goodreads Library CSV", systemImage: "doc.badge.plus")
                    }
                } header: {
                    Text("Goodreads")
                } footer: {
                    Text("Live RSS sync pulls your ‘Currently Reading’ and ‘Read’ shelves (with book covers & finished dates) directly into your Reading Diary—no Goodreads password needed.")
                }

                // MARK: Margins Sync
                Section {
                    Button {
                        importKind = .marginsCSV
                        showingFileImporter = true
                    } label: {
                        Label("Import Margins Book Tracker CSV", systemImage: "books.vertical.fill")
                    }

                    Button {
                        importKind = .marginsMarkdown
                        showingFileImporter = true
                    } label: {
                        Label("Import Margins Highlights (.md)", systemImage: "highlighter")
                    }
                } header: {
                    Text("Margins")
                } footer: {
                    Text("Margins stores libraries locally without a public API—export your library CSV from Margins Book Tracker or Markdown (.md) from Margins Highlights to sync into your Diary & Quotes.")
                }

                if let status = bookSync.statusMessage {
                    Section {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(AppTheme.accentSage)
                    }
                }

                // MARK: Magazine & Substack Logins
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
                    Text("Publication Subscriptions")
                } footer: {
                    Text("Logins stay strictly on your iPhone inside iOS’s private WebKit cookie store and are reused automatically when reading or downloading magazine issues offline.")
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
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: allowedTypes(for: importKind),
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let fileURL = urls.first, let kind = importKind else {
                    return
                }
                Task {
                    switch kind {
                    case .kindleSessionsCSV:
                        _ = await kindleSync.importKindleFile(from: fileURL, in: modelContext)
                    case .goodreadsCSV:
                        _ = await bookSync.importBookTrackerCSV(from: fileURL, source: .goodreads, in: modelContext)
                    case .marginsCSV:
                        _ = await bookSync.importBookTrackerCSV(from: fileURL, source: .margins, in: modelContext)
                    case .marginsMarkdown:
                        _ = await bookSync.importMarginsMarkdown(from: fileURL, in: modelContext)
                    }
                }
            }
        }
    }

    private func allowedTypes(for kind: ImportKind?) -> [UTType] {
        switch kind {
        case .marginsMarkdown:
            return [.plainText, UTType(filenameExtension: "md") ?? .plainText]
        default:
            return [.commaSeparatedText, .plainText]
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
