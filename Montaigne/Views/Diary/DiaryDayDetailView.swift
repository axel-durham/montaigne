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
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: - Cover Header

    @ViewBuilder
    private var headerCoverSection: some View {
        if let coverURL = entry.selectedCoverImageURL, let url = URL(string: coverURL) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(maxWidth: .infinity)
                        .frame(height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .shadow(color: Color(hex: entry.primaryColorHex).opacity(0.25), radius: 14, y: 6)
                default:
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color(hex: entry.primaryColorHex).opacity(0.25))
                        .frame(height: 180)
                }
            }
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
                            if let url = URL(string: urlStr) {
                                AsyncImage(url: url) { phase in
                                    if case .success(let img) = phase {
                                        img.resizable().aspectRatio(contentMode: .fill)
                                    } else {
                                        Color.gray.opacity(0.2)
                                    }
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
                    if let cover = activity.coverImageURL, let url = URL(string: cover) {
                        AsyncImage(url: url) { phase in
                            if case .success(let img) = phase {
                                img.resizable().aspectRatio(contentMode: .fill)
                            } else {
                                Color(hex: activity.keyColorHex).opacity(0.25)
                            }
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
                }
                .padding(14)
                .background(AppTheme.cardSurface.opacity(0.92))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(AppTheme.subtleBorder, lineWidth: 1))
            }
        }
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
