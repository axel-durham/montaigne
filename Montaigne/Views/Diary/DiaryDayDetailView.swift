import SwiftData
import SwiftUI

/// Celine Nguyen's Diary Day Detail page:
/// - Full-bleed translucent k-means gradient wash derived from the day's cover artwork
/// - Centered cover image (tappable to pick among that day's artwork when multiple exist)
/// - `← November 29 →` page-turning arrows + weekday label
/// - Collapsible `N quotes ⌄` horizontal paging carousel with `• • • ✦ • • •` dot indicator
/// - Collapsible `N links ⌄` list of saved essays from that day
struct DiaryDayDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @Query(sort: \DiaryEntry.date, order: .forward) private var allEntries: [DiaryEntry]
    @Query(sort: \Article.savedAt, order: .reverse) private var allArticles: [Article]
    @Query(sort: \Quote.createdAt, order: .reverse) private var allQuotes: [Quote]

    @State private var currentEntry: DiaryEntry
    @State private var quotesExpanded = true
    @State private var linksExpanded = true
    @State private var showingCoverPicker = false
    @State private var activeQuoteIndex = 0

    init(entry: DiaryEntry) {
        _currentEntry = State(initialValue: entry)
    }

    private var activeEntries: [DiaryEntry] {
        allEntries.filter(\.hasActivity)
    }

    private var currentIndexInTimeline: Int? {
        activeEntries.firstIndex(where: { $0.dayKey == currentEntry.dayKey })
    }

    private var previousEntry: DiaryEntry? {
        guard let idx = currentIndexInTimeline, idx > 0 else { return nil }
        return activeEntries[idx - 1]
    }

    private var nextEntry: DiaryEntry? {
        guard let idx = currentIndexInTimeline, idx + 1 < activeEntries.count else { return nil }
        return activeEntries[idx + 1]
    }

    private var dayArticles: [Article] {
        let idSet = Set(currentEntry.savedArticleIDs)
        return allArticles.filter { idSet.contains($0.id) }
    }

    private var dayQuotes: [Quote] {
        let idSet = Set(currentEntry.savedQuoteIDs)
        return allQuotes.filter { idSet.contains($0.id) || $0.diaryDayKey == currentEntry.dayKey }
    }

    private var shareSummaryText: String {
        var lines = [DateFormatters.diaryHeader.string(from: currentEntry.date)]
        for q in dayQuotes.prefix(5) {
            lines.append("\n\(q.shareableText)")
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.emergenceBackdrop(
                primaryHex: currentEntry.primaryColorHex,
                secondaryHex: currentEntry.secondaryColorHex,
                strong: false
            )
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.45), value: currentEntry.primaryColorHex)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 22) {
                    // Centered square cover artwork (tap to switch if multiple covers)
                    coverArtworkHero
                        .padding(.top, 58)

                    if showingCoverPicker && currentEntry.availableCoverImageURLs.count > 1 {
                        coverPickerStrip
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    // ← November 29 →  /  Sunday
                    dateNavigationRow

                    // Collapsible horizontal quotes carousel
                    if !dayQuotes.isEmpty {
                        quotesCarouselSection
                    }

                    // Collapsible links list
                    if !dayArticles.isEmpty {
                        linksSection
                    }
                }
                .padding(.bottom, 110)
            }

            topFloatingControls
        }
        .toolbar(.hidden, for: .navigationBar)
        .enableSwipeBack()
        .onAppear {
            resolveCoverIfNeeded()
        }
        .onChange(of: currentEntry.dayKey) { _, _ in
            activeQuoteIndex = 0
            showingCoverPicker = false
            resolveCoverIfNeeded()
        }
    }

    // MARK: - Top Controls

    private var topFloatingControls: some View {
        HStack {
            GlassCircleButton(systemName: "chevron.left", size: 40, iconSize: 16) {
                dismiss()
            }

            Spacer()

            ShareLink(item: shareSummaryText) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(AppTheme.primaryInk)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 0.75))
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
    }

    // MARK: - Centered Cover Hero + Picker

    private var coverArtworkHero: some View {
        Button {
            if currentEntry.availableCoverImageURLs.count > 1 {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    showingCoverPicker.toggle()
                }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                MontaigneCoverImage(urlString: currentEntry.selectedCoverImageURL) {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(Color.luminousWash(hex: currentEntry.primaryColorHex, intensity: 0.45))
                        .overlay {
                            Image(systemName: "quote.opening")
                                .font(.title2)
                                .foregroundStyle(Color(hex: currentEntry.primaryColorHex))
                        }
                }
                .frame(width: 112, height: 112)
                .clipShape(RoundedRectangle(cornerRadius: 18))
                .shadow(color: .black.opacity(0.14), radius: 14, y: 6)

                if currentEntry.availableCoverImageURLs.count > 1 {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryInk)
                        .padding(6)
                        .background(.ultraThinMaterial, in: Circle())
                        .offset(x: 6, y: 6)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var coverPickerStrip: some View {
        VStack(spacing: 8) {
            Text("Choose cover for this day")
                .font(.caption.weight(.medium))
                .foregroundStyle(AppTheme.secondaryInk)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(currentEntry.availableCoverImageURLs, id: \.self) { urlStr in
                        let isSelected = currentEntry.selectedCoverImageURL == urlStr
                        Button {
                            DiaryManager.selectCover(urlStr, for: currentEntry, in: modelContext)
                        } label: {
                            MontaigneCoverImage(urlString: urlStr) {
                                Color.gray.opacity(0.2)
                            }
                            .frame(width: 54, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(isSelected ? AppTheme.primaryInk : .clear, lineWidth: 2.5)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    // MARK: - ← Date → Page-Turning Header

    private var dateNavigationRow: some View {
        HStack {
            GlassCircleButton(systemName: "arrow.left", size: 40, iconSize: 15) {
                if let prev = previousEntry {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        currentEntry = prev
                    }
                }
            }
            .opacity(previousEntry != nil ? 1 : 0.32)
            .disabled(previousEntry == nil)

            Spacer()

            VStack(spacing: 2) {
                Text(DateFormatters.diaryHeader.string(from: currentEntry.date))
                    .font(AppTheme.uiTitle(30, weight: .bold))
                    .foregroundStyle(AppTheme.primaryInk)

                Text(DateFormatters.weekdayFull.string(from: currentEntry.date))
                    .font(AppTheme.uiTitle(23, weight: .semibold))
                    .foregroundStyle(AppTheme.secondaryInk)
            }

            Spacer()

            GlassCircleButton(systemName: "arrow.right", size: 40, iconSize: 15) {
                if let next = nextEntry {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        currentEntry = next
                    }
                }
            }
            .opacity(nextEntry != nil ? 1 : 0.32)
            .disabled(nextEntry == nil)
        }
        .padding(.horizontal, 20)
    }

    // MARK: - Horizontal Paging Quotes Carousel

    private var quotesCarouselSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        quotesExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("\(dayQuotes.count) quote\(dayQuotes.count == 1 ? "" : "s")")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(AppTheme.primaryInk)
                        Image(systemName: quotesExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(AppTheme.secondaryInk)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if quotesExpanded && dayQuotes.count > 1 {
                    sparkleDotIndicator
                }
            }
            .padding(.horizontal, 20)

            if quotesExpanded {
                TabView(selection: $activeQuoteIndex) {
                    ForEach(Array(dayQuotes.enumerated()), id: \.element.id) { idx, quote in
                        diaryQuoteCard(quote)
                            .padding(.horizontal, 18)
                            .tag(idx)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(height: 365)
            }
        }
    }

    private var sparkleDotIndicator: some View {
        let maxDots = min(dayQuotes.count, 7)
        let activeDot = min(activeQuoteIndex, maxDots - 1)
        return HStack(spacing: 5) {
            ForEach(0..<maxDots, id: \.self) { i in
                if i == activeDot {
                    Image(systemName: "sparkle")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(AppTheme.primaryInk)
                } else {
                    Circle()
                        .fill(AppTheme.primaryInk.opacity(0.22))
                        .frame(width: 5, height: 5)
                }
            }
        }
    }

    private func diaryQuoteCard(_ quote: Quote) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // Source header
            HStack(alignment: .top, spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    MontaigneCoverImage(urlString: quote.coverImageURL) {
                        Color.luminousWash(hex: quote.keyColorHex, intensity: 0.4)
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(AppTheme.secondaryInk)
                        .padding(3)
                        .background(AppTheme.cardSurface, in: RoundedRectangle(cornerRadius: 4))
                        .offset(x: 3, y: 3)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(quote.sourceTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryInk)
                        .lineLimit(2)

                    HStack(spacing: 4) {
                        if !quote.sourceAuthor.isEmpty {
                            Text(quote.sourceAuthor)
                        } else {
                            Text(quote.publicationName)
                        }
                        Text(", \(DateFormatters.shortDate.string(from: quote.createdAt))")
                            .foregroundStyle(AppTheme.secondaryInk)
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.primaryInk.opacity(0.75))
                    .lineLimit(1)

                    FormattedSourceURLLine(urlString: quote.sourceURL)
                }

                Spacer(minLength: 0)
            }

            // Serif passage
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(quote.text)
                        .font(AppTheme.serifBody(17))
                        .lineSpacing(6)
                        .foregroundStyle(AppTheme.primaryInk)
                        .textSelection(.enabled)

                    if !quote.note.isEmpty {
                        Text(quote.note)
                            .font(.subheadline)
                            .foregroundStyle(AppTheme.secondaryInk)
                            .padding(.leading, 10)
                            .overlay(alignment: .leading) {
                                Rectangle()
                                    .fill(Color(hex: quote.keyColorHex).opacity(0.5))
                                    .frame(width: 2)
                            }
                    }
                }
            }

            Spacer(minLength: 0)

            HStack {
                Text("Saved, \(DateFormatters.relativeSavedLabel(for: quote.createdAt))")
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryInk)
                Spacer()
                ShareLink(item: quote.shareableText) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.caption)
                        .foregroundStyle(AppTheme.secondaryInk)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(AppTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .shadow(color: .black.opacity(0.06), radius: 14, y: 5)
    }

    // MARK: - Collapsible Links Section

    private var linksSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    linksExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text("\(dayArticles.count) link\(dayArticles.count == 1 ? "" : "s")")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryInk)
                    Image(systemName: linksExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AppTheme.secondaryInk)
                    Spacer()
                }
                .padding(.horizontal, 20)
            }
            .buttonStyle(.plain)

            if linksExpanded {
                VStack(spacing: 10) {
                    ForEach(dayArticles) { article in
                        NavigationLink {
                            ArticleReaderView(
                                article: article,
                                queue: dayArticles,
                                queueName: DateFormatters.diaryHeader.string(from: currentEntry.date)
                            )
                        } label: {
                            HStack(spacing: 12) {
                                MontaigneCoverImage(urlString: article.coverImageURL ?? article.issue?.coverImageURL) {
                                    Color.luminousWash(hex: article.keyColorHex, intensity: 0.35)
                                }
                                .frame(width: 44, height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 9))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(article.title)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(AppTheme.primaryInk)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)

                                    FormattedSourceURLLine(urlString: article.url)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.tertiaryInk)
                            }
                            .padding(14)
                            .background(AppTheme.cardSurface.opacity(0.95))
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                            .shadow(color: .black.opacity(0.04), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
            }
        }
    }

    private func resolveCoverIfNeeded() {
        guard currentEntry.selectedCoverImageURL == nil else { return }
        for quote in dayQuotes {
            if let url = quote.coverImageURL ?? quote.article?.coverImageURL ?? quote.article?.issue?.coverImageURL,
               !url.isEmpty {
                DiaryManager.selectCover(url, for: currentEntry, in: modelContext)
                return
            }
        }
        for article in dayArticles {
            if let url = article.coverImageURL ?? article.issue?.coverImageURL, !url.isEmpty {
                DiaryManager.selectCover(url, for: currentEntry, in: modelContext)
                return
            }
        }
    }
}
