import SwiftData
import SwiftUI

/// Daily Diary Entry sheet featuring:
/// - Translucent k-means gradient background derived from the day's chosen cover artwork
/// - Cover image selector when multiple articles or books were logged that day
/// - Saved Quotes, Saved Essays, and Kindle / Goodreads / Margins Book Reading Activity
struct DiaryDayDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Bindable var entry: DiaryEntry

    @Query(sort: \Article.savedAt, order: .reverse) private var allArticles: [Article]
    @Query(sort: \Quote.createdAt, order: .reverse) private var allQuotes: [Quote]
    @Query(sort: \BookReadingActivity.activityDate, order: .reverse) private var allBookActivities: [BookReadingActivity]

    @State private var editingActivity: BookReadingActivity?
    @State private var showingAddBookSheet = false

    private var dayArticles: [Article] {
        let idSet = Set(entry.savedArticleIDs)
        return allArticles.filter { idSet.contains($0.id) }
    }

    private var dayQuotes: [Quote] {
        let idSet = Set(entry.savedQuoteIDs)
        return allQuotes.filter { idSet.contains($0.id) || $0.diaryDayKey == entry.dayKey }
    }

    private var dayBookActivities: [BookReadingActivity] {
        let idSet = Set(entry.loggedBookActivityIDs)
        return allBookActivities.filter { idSet.contains($0.id) || $0.diaryDayKey == entry.dayKey }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [
                        Color(hex: entry.primaryColorHex).opacity(0.28),
                        Color(hex: entry.secondaryColorHex).opacity(0.14),
                        AppTheme.paperBackground
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        headerCoverSection

                        if entry.availableCoverImageURLs.count > 1 {
                            coverPickerStrip
                        }

                        if !dayQuotes.isEmpty {
                            quotesSection
                        }

                        if !dayBookActivities.isEmpty {
                            bookActivitySection
                        }

                        if !dayArticles.isEmpty {
                            articlesSection
                        }
                    }
                    .padding(20)
                }
            }
            .navigationTitle(DateFormatters.diaryHeader.string(from: entry.date))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showingAddBookSheet = true
                    } label: {
                        Label("Log Book", systemImage: "book.badge.plus")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $editingActivity) { activity in
                DiaryBookPickerSheet(
                    entry: entry,
                    existingActivity: activity,
                    knownBooks: knownBooksCatalog
                )
            }
            .sheet(isPresented: $showingAddBookSheet) {
                DiaryBookPickerSheet(
                    entry: entry,
                    existingActivity: nil,
                    knownBooks: knownBooksCatalog
                )
            }
            .onAppear {
                if entry.selectedCoverImageURL == nil, let fallbackCover = resolveFallbackCover() {
                    DiaryManager.selectCover(fallbackCover, for: entry, in: modelContext)
                }
            }
        }
    }

    private func resolveFallbackCover() -> String? {
        for quote in dayQuotes {
            if let url = quote.coverImageURL ?? quote.article?.coverImageURL ?? quote.article?.issue?.coverImageURL,
               !url.isEmpty {
                return url
            }
        }
        for article in dayArticles {
            if let url = article.coverImageURL ?? article.issue?.coverImageURL, !url.isEmpty {
                return url
            }
        }
        return dayBookActivities.compactMap(\.coverImageURL).first { !$0.isEmpty }
    }

    // MARK: - Cover Header

    @ViewBuilder
    private var headerCoverSection: some View {
        if let coverURL = KindleSyncService.highResAmazonCoverURL(entry.selectedCoverImageURL),
           !coverURL.isEmpty {
            MontaigneCoverImage(urlString: coverURL) {
                RoundedRectangle(cornerRadius: 18)
                    .fill(Color(hex: entry.primaryColorHex).opacity(0.25))
            }
            .frame(maxWidth: .infinity)
            .frame(height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .shadow(color: Color(hex: entry.primaryColorHex).opacity(0.25), radius: 14, y: 6)
        }
    }

    private var coverPickerStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("CHOOSE COVER ARTWORK")
                .font(.caption2.weight(.semibold))
                .tracking(1.0)
                .foregroundStyle(AppTheme.secondaryInk)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(entry.availableCoverImageURLs, id: \.self) { urlStr in
                        let isSelected = entry.selectedCoverImageURL == urlStr
                        Button {
                            DiaryManager.selectCover(urlStr, for: entry, in: modelContext)
                        } label: {
                            if !urlStr.isEmpty {
                                MontaigneCoverImage(urlString: urlStr) {
                                    Color.gray.opacity(0.2)
                                }
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .stroke(isSelected ? Color(hex: entry.primaryColorHex) : .clear, lineWidth: 2.5)
                                )
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - Saved Quotes

    private var quotesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("QUOTES")
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(AppTheme.secondaryInk)

            ForEach(dayQuotes) { quote in
                VStack(alignment: .leading, spacing: 8) {
                    Text("“\(quote.text)”")
                        .font(AppTheme.serifBody(17))
                        .foregroundStyle(AppTheme.primaryInk)

                    if !quote.note.isEmpty {
                        Text(quote.note)
                            .font(.caption)
                            .foregroundStyle(AppTheme.secondaryInk)
                    }

                    HStack {
                        Text([quote.sourceAuthor, quote.sourceTitle].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(Color(hex: quote.keyColorHex))
                        Spacer()
                        ShareLink(item: quote.shareableText) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.caption)
                        }
                    }
                }
                .padding(16)
                .background(AppTheme.cardSurface.opacity(0.92))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(AppTheme.subtleBorder, lineWidth: 1))
            }
        }
    }

    // MARK: - Kindle / Goodreads / Margins Book Activity

    private var bookActivitySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("BOOKS & READING ACTIVITY")
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(AppTheme.secondaryInk)

            ForEach(dayBookActivities) { activity in
                HStack(spacing: 12) {
                    if let cover = activity.coverImageURL, !cover.isEmpty {
                        MontaigneCoverImage(urlString: cover) {
                            Color(hex: activity.keyColorHex).opacity(0.25)
                        }
                        .frame(width: 44, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(hex: activity.keyColorHex).opacity(0.22))
                            .frame(width: 44, height: 64)
                            .overlay {
                                Image(systemName: "book.closed")
                                    .foregroundStyle(Color(hex: activity.keyColorHex))
                            }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(activity.source.rawValue.uppercased())
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color(hex: activity.keyColorHex).opacity(0.15))
                                .foregroundStyle(Color(hex: activity.keyColorHex))
                                .clipShape(Capsule())

                            Text(activity.kind.rawValue)
                                .font(.caption2)
                                .foregroundStyle(AppTheme.secondaryInk)
                        }

                        Text(activity.bookTitle)
                            .font(AppTheme.serifTitle(16, weight: .semibold))
                            .foregroundStyle(AppTheme.primaryInk)

                        if !activity.bookAuthor.isEmpty {
                            Text(activity.bookAuthor)
                                .font(.caption)
                                .foregroundStyle(AppTheme.secondaryInk)
                        }
                    }
                    Spacer()

                    Image(systemName: "pencil")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .background(AppTheme.cardSurface.opacity(0.92))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(AppTheme.subtleBorder, lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 14))
                .onTapGesture {
                    editingActivity = activity
                }
            }
        }
    }

    private var knownBooksCatalog: [DiaryBookOption] {
        var bestByBaseKey: [String: DiaryBookOption] = [:]
        var orderedKeys: [String] = []

        func normalizedBaseKey(_ title: String) -> String {
            var t = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if let colon = t.firstIndex(of: ":") { t = String(t[..<colon]) }
            if let paren = t.firstIndex(of: "(") { t = String(t[..<paren]) }
            let alnum = t.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            return String(String.UnicodeScalarView(alnum))
        }

        func cleanAuthor(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let comma = trimmed.firstIndex(of: ",") {
                let last = trimmed[..<comma].trimmingCharacters(in: .whitespaces)
                let first = trimmed[trimmed.index(after: comma)...].trimmingCharacters(in: .whitespaces)
                if !first.isEmpty && !last.isEmpty && !first.contains(",") {
                    return "\(first) \(last)"
                }
            }
            return trimmed
        }

        func appendIfValid(title: String, author: String, coverURL: String?, primaryHex: String, secondaryHex: String) {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.caseInsensitiveCompare("Kindle Reading Session") != .orderedSame,
                  !trimmed.hasPrefix("Kindle Book ("),
                  trimmed.range(of: #"^\{[0-9A-Fa-f-]{32,}\}"#, options: .regularExpression) == nil else {
                return
            }
            let baseKey = normalizedBaseKey(trimmed)
            guard !baseKey.isEmpty else { return }

            let formattedAuthor = cleanAuthor(author)
            let highResCover = KindleSyncService.highResAmazonCoverURL(coverURL)

            if let existing = bestByBaseKey[baseKey] {
                // Merge: prefer the shorter cleaner title (e.g. "Station Eleven" over "Station Eleven: A Novel (...)"),
                // and keep whichever has cover artwork and author metadata.
                let chosenTitle = trimmed.count < existing.title.count ? trimmed : existing.title
                let chosenAuthor = !existing.author.isEmpty ? existing.author : formattedAuthor
                let chosenCover = existing.coverImageURL ?? highResCover
                let chosenPrimary = existing.coverImageURL != nil ? existing.primaryHex : primaryHex
                let chosenSecondary = existing.coverImageURL != nil ? existing.secondaryHex : secondaryHex
                bestByBaseKey[baseKey] = DiaryBookOption(
                    title: chosenTitle,
                    author: chosenAuthor,
                    coverImageURL: chosenCover,
                    primaryHex: chosenPrimary,
                    secondaryHex: chosenSecondary
                )
            } else {
                orderedKeys.append(baseKey)
                bestByBaseKey[baseKey] = DiaryBookOption(
                    title: trimmed,
                    author: formattedAuthor,
                    coverImageURL: highResCover,
                    primaryHex: primaryHex,
                    secondaryHex: secondaryHex
                )
            }
        }

        for act in allBookActivities {
            appendIfValid(
                title: act.bookTitle,
                author: act.bookAuthor,
                coverURL: act.coverImageURL,
                primaryHex: act.keyColorHex,
                secondaryHex: act.secondaryColorHex
            )
        }
        for q in allQuotes where q.sourceKind == .kindle {
            appendIfValid(
                title: q.sourceTitle,
                author: q.sourceAuthor,
                coverURL: q.coverImageURL,
                primaryHex: q.keyColorHex,
                secondaryHex: q.secondaryColorHex
            )
        }
        return orderedKeys.compactMap { bestByBaseKey[$0] }
    }

    // MARK: - Saved Essays & Magazine Pieces

    private var articlesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("ESSAYS & LINKS")
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(AppTheme.secondaryInk)

            ForEach(dayArticles) { article in
                NavigationLink {
                    ArticleReaderView(article: article)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(article.publicationName.uppercased())
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Color(hex: article.keyColorHex))
                            Text(article.title)
                                .font(AppTheme.serifTitle(16, weight: .medium))
                                .foregroundStyle(AppTheme.primaryInk)
                                .multilineTextAlignment(.leading)
                            if !article.author.isEmpty {
                                Text(article.author)
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .background(AppTheme.cardSurface.opacity(0.92))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(AppTheme.subtleBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Tap-to-Assign / Log Book Picker Sheet

private struct DiaryBookOption: Identifiable {
    let id = UUID()
    let title: String
    let author: String
    let coverImageURL: String?
    let primaryHex: String
    let secondaryHex: String
}

private struct DiaryBookPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Bindable var entry: DiaryEntry
    let existingActivity: BookReadingActivity?
    let knownBooks: [DiaryBookOption]

    @State private var customTitle: String = ""
    @State private var customAuthor: String = ""
    @State private var searchText: String = ""

    private var filteredBooks: [DiaryBookOption] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return knownBooks }
        return knownBooks.filter {
            $0.title.lowercased().contains(q) || $0.author.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !knownBooks.isEmpty {
                    Section("Your Kindle & Library Books") {
                        ForEach(filteredBooks) { book in
                            Button {
                                apply(
                                    title: book.title,
                                    author: book.author,
                                    coverURL: book.coverImageURL,
                                    primaryHex: book.primaryHex,
                                    secondaryHex: book.secondaryHex
                                )
                            } label: {
                                HStack(spacing: 12) {
                                    if let cover = book.coverImageURL, let url = URL(string: cover) {
                                        AsyncImage(url: url) { phase in
                                            if case .success(let img) = phase {
                                                img.resizable().aspectRatio(contentMode: .fill)
                                            } else {
                                                Color(hex: book.primaryHex).opacity(0.25)
                                            }
                                        }
                                        .frame(width: 36, height: 52)
                                        .clipShape(RoundedRectangle(cornerRadius: 5))
                                    } else {
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(Color(hex: book.primaryHex).opacity(0.22))
                                            .frame(width: 36, height: 52)
                                            .overlay {
                                                Image(systemName: "book.closed")
                                                    .font(.caption)
                                                    .foregroundStyle(Color(hex: book.primaryHex))
                                            }
                                    }

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(book.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(AppTheme.primaryInk)
                                        if !book.author.isEmpty {
                                            Text(book.author)
                                                .font(.caption)
                                                .foregroundStyle(AppTheme.secondaryInk)
                                        }
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                }

                Section("Or Enter a Book Manually") {
                    TextField("Book title", text: $customTitle)
                    TextField("Author (optional)", text: $customAuthor)
                    Button("Save Book to This Day") {
                        let trimmedTitle = customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedTitle.isEmpty else { return }
                        apply(
                            title: trimmedTitle,
                            author: customAuthor.trimmingCharacters(in: .whitespacesAndNewlines),
                            coverURL: nil,
                            primaryHex: "#5B4A3E",
                            secondaryHex: "#D4C4B4"
                        )
                    }
                    .disabled(customTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .searchable(text: $searchText, prompt: "Filter books")
            .navigationTitle(existingActivity == nil ? "Log Book Read" : "Assign Book")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear {
                if let existingActivity,
                   existingActivity.bookTitle.caseInsensitiveCompare("Kindle Reading Session") != .orderedSame {
                    customTitle = existingActivity.bookTitle
                    customAuthor = existingActivity.bookAuthor
                }
            }
        }
    }

    private func apply(
        title: String,
        author: String,
        coverURL: String?,
        primaryHex: String,
        secondaryHex: String
    ) {
        if let existingActivity {
            existingActivity.bookTitle = title
            existingActivity.bookAuthor = author
            existingActivity.coverImageURL = coverURL
            existingActivity.keyColorHex = primaryHex
            existingActivity.secondaryColorHex = secondaryHex
            existingActivity.dedupFingerprint = BookReadingActivity.makeFingerprint(
                source: existingActivity.source,
                kind: existingActivity.kind,
                bookTitle: title,
                dayKey: entry.dayKey
            )
            DiaryManager.recordBookActivity(existingActivity, in: modelContext)
        } else {
            let activity = BookReadingActivity(
                bookTitle: title,
                bookAuthor: author,
                coverImageURL: coverURL,
                keyColorHex: primaryHex,
                secondaryColorHex: secondaryHex,
                source: .kindle,
                kind: .readingSession,
                activityDate: entry.date
            )
            modelContext.insert(activity)
            DiaryManager.recordBookActivity(activity, in: modelContext)
        }

        if let coverURL, !coverURL.isEmpty {
            DiaryManager.selectCover(coverURL, for: entry, in: modelContext)
        } else {
            try? modelContext.save()
        }
        dismiss()
    }
}
