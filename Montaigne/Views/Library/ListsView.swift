import SwiftData
import SwiftUI

/// Celine Nguyen's Lists tab: user-curated collections of saved links/articles
/// (magazines, Substacks, and longform essays — e.g. "To read", "Research for next newsletter",
/// "Best essays and poems of 2026"), with optional commentary note bubbles on each link.
struct ListsView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ReadingList.updatedAt, order: .reverse) private var lists: [ReadingList]
    @Query private var allArticles: [Article]

    @State private var showingNewListSheet = false
    @State private var editingList: ReadingList?

    private var articlesByID: [UUID: Article] {
        Dictionary(uniqueKeysWithValues: allArticles.map { ($0.id, $0) })
    }

    private var orderedLists: [ReadingList] {
        ReadingListManager.sortedForPicker(lists)
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    headerRow

                    if orderedLists.isEmpty {
                        emptyListsView
                    } else {
                        LazyVStack(spacing: 14) {
                            ForEach(orderedLists) { list in
                                NavigationLink {
                                    ReadingListDetailView(list: list)
                                } label: {
                                    listRowCard(list)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        editingList = list
                                    } label: {
                                        Label("Edit List", systemImage: "pencil")
                                    }

                                    Button(role: .destructive) {
                                        modelContext.delete(list)
                                        try? modelContext.save()
                                    } label: {
                                        Label("Delete List", systemImage: "trash")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 108)
            }
            .background(AppTheme.paperBackground.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                seedDefaultListIfNeeded()
            }
            .sheet(isPresented: $showingNewListSheet) {
                EditReadingListSheet(existingList: nil)
            }
            .sheet(item: $editingList) { list in
                EditReadingListSheet(existingList: list)
            }
        }
    }

    private var headerRow: some View {
        HStack {
            Text("Lists")
                .font(AppTheme.uiTitle(32, weight: .bold))
                .foregroundStyle(AppTheme.primaryInk)

            Spacer()

            GlassCircleButton(systemName: "plus", size: 38, iconSize: 16) {
                showingNewListSheet = true
            }
            .accessibilityLabel("Create New List")
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
    }

    private func listRowCard(_ list: ReadingList) -> some View {
        let resolvedArticles = list.articleIDs.compactMap { articlesByID[$0] }
        let covers = resolvedArticles.compactMap { $0.coverImageURL ?? $0.issue?.coverImageURL }.filter { !$0.isEmpty }

        return HStack(spacing: 14) {
            listThumbnailCollage(covers: Array(covers.prefix(4)))

            VStack(alignment: .leading, spacing: 4) {
                Text(list.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(AppTheme.primaryInk)
                    .lineLimit(2)

                if !list.subtitle.isEmpty {
                    Text(list.subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(AppTheme.secondaryInk)
                        .lineLimit(1)
                }

                Text("\(resolvedArticles.count) link\(resolvedArticles.count == 1 ? "" : "s"), updated \(DateFormatters.shortDate.string(from: list.updatedAt))")
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.secondaryInk)
            }

            Spacer(minLength: 0)

            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(AppTheme.tertiaryInk)
        }
        .padding(14)
        .background(AppTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(AppTheme.subtleBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.04), radius: 10, y: 3)
    }

    @ViewBuilder
    private func listThumbnailCollage(covers: [String]) -> some View {
        if covers.isEmpty {
            RoundedRectangle(cornerRadius: 12)
                .fill(AppTheme.subtleSurface)
                .frame(width: 58, height: 58)
                .overlay {
                    Image(systemName: "list.bullet.rectangle.portrait")
                        .font(.title3)
                        .foregroundStyle(AppTheme.secondaryInk)
                }
        } else if covers.count == 1 {
            MontaigneCoverImage(urlString: covers[0]) {
                AppTheme.subtleSurface
            }
            .frame(width: 58, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        } else {
            let grid = Array(repeating: GridItem(.fixed(28), spacing: 2), count: 2)
            LazyVGrid(columns: grid, spacing: 2) {
                ForEach(0..<4, id: \.self) { idx in
                    if idx < covers.count {
                        MontaigneCoverImage(urlString: covers[idx]) {
                            AppTheme.subtleSurface
                        }
                        .frame(width: 28, height: 28)
                        .clipped()
                    } else {
                        AppTheme.subtleSurface
                            .frame(width: 28, height: 28)
                    }
                }
            }
            .frame(width: 58, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private var emptyListsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "list.bullet.rectangle.portrait")
                .font(.system(size: 36))
                .foregroundStyle(AppTheme.tertiaryInk)
            Text("No lists yet")
                .font(AppTheme.uiTitle(18, weight: .semibold))
                .foregroundStyle(AppTheme.primaryInk)
            Text("Create lists like “To read” or “Best of 2026” to collect articles, Substacks, and links.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.secondaryInk)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 72)
    }

    private func seedDefaultListIfNeeded() {
        ReadingListManager.seedDefaultListIfNeeded(in: modelContext)
    }
}

// MARK: - Single Curated List Page (matching dev.montaigne.fyi/@celine lists)

struct ReadingListDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Bindable var list: ReadingList
    @Query(sort: \Article.savedAt, order: .reverse) private var allArticles: [Article]

    @State private var showingPickerSheet = false
    @State private var showingEditListSheet = false
    @State private var editingNoteArticle: Article?

    private var resolvedArticles: [Article] {
        let map = Dictionary(uniqueKeysWithValues: allArticles.map { ($0.id, $0) })
        return list.articleIDs.compactMap { map[$0] }
    }

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.paperBackground.ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    // Editorial header matching Celine's public list page
                    VStack(alignment: .leading, spacing: 6) {
                        Text(list.title)
                            .font(AppTheme.uiTitle(30, weight: .bold))
                            .foregroundStyle(AppTheme.primaryInk)

                        Text("\(resolvedArticles.count) link\(resolvedArticles.count == 1 ? "" : "s")")
                            .font(.system(size: 15))
                            .foregroundStyle(AppTheme.secondaryInk)

                        if !list.subtitle.isEmpty {
                            Text(list.subtitle)
                                .font(.system(size: 15))
                                .foregroundStyle(AppTheme.secondaryInk)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 64)

                    if resolvedArticles.isEmpty {
                        VStack(spacing: 12) {
                            Text("No links in this list yet")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(AppTheme.primaryInk)
                            Text("Tap + above to add saved articles, or choose “Add to List” from any magazine piece, Substack post, or saved link.")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.secondaryInk)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 36)
                            Button {
                                showingPickerSheet = true
                            } label: {
                                Label("Add Links", systemImage: "plus")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AppTheme.primaryInk)
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 52)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 20) {
                            ForEach(Array(resolvedArticles.enumerated()), id: \.element.id) { idx, article in
                                VStack(alignment: .leading, spacing: 10) {
                                    NavigationLink {
                                        ArticleReaderView(
                                            article: article,
                                            queue: resolvedArticles,
                                            queueName: list.title
                                        )
                                    } label: {
                                        linkCardRow(article)
                                    }
                                    .buttonStyle(.plain)

                                    if let note = article.userNote?.trimmingCharacters(in: .whitespacesAndNewlines),
                                       !note.isEmpty {
                                        Text(note)
                                            .font(.system(size: 14))
                                            .foregroundStyle(AppTheme.primaryInk.opacity(0.85))
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 10)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(AppTheme.subtleSurface)
                                            .clipShape(RoundedRectangle(cornerRadius: 12))
                                            .onTapGesture {
                                                editingNoteArticle = article
                                            }
                                    }
                                }
                                .contextMenu {
                                    Button {
                                        editingNoteArticle = article
                                    } label: {
                                        Label(
                                            (article.userNote?.isEmpty == false) ? "Edit Note" : "Add Note",
                                            systemImage: "note.text"
                                        )
                                    }

                                    if idx > 0 {
                                        Button {
                                            moveArticle(at: idx, by: -1)
                                        } label: {
                                            Label("Move Up", systemImage: "arrow.up")
                                        }
                                    }

                                    if idx < resolvedArticles.count - 1 {
                                        Button {
                                            moveArticle(at: idx, by: 1)
                                        } label: {
                                            Label("Move Down", systemImage: "arrow.down")
                                        }
                                    }

                                    Divider()

                                    Button(role: .destructive) {
                                        withAnimation {
                                            list.remove(article.id)
                                            try? modelContext.save()
                                        }
                                    } label: {
                                        Label("Remove from List", systemImage: "minus.circle")
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
                .padding(.bottom, 110)
            }

            // Floating top bar
            HStack {
                GlassCircleButton(systemName: "chevron.left", size: 40, iconSize: 16) {
                    dismiss()
                }
                Spacer()
                HStack(spacing: 10) {
                    GlassCircleButton(systemName: "plus", size: 40, iconSize: 16) {
                        showingPickerSheet = true
                    }
                    .accessibilityLabel("Add Links to List")

                    Menu {
                        Button {
                            showingEditListSheet = true
                        } label: {
                            Label("Edit Title & Subtitle", systemImage: "pencil")
                        }
                        Divider()
                        Button(role: .destructive) {
                            modelContext.delete(list)
                            try? modelContext.save()
                            dismiss()
                        } label: {
                            Label("Delete List", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(AppTheme.primaryInk)
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                            .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
        }
        .toolbar(.hidden, for: .navigationBar)
        .enableSwipeBack()
        .sheet(isPresented: $showingPickerSheet) {
            PickArticlesForListSheet(list: list)
        }
        .sheet(isPresented: $showingEditListSheet) {
            EditReadingListSheet(existingList: list)
        }
        .sheet(item: $editingNoteArticle) { article in
            EditArticleNoteSheet(article: article)
        }
    }

    private func linkCardRow(_ article: Article) -> some View {
        HStack(alignment: .top, spacing: 14) {
            MontaigneCoverImage(urlString: article.coverImageURL ?? article.issue?.coverImageURL) {
                LinearGradient(
                    colors: [
                        Color(hex: article.keyColorHex).opacity(0.72),
                        Color(hex: article.keyColorHex).opacity(0.38)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay {
                    Image(systemName: "link")
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 3) {
                Text(article.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AppTheme.primaryInk)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 4) {
                    Text(!article.author.isEmpty ? article.author : article.publicationName)
                    if let date = article.publishedAt ?? article.savedAt {
                        Text(", \(DateFormatters.shortDate.string(from: date))")
                    }
                }
                .font(.system(size: 14))
                .foregroundStyle(AppTheme.secondaryInk)
                .lineLimit(1)

                FormattedSourceURLLine(urlString: article.url)
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private func moveArticle(at resolvedIndex: Int, by offset: Int) {
        let items = resolvedArticles
        let targetIndex = resolvedIndex + offset
        guard targetIndex >= 0 && targetIndex < items.count else { return }
        var orderedIDs = items.map(\.id)
        let moved = orderedIDs.remove(at: resolvedIndex)
        orderedIDs.insert(moved, at: targetIndex)
        list.articleIDs = orderedIDs
        list.updatedAt = Date()
        try? modelContext.save()
    }
}

// MARK: - Reusable Sheets: Create/Edit List, Add Article to Lists, Pick Articles, Edit Note

struct EditReadingListSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let existingList: ReadingList?
    @State private var title: String
    @State private var subtitle: String

    init(existingList: ReadingList?) {
        self.existingList = existingList
        _title = State(initialValue: existingList?.title ?? "")
        _subtitle = State(initialValue: existingList?.subtitle ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("List Details") {
                    TextField("Title (e.g. Best essays of 2026)", text: $title)
                    TextField("Subtitle (optional)", text: $subtitle)
                }
            }
            .navigationTitle(existingList == nil ? "New List" : "Edit List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanSub = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !cleanTitle.isEmpty else { return }
                        if let existingList {
                            existingList.title = cleanTitle
                            existingList.subtitle = cleanSub
                            existingList.updatedAt = Date()
                        } else {
                            let created = ReadingList(title: cleanTitle, subtitle: cleanSub)
                            modelContext.insert(created)
                        }
                        try? modelContext.save()
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// Reusable sheet to add, remove, or move a single `Article` across any of the user's Lists.
struct AddToListSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ReadingList.updatedAt, order: .reverse) private var lists: [ReadingList]

    let article: Article
    @State private var newListTitle = ""

    private var orderedLists: [ReadingList] {
        ReadingListManager.sortedForPicker(lists)
    }

    private var toReadList: ReadingList? {
        orderedLists.first(where: \.isDefaultToRead)
    }

    private var isInToRead: Bool {
        toReadList?.contains(article.id) ?? false
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        MontaigneCoverImage(urlString: article.coverImageURL ?? article.issue?.coverImageURL) {
                            LinearGradient(
                                colors: [
                                    Color(hex: article.keyColorHex).opacity(0.72),
                                    Color(hex: article.keyColorHex).opacity(0.38)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            .overlay {
                                Image(systemName: "doc.text")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        }
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(article.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(AppTheme.primaryInk)
                                .lineLimit(2)
                            Text(!article.author.isEmpty ? "\(article.author) · \(article.publicationName)" : article.publicationName)
                                .font(.caption)
                                .foregroundStyle(AppTheme.secondaryInk)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    ForEach(orderedLists) { list in
                        let included = list.contains(article.id)
                        HStack(spacing: 10) {
                            Button {
                                if included {
                                    ReadingListManager.remove(article, from: list, in: modelContext)
                                } else {
                                    ReadingListManager.add(article, to: list, in: modelContext)
                                }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(list.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(AppTheme.primaryInk)
                                        Text("\(list.articleIDs.count) link\(list.articleIDs.count == 1 ? "" : "s")")
                                            .font(.caption)
                                            .foregroundStyle(AppTheme.secondaryInk)
                                    }
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if isInToRead && !list.isDefaultToRead && !included, let toRead = toReadList {
                                Button {
                                    ReadingListManager.remove(article, from: toRead, in: modelContext)
                                    ReadingListManager.add(article, to: list, in: modelContext)
                                    dismiss()
                                } label: {
                                    Text("Move")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(AppTheme.primaryInk)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(AppTheme.subtleSurface, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }

                            Button {
                                if included {
                                    ReadingListManager.remove(article, from: list, in: modelContext)
                                } else {
                                    ReadingListManager.add(article, to: list, in: modelContext)
                                }
                            } label: {
                                Image(systemName: included ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 20))
                                    .foregroundStyle(included ? AppTheme.primaryInk : AppTheme.tertiaryInk)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } header: {
                    Text("Your Lists")
                }

                Section("Create New List") {
                    HStack {
                        TextField("New list name…", text: $newListTitle)
                            .submitLabel(.done)
                            .onSubmit { createAndAddList() }
                        Button("Create") {
                            createAndAddList()
                        }
                        .disabled(newListTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle("Add to List")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                ReadingListManager.seedDefaultListIfNeeded(in: modelContext)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func createAndAddList() {
        let clean = newListTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let created = ReadingList(title: clean)
        modelContext.insert(created)
        ReadingListManager.add(article, to: created, in: modelContext)
        newListTitle = ""
    }
}

/// Multi-select articles from a specific `IssuePlaylist` to add into "To read" or any other list.
struct PickIssueArticlesForListSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ReadingList.updatedAt, order: .reverse) private var lists: [ReadingList]

    let issue: IssuePlaylist
    @State private var selectedListID: UUID?
    @State private var newListTitle = ""
    @State private var showingNewListField = false

    private var orderedLists: [ReadingList] {
        ReadingListManager.sortedForPicker(lists)
    }

    private var activeList: ReadingList? {
        if let id = selectedListID, let found = orderedLists.first(where: { $0.id == id }) {
            return found
        }
        return orderedLists.first
    }

    private var issueArticles: [Article] {
        issue.sortedArticles
    }

    private var unreadArticles: [Article] {
        issueArticles.filter { !$0.isRead }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let target = activeList {
                        HStack {
                            Text("Destination")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.secondaryInk)
                            Spacer()
                            Menu {
                                ForEach(orderedLists) { list in
                                    Button {
                                        selectedListID = list.id
                                    } label: {
                                        if list.id == target.id {
                                            Label(list.title, systemImage: "checkmark")
                                        } else {
                                            Text(list.title)
                                        }
                                    }
                                }
                                Divider()
                                Button {
                                    withAnimation { showingNewListField = true }
                                } label: {
                                    Label("New List…", systemImage: "plus")
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Text(target.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.primaryInk)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(AppTheme.secondaryInk)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(AppTheme.subtleSurface, in: Capsule())
                            }
                        }
                    }

                    if showingNewListField {
                        HStack {
                            TextField("New list name…", text: $newListTitle)
                                .submitLabel(.done)
                                .onSubmit { createNewList() }
                            Button("Create") { createNewList() }
                                .disabled(newListTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }

                if let target = activeList {
                    Section {
                        ForEach(issueArticles) { article in
                            let included = target.contains(article.id)
                            Button {
                                if included {
                                    ReadingListManager.remove(article, from: target, in: modelContext)
                                } else {
                                    ReadingListManager.add(article, to: target, in: modelContext)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(article.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(article.isRead ? AppTheme.secondaryInk : AppTheme.primaryInk)
                                            .lineLimit(2)
                                        if !article.author.isEmpty {
                                            Text(article.author)
                                                .font(.caption)
                                                .foregroundStyle(AppTheme.secondaryInk)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: included ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 20))
                                        .foregroundStyle(included ? AppTheme.primaryInk : AppTheme.tertiaryInk)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        HStack {
                            Text(issue.publication?.name ?? issue.title)
                            Spacer()
                            let bulkCandidates = unreadArticles.isEmpty ? issueArticles : unreadArticles
                            let allBulkIncluded = !bulkCandidates.isEmpty && bulkCandidates.allSatisfy { target.contains($0.id) }
                            Button(allBulkIncluded ? "Remove All" : (unreadArticles.isEmpty ? "Add All" : "Add All Unread")) {
                                if allBulkIncluded {
                                    for art in bulkCandidates {
                                        ReadingListManager.remove(art, from: target, in: modelContext)
                                    }
                                } else {
                                    for art in bulkCandidates {
                                        ReadingListManager.add(art, to: target, in: modelContext)
                                    }
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .textCase(nil)
                        }
                    }
                }
            }
            .navigationTitle("Add Articles to List")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                let toRead = ReadingListManager.ensureToReadList(in: modelContext)
                if selectedListID == nil {
                    selectedListID = toRead.id
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func createNewList() {
        let clean = newListTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let created = ReadingList(title: clean)
        modelContext.insert(created)
        try? modelContext.save()
        selectedListID = created.id
        newListTitle = ""
        withAnimation { showingNewListField = false }
    }
}

/// Pick articles from all publications or your library to add to a specific `ReadingList`.
struct PickArticlesForListSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Article.publishedAt, order: .reverse) private var allArticles: [Article]

    enum Scope: String, CaseIterable {
        case all = "All Publications"
        case library = "Library"
    }

    @Bindable var list: ReadingList
    @State private var scope: Scope = .all
    @State private var searchText = ""

    private var candidates: [Article] {
        let base: [Article]
        switch scope {
        case .all:
            base = allArticles.sorted {
                ($0.publishedAt ?? $0.savedAt ?? .distantPast) > ($1.publishedAt ?? $1.savedAt ?? .distantPast)
            }
        case .library:
            base = allArticles
                .filter { $0.isSaved || $0.isInProgress || $0.isRead }
                .sorted {
                    ($0.savedAt ?? $0.publishedAt ?? .distantPast) > ($1.savedAt ?? $1.publishedAt ?? .distantPast)
                }
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return Array(base.prefix(120)) }
        return base.filter {
            $0.title.lowercased().contains(q)
                || $0.author.lowercased().contains(q)
                || $0.publicationName.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Source", selection: $scope) {
                        ForEach(Scope.allCases, id: \.self) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                Section {
                    ForEach(candidates) { article in
                        let included = list.contains(article.id)
                        Button {
                            if included {
                                ReadingListManager.remove(article, from: list, in: modelContext)
                            } else {
                                ReadingListManager.add(article, to: list, in: modelContext)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(article.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(AppTheme.primaryInk)
                                        .lineLimit(2)
                                    HStack(spacing: 4) {
                                        Text(article.publicationName)
                                        if !article.author.isEmpty {
                                            Text("· \(article.author)")
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                                    .lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: included ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 20))
                                    .foregroundStyle(included ? AppTheme.primaryInk : AppTheme.tertiaryInk)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search stories, authors, or publications")
            .navigationTitle("Add to \(list.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - One-Tap "To read" Button, Toast Banner & Membership Badges

struct ListQuickActionToast: Equatable {
    let id = UUID()
    let article: Article
    let outcome: ReadingListManager.QuickToggleOutcome

    static func == (lhs: ListQuickActionToast, rhs: ListQuickActionToast) -> Bool {
        lhs.id == rhs.id
    }
}

/// Floating Liquid Glass confirmation pill shown after one-tap adding/removing "To read",
/// with a direct "Change" button to send the article to any other list.
struct ListActionToastBanner: View {
    let toast: ListQuickActionToast
    let onChangeLists: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: toast.outcome.isAdded ? "bookmark.fill" : "bookmark.slash")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AppTheme.primaryInk)

            Text(toast.outcome.message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(AppTheme.primaryInk)
                .lineLimit(1)

            Divider()
                .frame(height: 14)

            Button {
                onChangeLists()
            } label: {
                Text("Change")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AppTheme.primaryInk)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("toast_change_list")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.70), lineWidth: 0.8))
        .shadow(color: .black.opacity(0.14), radius: 14, y: 5)
    }
}

/// One-tap button to add/remove an article from "To read", with long-press menu to send directly
/// to any other list (and automatic list-picker open if already filed in custom lists).
struct ArticleQuickListButton: View {
    @Environment(\.modelContext) private var modelContext

    enum Style {
        case row
        case glassCircle(size: CGFloat = 38)
    }

    let article: Article
    let lists: [ReadingList]
    var style: Style = .row
    var onQuickToggled: (ReadingListManager.QuickToggleOutcome) -> Void
    var onOpenListPicker: () -> Void

    private var orderedLists: [ReadingList] {
        ReadingListManager.sortedForPicker(lists)
    }

    private var containingLists: [ReadingList] {
        ReadingListManager.listsContaining(article.id, in: lists)
    }

    private var isInAnyList: Bool {
        !containingLists.isEmpty
    }

    private var isInCustomList: Bool {
        containingLists.contains { !$0.isDefaultToRead }
    }

    private var symbolName: String {
        isInAnyList ? "bookmark.fill" : "bookmark"
    }

    private var accessibilityText: String {
        if containingLists.isEmpty {
            return "Add to To read"
        }
        let names = containingLists.map(\.title).joined(separator: ", ")
        return "In lists: \(names)"
    }

    var body: some View {
        Button {
            handleTap()
        } label: {
            buttonLabel
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityText)
        .accessibilityIdentifier("quick_list_button")
        .contextMenu {
            ForEach(orderedLists) { list in
                let included = list.contains(article.id)
                Button {
                    if included {
                        ReadingListManager.remove(article, from: list, in: modelContext)
                    } else {
                        ReadingListManager.add(article, to: list, in: modelContext)
                    }
                } label: {
                    Label(list.title, systemImage: included ? "checkmark.circle.fill" : "circle")
                }
            }

            Divider()

            Button {
                onOpenListPicker()
            } label: {
                Label("Manage Lists / New List…", systemImage: "list.bullet.rectangle.portrait")
            }
        }
    }

    @ViewBuilder
    private var buttonLabel: some View {
        switch style {
        case .row:
            ZStack(alignment: .topTrailing) {
                Image(systemName: symbolName)
                    .font(.system(size: 16, weight: isInAnyList ? .semibold : .regular))
                    .foregroundStyle(isInAnyList ? AppTheme.primaryInk : AppTheme.secondaryInk)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())

                if containingLists.count > 1 {
                    Text("\(containingLists.count)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AppTheme.paperBackground)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(AppTheme.primaryInk, in: Capsule())
                        .offset(x: 2, y: 1)
                }
            }
        case .glassCircle(let size):
            ZStack(alignment: .topTrailing) {
                Image(systemName: symbolName)
                    .font(.system(size: 15, weight: isInAnyList ? .semibold : .medium))
                    .foregroundStyle(AppTheme.primaryInk)
                    .frame(width: size, height: size)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 3)

                if containingLists.count > 1 {
                    Text("\(containingLists.count)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AppTheme.paperBackground)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(AppTheme.primaryInk, in: Capsule())
                        .offset(x: 3, y: -2)
                }
            }
        }
    }

    private func handleTap() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if isInCustomList {
            onOpenListPicker()
        } else {
            let outcome = ReadingListManager.toggleToRead(for: article, in: modelContext)
            onQuickToggled(outcome)
        }
    }
}

/// Subtle inline caption showing which list(s) an article belongs to (e.g. `To read` or `Best of 2026`).
struct ArticleListMembershipBadge: View {
    let lists: [ReadingList]

    var body: some View {
        if !lists.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "bookmark.fill")
                    .font(.system(size: 9))
                Text(labelText)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(AppTheme.primaryInk.opacity(0.72))
        }
    }

    private var labelText: String {
        if lists.count == 1 {
            return lists[0].title
        }
        return "\(lists[0].title) +\(lists.count - 1)"
    }
}

/// Edit the optional commentary/excerpt note bubble shown beneath a link in Lists & Library.
struct EditArticleNoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Bindable var article: Article
    @State private var noteText: String

    init(article: Article) {
        self.article = article
        _noteText = State(initialValue: article.userNote ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Note") {
                    TextEditor(text: $noteText)
                        .frame(minHeight: 110)
                }
                Section {
                    Text(article.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Link Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let cleaned = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
                        article.userNote = cleaned.isEmpty ? nil : cleaned
                        try? modelContext.save()
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
