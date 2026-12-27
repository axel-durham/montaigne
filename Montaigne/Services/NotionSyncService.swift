import Combine
import Foundation
import Security
import SwiftData

/// Securely stores the user's Notion Internal Integration Secret in iOS Keychain
/// (with a UserDefaults fallback for unsigned Simulator builds), alongside the target
/// Notion Database ID and sync preferences.
enum NotionKeychainStore {
    private static let service = "com.axeldurham.montaigne.notion"
    private static let tokenAccount = "integration_secret"
    private static let fallbackTokenKey = "montaigne.notion.fallback.token"
    private static let databaseIDKey = "montaigne.notion.databaseID"
    private static let autoSyncKey = "montaigne.notion.autoSync"
    private static let lastSyncedAtKey = "montaigne.notion.lastSyncedAt"
    private static let syncedFingerprintsKey = "montaigne.notion.syncedFingerprints"

    /// Default "Montaigne Quotes" database created in the user's Notion workspace.
    static let defaultDatabaseID = "44275e77-8a03-8170-80fe-c9013626ecc8"
    static let defaultDatabaseWebURL = URL(string: "https://app.notion.com/p/44275e778a03817080fec9013626ecc8")!

    static var integrationToken: String? {
        if let kc = readKeychain(account: tokenAccount), !kc.isEmpty {
            return kc
        }
        let fb = UserDefaults.standard.string(forKey: fallbackTokenKey)
        return (fb?.isEmpty == false) ? fb : nil
    }

    static var hasToken: Bool {
        integrationToken != nil
    }

    static func saveToken(_ rawToken: String) {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let savedToKeychain = writeKeychain(account: tokenAccount, value: trimmed)
        if savedToKeychain {
            UserDefaults.standard.removeObject(forKey: fallbackTokenKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: fallbackTokenKey)
        }
    }

    static func clearToken() {
        deleteKeychain(account: tokenAccount)
        UserDefaults.standard.removeObject(forKey: fallbackTokenKey)
    }

    static var databaseID: String {
        get {
            let stored = UserDefaults.standard.string(forKey: databaseIDKey) ?? ""
            let cleaned = normalizeDatabaseID(stored)
            return cleaned.isEmpty ? defaultDatabaseID : cleaned
        }
        set {
            let cleaned = normalizeDatabaseID(newValue)
            UserDefaults.standard.set(cleaned.isEmpty ? defaultDatabaseID : cleaned, forKey: databaseIDKey)
        }
    }

    static var databaseWebURL: URL {
        let compact = databaseID.replacingOccurrences(of: "-", with: "")
        return URL(string: "https://www.notion.so/\(compact)") ?? defaultDatabaseWebURL
    }

    static var autoSyncEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: autoSyncKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: autoSyncKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoSyncKey)
        }
    }

    static var lastSyncedAt: Date? {
        get {
            let ts = UserDefaults.standard.double(forKey: lastSyncedAtKey)
            return ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: lastSyncedAtKey)
            } else {
                UserDefaults.standard.removeObject(forKey: lastSyncedAtKey)
            }
        }
    }

    static var syncedFingerprints: Set<String> {
        get {
            Set(UserDefaults.standard.stringArray(forKey: syncedFingerprintsKey) ?? [])
        }
        set {
            UserDefaults.standard.set(Array(newValue), forKey: syncedFingerprintsKey)
        }
    }

    static func clearSyncCache() {
        UserDefaults.standard.removeObject(forKey: syncedFingerprintsKey)
        UserDefaults.standard.removeObject(forKey: lastSyncedAtKey)
    }

    /// Accepts a raw UUID, a 32-char hex ID, or a full Notion URL (including `?v=...`)
    /// and returns a hyphenated Notion UUID (`8-4-4-4-12`).
    static func normalizeDatabaseID(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Strip query string so `?v=<viewID>` doesn't confuse ID extraction
        let withoutQuery = trimmed.components(separatedBy: "?").first ?? trimmed

        // Match hyphenated UUID first
        if let range = withoutQuery.range(
            of: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#,
            options: .regularExpression
        ) {
            return String(withoutQuery[range]).lowercased()
        }

        // Match 32-character hex ID (e.g. from https://app.notion.com/p/44275e778a03817080fec9013626ecc8)
        if let range = withoutQuery.range(
            of: #"[0-9a-fA-F]{32}"#,
            options: .regularExpression
        ) {
            let hex = String(withoutQuery[range]).lowercased()
            let i8 = hex.index(hex.startIndex, offsetBy: 8)
            let i12 = hex.index(hex.startIndex, offsetBy: 12)
            let i16 = hex.index(hex.startIndex, offsetBy: 16)
            let i20 = hex.index(hex.startIndex, offsetBy: 20)
            return "\(hex[..<i8])-\(hex[i8..<i12])-\(hex[i12..<i16])-\(hex[i16..<i20])-\(hex[i20...])"
        }

        return ""
    }

    // MARK: - Keychain Helpers

    @discardableResult
    private static func writeKeychain(account: String, value: String) -> Bool {
        deleteKeychain(account: account)
        guard let data = value.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    private static func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    private static func deleteKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// Syncs Montaigne `Quote` records (Kindle, Substack, and Magazine highlights) to a Notion database
/// using Notion's official REST API (`Notion-Version: 2022-06-28`) with full fingerprint deduplication.
@MainActor
final class NotionSyncService: ObservableObject {
    static let shared = NotionSyncService()

    @Published var isSyncing = false
    @Published var statusMessage = ""
    @Published var lastError: String?
    @Published var syncProgress: Double = 0
    @Published var syncedInRun = 0
    @Published var totalInRun = 0
    @Published var connectedDatabaseTitle: String?

    private static let apiBase = "https://api.notion.com/v1"
    private static let notionVersion = "2022-06-28"

    var isConfigured: Bool {
        NotionKeychainStore.hasToken && !NotionKeychainStore.databaseID.isEmpty
    }

    // MARK: - Connection Test & Database Auto-Discovery

    /// Verifies the stored Notion token can access the configured database and returns its title.
    func testConnection() async -> Bool {
        guard let token = NotionKeychainStore.integrationToken else {
            lastError = "Paste your Notion integration secret first."
            statusMessage = ""
            return false
        }
        let dbID = NotionKeychainStore.databaseID
        guard !dbID.isEmpty else {
            lastError = "Enter a valid Notion database ID or URL."
            statusMessage = ""
            return false
        }

        isSyncing = true
        lastError = nil
        statusMessage = "Checking Notion connection…"
        defer { isSyncing = false }

        do {
            let json = try await performNotionRequest(
                path: "/databases/\(dbID)",
                method: "GET",
                body: nil,
                token: token
            )
            let title = Self.extractDatabaseTitle(from: json) ?? "Montaigne Quotes"
            connectedDatabaseTitle = title
            statusMessage = "Connected to “\(title)” in Notion!"
            return true
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
            return false
        }
    }

    /// Searches Notion for databases shared with this integration (preferring "Montaigne Quotes")
    /// and selects the best match automatically.
    func autoDetectDatabase() async -> Bool {
        guard let token = NotionKeychainStore.integrationToken else {
            lastError = "Paste your Notion integration secret first."
            return false
        }

        isSyncing = true
        lastError = nil
        statusMessage = "Searching shared Notion databases…"
        defer { isSyncing = false }

        do {
            let body: [String: Any] = [
                "filter": ["value": "database", "property": "object"],
                "page_size": 25
            ]
            let json = try await performNotionRequest(
                path: "/search",
                method: "POST",
                body: body,
                token: token
            )
            let results = (json["results"] as? [[String: Any]]) ?? []
            guard !results.isEmpty else {
                lastError = "No databases are shared with this integration yet. Open Montaigne Quotes in Notion → ••• → Connections → add your integration."
                statusMessage = ""
                return false
            }

            let preferred = results.first { db in
                let t = (Self.extractDatabaseTitle(from: db) ?? "").lowercased()
                return t.contains("montaigne") || t.contains("quote")
            } ?? results[0]

            if let rawID = preferred["id"] as? String {
                NotionKeychainStore.databaseID = rawID
                let title = Self.extractDatabaseTitle(from: preferred) ?? "Notion Database"
                connectedDatabaseTitle = title
                statusMessage = "Found “\(title)” and saved its Database ID."
                return true
            }

            lastError = "Found a Notion database, but couldn’t read its ID."
            statusMessage = ""
            return false
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
            return false
        }
    }

    // MARK: - Full Quote Sync (with Remote Fingerprint Deduplication)

    /// Syncs all local `Quote` records to Notion, querying the Notion database first
    /// so quotes already in Notion are never duplicated.
    @discardableResult
    func syncAllQuotes(in context: ModelContext) async -> Int {
        guard !isSyncing else { return 0 }
        guard let token = NotionKeychainStore.integrationToken else {
            lastError = "Add your Notion integration secret first."
            return 0
        }
        let dbID = NotionKeychainStore.databaseID
        guard !dbID.isEmpty else {
            lastError = "Missing Notion database ID."
            return 0
        }

        let descriptor = FetchDescriptor<Quote>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        let localQuotes = (try? context.fetch(descriptor)) ?? []
        guard !localQuotes.isEmpty else {
            statusMessage = "No quotes in Montaigne to sync yet."
            return 0
        }

        isSyncing = true
        lastError = nil
        syncProgress = 0
        syncedInRun = 0
        totalInRun = 0
        statusMessage = "Checking existing quotes in Notion…"

        defer {
            isSyncing = false
        }

        do {
            // 1. Pull all existing fingerprints from Notion so we never duplicate rows
            var remoteFingerprints = try await fetchRemoteFingerprints(databaseID: dbID, token: token)

            // 2. Determine which local quotes still need to be pushed
            let toUpload = localQuotes.filter { quote in
                let fp = quote.dedupFingerprint
                return !remoteFingerprints.contains(fp)
            }

            if toUpload.isEmpty {
                NotionKeychainStore.syncedFingerprints = remoteFingerprints.union(localQuotes.map(\.dedupFingerprint))
                NotionKeychainStore.lastSyncedAt = Date()
                syncProgress = 1.0
                statusMessage = "All \(localQuotes.count) quotes are already synced to Notion."
                return 0
            }

            totalInRun = toUpload.count
            statusMessage = "Syncing 0 of \(toUpload.count) new quotes to Notion…"

            var pushed = 0
            for (index, quote) in toUpload.enumerated() {
                try await createNotionQuotePage(quote: quote, databaseID: dbID, token: token)
                remoteFingerprints.insert(quote.dedupFingerprint)
                pushed += 1
                syncedInRun = pushed
                syncProgress = Double(index + 1) / Double(toUpload.count)
                statusMessage = "Synced \(pushed) of \(toUpload.count) quotes to Notion…"

                // Save incremental cache every 10 quotes in case the user backgrounds the app
                if pushed % 10 == 0 {
                    NotionKeychainStore.syncedFingerprints = remoteFingerprints
                }

                // Respect Notion's ~3 requests/sec sustained rate limit gently on large backfills
                if toUpload.count > 6 {
                    try? await Task.sleep(nanoseconds: 340_000_000)
                }
            }

            NotionKeychainStore.syncedFingerprints = remoteFingerprints
            NotionKeychainStore.lastSyncedAt = Date()
            statusMessage = "Synced \(pushed) new quote\(pushed == 1 ? "" : "s") to Notion (\(localQuotes.count) total)."
            return pushed
        } catch {
            lastError = error.localizedDescription
            if syncedInRun > 0 {
                statusMessage = "Synced \(syncedInRun) quotes before pausing: \(error.localizedDescription)"
            } else {
                statusMessage = ""
            }
            return syncedInRun
        }
    }

    /// Reconciles Notion with Montaigne's cleaned local quotes:
    /// 1. Runs local Kindle partial-note cleanup first.
    /// 2. Archives any Notion rows whose `Location` is a Kindle `- Your Note` / `- Your Bookmark`
    ///    that was collapsed/deleted locally.
    /// 3. Updates the `Note` property on existing Notion highlight rows when Montaigne attached
    ///    collapsed Kindle notes to them.
    /// 4. Pushes any remaining unsynced local quotes.
    @discardableResult
    func syncAndCleanNotion(in context: ModelContext) async -> (archived: Int, updated: Int, added: Int) {
        guard !isSyncing else { return (0, 0, 0) }
        guard let token = NotionKeychainStore.integrationToken else {
            lastError = "Add your Notion integration secret first."
            return (0, 0, 0)
        }
        let dbID = NotionKeychainStore.databaseID
        guard !dbID.isEmpty else {
            lastError = "Missing Notion database ID."
            return (0, 0, 0)
        }

        isSyncing = true
        lastError = nil
        syncProgress = 0
        syncedInRun = 0
        totalInRun = 0
        statusMessage = "Cleaning local Kindle partial notes…"

        defer { isSyncing = false }

        // 1. Clean local SwiftData store first so local quotes are authoritative
        _ = KindleSyncService.shared.cleanKindlePartialNotes(in: context)
        try? context.save()

        let descriptor = FetchDescriptor<Quote>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        let localQuotes = (try? context.fetch(descriptor)) ?? []
        let localByFP = Dictionary(localQuotes.map { ($0.dedupFingerprint, $0) }, uniquingKeysWith: { first, _ in first })

        do {
            statusMessage = "Scanning Notion database for stale partial notes…"
            let remotePages = try await fetchRemotePageSummaries(databaseID: dbID, token: token)

            let toArchive = remotePages.filter { page in
                let locLower = page.location.lowercased()
                let isKindleNoteOrBookmark = locLower.contains("your note") || locLower.contains("your bookmark")
                return isKindleNoteOrBookmark && localByFP[page.fingerprint] == nil
            }

            let toUpdateNote: [(pageID: String, note: String)] = remotePages.compactMap { page in
                guard let local = localByFP[page.fingerprint],
                      !local.note.isEmpty,
                      page.note.trimmingCharacters(in: .whitespacesAndNewlines) != local.note.trimmingCharacters(in: .whitespacesAndNewlines) else {
                    return nil
                }
                return (page.id, local.note)
            }

            let survivingRemoteFPs = Set(
                remotePages
                    .filter { page in !toArchive.contains(where: { $0.id == page.id }) }
                    .map(\.fingerprint)
            )
            let toUpload = localQuotes.filter { !survivingRemoteFPs.contains($0.dedupFingerprint) }

            let totalOps = toArchive.count + toUpdateNote.count + toUpload.count
            totalInRun = totalOps
            if totalOps == 0 {
                NotionKeychainStore.syncedFingerprints = survivingRemoteFPs
                NotionKeychainStore.lastSyncedAt = Date()
                syncProgress = 1.0
                statusMessage = "Notion is already clean and up to date (\(localQuotes.count) quotes)."
                return (0, 0, 0)
            }

            var doneOps = 0
            var archivedCount = 0
            var updatedCount = 0
            var addedCount = 0

            // 2. Archive stale partial-note rows in Notion
            for page in toArchive {
                _ = try await performNotionRequest(
                    path: "/pages/\(page.id)",
                    method: "PATCH",
                    body: ["archived": true],
                    token: token
                )
                archivedCount += 1
                doneOps += 1
                syncedInRun = doneOps
                syncProgress = Double(doneOps) / Double(totalOps)
                statusMessage = "Cleaning partial Kindle notes in Notion (\(archivedCount)/\(toArchive.count))…"
                try? await Task.sleep(nanoseconds: 340_000_000)
            }

            // 3. Attach collapsed final notes onto matching Notion highlights
            for item in toUpdateNote {
                _ = try await performNotionRequest(
                    path: "/pages/\(item.pageID)",
                    method: "PATCH",
                    body: ["properties": ["Note": ["rich_text": Self.richTextChunks(item.note)]]],
                    token: token
                )
                updatedCount += 1
                doneOps += 1
                syncedInRun = doneOps
                syncProgress = Double(doneOps) / Double(totalOps)
                statusMessage = "Attaching notes to highlights (\(updatedCount)/\(toUpdateNote.count))…"
                try? await Task.sleep(nanoseconds: 340_000_000)
            }

            // 4. Upload any remaining new quotes
            var syncedFPs = survivingRemoteFPs
            for quote in toUpload {
                try await createNotionQuotePage(quote: quote, databaseID: dbID, token: token)
                syncedFPs.insert(quote.dedupFingerprint)
                addedCount += 1
                doneOps += 1
                syncedInRun = doneOps
                syncProgress = Double(doneOps) / Double(totalOps)
                statusMessage = "Syncing new quotes (\(addedCount)/\(toUpload.count))…"
                if toUpload.count > 6 {
                    try? await Task.sleep(nanoseconds: 340_000_000)
                }
            }

            NotionKeychainStore.syncedFingerprints = syncedFPs
            NotionKeychainStore.lastSyncedAt = Date()
            statusMessage = "Cleaned \(archivedCount) partial notes, updated \(updatedCount) highlights, added \(addedCount) quotes."
            return (archivedCount, updatedCount, addedCount)
        } catch {
            lastError = error.localizedDescription
            statusMessage = ""
            return (0, 0, 0)
        }
    }

    // MARK: - Incremental Auto-Sync (Triggered on Quote Save / Kindle Import)

    /// Quietly pushes any unsynced quotes (based on the local synced-fingerprint cache)
    /// when auto-sync is enabled. Designed to run after saving a quote or importing Kindle highlights.
    func autoSyncNewQuotesIfEnabled(in context: ModelContext) {
        guard isConfigured, NotionKeychainStore.autoSyncEnabled, !isSyncing else { return }

        Task {
            guard !isSyncing, let token = NotionKeychainStore.integrationToken else { return }
            let dbID = NotionKeychainStore.databaseID
            guard !dbID.isEmpty else { return }

            let descriptor = FetchDescriptor<Quote>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
            let localQuotes = (try? context.fetch(descriptor)) ?? []
            var known = NotionKeychainStore.syncedFingerprints

            let unsynced = localQuotes.filter { !known.contains($0.dedupFingerprint) }
            guard !unsynced.isEmpty else { return }

            // If a big batch arrived (e.g. first-time sync or large Kindle import), do a remote fingerprint check first
            if unsynced.count > 12 {
                _ = await syncAllQuotes(in: context)
                return
            }

            isSyncing = true
            defer { isSyncing = false }

            var pushed = 0
            for quote in unsynced {
                do {
                    try await createNotionQuotePage(quote: quote, databaseID: dbID, token: token)
                    known.insert(quote.dedupFingerprint)
                    pushed += 1
                    if unsynced.count > 3 {
                        try? await Task.sleep(nanoseconds: 340_000_000)
                    }
                } catch {
                    lastError = error.localizedDescription
                    break
                }
            }

            if pushed > 0 {
                NotionKeychainStore.syncedFingerprints = known
                NotionKeychainStore.lastSyncedAt = Date()
                statusMessage = "Auto-synced \(pushed) quote\(pushed == 1 ? "" : "s") to Notion."
            }
        }
    }

    // MARK: - Notion REST API Helpers

    private struct RemotePageSummary {
        let id: String
        let fingerprint: String
        let location: String
        let note: String
    }

    private func fetchRemotePageSummaries(databaseID: String, token: String) async throws -> [RemotePageSummary] {
        var summaries: [RemotePageSummary] = []
        var cursor: String? = nil

        repeat {
            var body: [String: Any] = ["page_size": 100]
            if let cursor {
                body["start_cursor"] = cursor
            }

            let json = try await performNotionRequest(
                path: "/databases/\(databaseID)/query",
                method: "POST",
                body: body,
                token: token
            )

            let results = (json["results"] as? [[String: Any]]) ?? []
            for page in results {
                guard let id = page["id"] as? String,
                      let props = page["properties"] as? [String: Any] else { continue }
                let fp = Self.extractRichTextPlain(props["Fingerprint"]) ?? ""
                let loc = Self.extractRichTextPlain(props["Location"]) ?? ""
                let note = Self.extractRichTextPlain(props["Note"]) ?? ""
                summaries.append(RemotePageSummary(id: id, fingerprint: fp, location: loc, note: note))
            }

            let hasMore = (json["has_more"] as? Bool) ?? false
            cursor = hasMore ? (json["next_cursor"] as? String) : nil
        } while cursor != nil

        return summaries
    }

    private func fetchRemoteFingerprints(databaseID: String, token: String) async throws -> Set<String> {
        var fingerprints: Set<String> = []
        var cursor: String? = nil

        repeat {
            var body: [String: Any] = ["page_size": 100]
            if let cursor {
                body["start_cursor"] = cursor
            }

            let json = try await performNotionRequest(
                path: "/databases/\(databaseID)/query",
                method: "POST",
                body: body,
                token: token
            )

            let results = (json["results"] as? [[String: Any]]) ?? []
            for page in results {
                guard let props = page["properties"] as? [String: Any] else { continue }
                if let fp = Self.extractRichTextPlain(props["Fingerprint"]), !fp.isEmpty {
                    fingerprints.insert(fp)
                }
            }

            let hasMore = (json["has_more"] as? Bool) ?? false
            cursor = hasMore ? (json["next_cursor"] as? String) : nil
        } while cursor != nil

        return fingerprints
    }

    private func createNotionQuotePage(quote: Quote, databaseID: String, token: String) async throws {
        // Short clean title for table/gallery rows (full passage goes into the page body quote blocks)
        let singleLine = quote.text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let titlePreview: String
        if singleLine.count > 180 {
            titlePreview = String(singleLine.prefix(179)) + "…"
        } else {
            titlePreview = singleLine.isEmpty ? "(Untitled Quote)" : singleLine
        }

        var properties: [String: Any] = [
            "Quote": [
                "title": [["text": ["content": titlePreview]]]
            ],
            "Source": [
                "rich_text": Self.richTextChunks(quote.sourceTitle)
            ],
            "Author": [
                "rich_text": Self.richTextChunks(quote.sourceAuthor)
            ],
            "Publication": [
                "rich_text": Self.richTextChunks(quote.publicationName)
            ],
            "Type": [
                "select": ["name": quote.sourceKind.rawValue]
            ],
            "Date": [
                "date": ["start": quote.diaryDayKey]
            ],
            "Fingerprint": [
                "rich_text": Self.richTextChunks(quote.dedupFingerprint)
            ]
        ]

        if !quote.note.isEmpty {
            properties["Note"] = ["rich_text": Self.richTextChunks(quote.note)]
        }

        if let loc = quote.kindleLocation, !loc.isEmpty {
            properties["Location"] = ["rich_text": Self.richTextChunks(loc)]
        }

        if let rawURL = quote.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           (rawURL.lowercased().hasPrefix("https://") || rawURL.lowercased().hasPrefix("http://")) {
            properties["URL"] = ["url": rawURL]
        }

        // Build clean readable page body blocks so inspecting a quote in Notion feels editorial
        var children: [[String: Any]] = []
        for chunk in Self.splitText(quote.text, maxLength: 1900) {
            children.append([
                "object": "block",
                "type": "quote",
                "quote": [
                    "rich_text": [["type": "text", "text": ["content": chunk]]]
                ]
            ])
        }

        if !quote.note.isEmpty {
            for chunk in Self.splitText(quote.note, maxLength: 1900) {
                children.append([
                    "object": "block",
                    "type": "callout",
                    "callout": [
                        "icon": ["type": "emoji", "emoji": "📝"],
                        "rich_text": [["type": "text", "text": ["content": chunk]]]
                    ]
                ])
            }
        }

        var attributionParts: [String] = []
        if !quote.sourceAuthor.isEmpty { attributionParts.append(quote.sourceAuthor) }
        if !quote.sourceTitle.isEmpty { attributionParts.append(quote.sourceTitle) }
        if !quote.publicationName.isEmpty && quote.publicationName != quote.sourceTitle {
            attributionParts.append(quote.publicationName)
        }
        if let loc = quote.kindleLocation, !loc.isEmpty {
            attributionParts.append(loc)
        }
        if !attributionParts.isEmpty {
            children.append([
                "object": "block",
                "type": "paragraph",
                "paragraph": [
                    "rich_text": [[
                        "type": "text",
                        "text": ["content": "— " + attributionParts.joined(separator: " · ")],
                        "annotations": ["italic": true, "color": "gray"]
                    ]]
                ]
            ])
        }

        var payload: [String: Any] = [
            "parent": ["database_id": databaseID],
            "properties": properties,
            "children": children
        ]

        // Attach book/magazine cover artwork if it's a public HTTPS image URL
        if let cover = quote.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           cover.lowercased().hasPrefix("https://") {
            payload["cover"] = [
                "type": "external",
                "external": ["url": cover]
            ]
        }

        _ = try await performNotionRequest(
            path: "/pages",
            method: "POST",
            body: payload,
            token: token
        )
    }

    private func performNotionRequest(
        path: String,
        method: String,
        body: [String: Any]?,
        token: String,
        attempt: Int = 0
    ) async throws -> [String: Any] {
        guard let url = URL(string: Self.apiBase + path) else {
            throw NotionSyncError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.notionVersion, forHTTPHeaderField: "Notion-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NotionSyncError.network("Unexpected response from Notion.")
        }

        // Handle Notion rate limiting gracefully with Retry-After
        if http.statusCode == 429 && attempt < 3 {
            let retryAfterStr = http.value(forHTTPHeaderField: "Retry-After") ?? "1.5"
            let delay = max(1.0, Double(retryAfterStr) ?? 1.5)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            return try await performNotionRequest(
                path: path,
                method: method,
                body: body,
                token: token,
                attempt: attempt + 1
            )
        }

        let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]

        guard (200...299).contains(http.statusCode) else {
            let apiMessage = (parsed["message"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            switch http.statusCode {
            case 401:
                throw NotionSyncError.unauthorized
            case 404:
                throw NotionSyncError.databaseNotShared
            default:
                throw NotionSyncError.api(statusCode: http.statusCode, message: apiMessage)
            }
        }

        return parsed
    }

    // MARK: - JSON & Text Helpers

    private static func extractDatabaseTitle(from json: [String: Any]) -> String? {
        guard let titleArr = json["title"] as? [[String: Any]] else { return nil }
        let joined = titleArr.compactMap { $0["plain_text"] as? String }.joined()
        return joined.isEmpty ? nil : joined
    }

    private static func extractRichTextPlain(_ property: Any?) -> String? {
        guard let dict = property as? [String: Any],
              let arr = dict["rich_text"] as? [[String: Any]] else { return nil }
        return arr.compactMap { $0["plain_text"] as? String }.joined()
    }

    private static func richTextChunks(_ text: String) -> [[String: Any]] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return splitText(trimmed, maxLength: 1900).map { chunk in
            ["text": ["content": chunk]]
        }
    }

    private static func splitText(_ text: String, maxLength: Int) -> [String] {
        guard text.count > maxLength else { return [text] }
        var chunks: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: maxLength, limitedBy: text.endIndex) ?? text.endIndex
            chunks.append(String(text[start..<end]))
            start = end
        }
        return chunks
    }
}

enum NotionSyncError: LocalizedError {
    case invalidURL
    case unauthorized
    case databaseNotShared
    case network(String)
    case api(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Notion API URL."
        case .unauthorized:
            return "Notion rejected the integration token (401). Double-check your secret from notion.so/profile/integrations."
        case .databaseNotShared:
            return "Montaigne can’t see that database yet. Open Montaigne Quotes in Notion → tap ••• → Connections → add your integration."
        case .network(let msg):
            return msg
        case .api(let code, let msg):
            return "Notion API error (\(code)): \(msg)"
        }
    }
}
