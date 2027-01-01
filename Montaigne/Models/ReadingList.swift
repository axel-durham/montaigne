import Foundation
import SwiftData

/// A user-curated List of saved Links / Articles (e.g. "To read", "Research for next newsletter",
/// "Best essays and poems of 2026"), matching Celine Nguyen's Montaigne Lists.
/// Preserves exact insertion/curation order via `articleIDs` and allows any article to belong to multiple lists.
@Model
final class ReadingList {
    @Attribute(.unique) var id: UUID
    var title: String
    var subtitle: String
    var createdAt: Date
    var updatedAt: Date
    var articleIDs: [UUID]

    init(
        id: UUID = UUID(),
        title: String,
        subtitle: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        articleIDs: [UUID] = []
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.articleIDs = articleIDs
    }

    func contains(_ articleID: UUID) -> Bool {
        articleIDs.contains(articleID)
    }

    func add(_ articleID: UUID) {
        guard !articleIDs.contains(articleID) else { return }
        articleIDs.append(articleID)
        updatedAt = Date()
    }

    func remove(_ articleID: UUID) {
        if articleIDs.contains(articleID) {
            articleIDs.removeAll { $0 == articleID }
            updatedAt = Date()
        }
    }

    static let defaultToReadTitle = "To read"

    var isDefaultToRead: Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == Self.defaultToReadTitle.lowercased()
    }
}

/// Shared helpers for seeding "To read", one-tap quick-saving, and list membership queries.
@MainActor
enum ReadingListManager {
    nonisolated static let defaultToReadTitle = ReadingList.defaultToReadTitle

    enum QuickToggleOutcome: Equatable {
        case added(listTitle: String)
        case removed(listTitle: String)

        var message: String {
            switch self {
            case .added(let title): return "Added to \"\(title)\""
            case .removed(let title): return "Removed from \"\(title)\""
            }
        }

        var isAdded: Bool {
            if case .added = self { return true }
            return false
        }
    }

    static func seedDefaultListIfNeeded(in context: ModelContext) {
        let count = (try? context.fetchCount(FetchDescriptor<ReadingList>())) ?? 0
        guard count == 0 else { return }
        let starter = ReadingList(title: defaultToReadTitle, subtitle: "")
        context.insert(starter)
        try? context.save()
    }

    @discardableResult
    static func ensureToReadList(in context: ModelContext) -> ReadingList {
        let all = (try? context.fetch(FetchDescriptor<ReadingList>())) ?? []
        if let existing = all.first(where: { $0.isDefaultToRead }) {
            return existing
        }
        let created = ReadingList(title: defaultToReadTitle, subtitle: "")
        context.insert(created)
        try? context.save()
        return created
    }

    @discardableResult
    static func add(_ article: Article, to list: ReadingList, in context: ModelContext) -> Bool {
        let wasIncluded = list.contains(article.id)
        list.add(article.id)
        article.isSaved = true
        if article.savedAt == nil {
            article.savedAt = Date()
        }
        DiaryManager.recordArticleSaved(article, in: context)
        try? context.save()
        return !wasIncluded
    }

    static func remove(_ article: Article, from list: ReadingList, in context: ModelContext) {
        list.remove(article.id)
        try? context.save()
    }

    @discardableResult
    static func toggleToRead(for article: Article, in context: ModelContext) -> QuickToggleOutcome {
        let toRead = ensureToReadList(in: context)
        if toRead.contains(article.id) {
            toRead.remove(article.id)
            try? context.save()
            return .removed(listTitle: toRead.title)
        } else {
            add(article, to: toRead, in: context)
            return .added(listTitle: toRead.title)
        }
    }

    static func sortedForPicker(_ lists: [ReadingList]) -> [ReadingList] {
        lists.sorted { lhs, rhs in
            if lhs.isDefaultToRead != rhs.isDefaultToRead {
                return lhs.isDefaultToRead
            }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    static func listsContaining(_ articleID: UUID, in lists: [ReadingList]) -> [ReadingList] {
        sortedForPicker(lists).filter { $0.contains(articleID) }
    }

    static func allListedArticleIDs(in context: ModelContext) -> Set<UUID> {
        let lists = (try? context.fetch(FetchDescriptor<ReadingList>())) ?? []
        var ids = Set<UUID>()
        for list in lists {
            ids.formUnion(list.articleIDs)
        }
        return ids
    }
}
