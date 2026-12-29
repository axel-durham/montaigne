import SwiftData
import SwiftUI
import UIKit

/// Preference key tracking each visible quote card's distance from the upper-middle focal line
/// so the full-bleed Emergence-inspired background smoothly shifts to the active quote's key color.
private struct QuoteFocalCandidate: Equatable {
    let id: UUID
    let primaryHex: String
    let secondaryHex: String
    let distanceFromFocal: CGFloat
}

private struct QuoteFocalPreferenceKey: PreferenceKey {
    static var defaultValue: [QuoteFocalCandidate] = []
    static func reduce(value: inout [QuoteFocalCandidate], nextValue: () -> [QuoteFocalCandidate]) {
        value.append(contentsOf: nextValue())
    }
}

/// Color-shifting Quote Browser faithful to Celine Nguyen's Montaigne & Emergence Magazine Vol. 6:
/// - Full-bleed luminous pastel background smoothly shifting through each quote's k-means palette as you scroll
/// - Time-grouped sections ("Today", "Yesterday", "This week", "Earlier")
/// - Pure-white elevated serif cards with collapsible "N more quotes" grouping per article
struct QuotesBrowserView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Quote.createdAt, order: .reverse) private var allQuotes: [Quote]

    enum SortOrder: String, CaseIterable {
        case newest = "Newest"
        case oldest = "Oldest"
        case source = "By Source"
    }

    private struct TimeSection: Identifiable {
        let id: String
        let title: String
        let groups: [ArticleQuoteGroup]
    }

    private struct ArticleQuoteGroup: Identifiable {
        let id: String
        let sourceTitle: String
        let quotes: [Quote]
    }

    @State private var sortOrder: SortOrder = .newest
    @State private var searchText = ""
    @State private var showingSearch = false
    @State private var collapsedSections: Set<String> = []
    @State private var expandedGroupIDs: Set<String> = []
    @State private var activePrimaryHex: String = "#DFC7B0"
    @State private var activeSecondaryHex: String = "#EFE2D4"
    @State private var copiedQuoteID: UUID?

    private var filteredQuotes: [Quote] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = allQuotes.filter { quote in
            guard !q.isEmpty else { return true }
            return quote.text.lowercased().contains(q)
                || quote.sourceTitle.lowercased().contains(q)
                || quote.sourceAuthor.lowercased().contains(q)
                || quote.publicationName.lowercased().contains(q)
        }
        switch sortOrder {
        case .newest:
            return base.sorted { $0.createdAt > $1.createdAt }
        case .oldest:
            return base.sorted { $0.createdAt < $1.createdAt }
        case .source:
            return base.sorted {
                if $0.sourceTitle == $1.sourceTitle {
                    return $0.createdAt > $1.createdAt
                }
                return $0.sourceTitle.localizedCaseInsensitiveCompare($1.sourceTitle) == .orderedAscending
            }
        }
    }

    private var timeSections: [TimeSection] {
        if sortOrder == .source {
            let grouped = groupQuotesByArticle(filteredQuotes, sectionPrefix: "source")
            return grouped.isEmpty ? [] : [TimeSection(id: "all", title: "All sources", groups: grouped)]
        }

        let cal = Calendar.current
        let now = Date()
        let weekAgo = cal.date(byAdding: .day, value: -7, to: cal.startOfDay(for: now)) ?? now

        var buckets: [(id: String, title: String, items: [Quote])] = [
            ("today", "Today", []),
            ("yesterday", "Yesterday", []),
            ("this_week", "This week", []),
            ("earlier", "Earlier", [])
        ]

        for quote in filteredQuotes {
            if cal.isDateInToday(quote.createdAt) {
                buckets[0].items.append(quote)
            } else if cal.isDateInYesterday(quote.createdAt) {
                buckets[1].items.append(quote)
            } else if quote.createdAt >= weekAgo {
                buckets[2].items.append(quote)
            } else {
                buckets[3].items.append(quote)
            }
        }

        if sortOrder == .oldest {
            buckets.reverse()
        }

        return buckets.compactMap { bucket in
            guard !bucket.items.isEmpty else { return nil }
            let groups = groupQuotesByArticle(bucket.items, sectionPrefix: bucket.id)
            return TimeSection(id: bucket.id, title: bucket.title, groups: groups)
        }
    }

    private func groupQuotesByArticle(_ quotes: [Quote], sectionPrefix: String) -> [ArticleQuoteGroup] {
        var order: [String] = []
        var byKey: [String: [Quote]] = [:]
        for quote in quotes {
            let key = "\(sectionPrefix)|\(quote.sourceTitle.lowercased())"
            if byKey[key] == nil {
                order.append(key)
            }
            byKey[key, default: []].append(quote)
        }
        return order.compactMap { key in
            guard let items = byKey[key], let first = items.first else { return nil }
            return ArticleQuoteGroup(id: key, sourceTitle: first.sourceTitle, quotes: items)
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { outerGeo in
                let focalY = outerGeo.size.height * 0.36

                ZStack {
                    // Full-bleed luminous Emergence-inspired shifting color wash
                    Color.emergenceBackdrop(
                        primaryHex: activePrimaryHex,
                        secondaryHex: activeSecondaryHex,
                        strong: true
                    )
                    .ignoresSafeArea()
                    .animation(.easeInOut(duration: 0.60), value: activePrimaryHex)
                    .animation(.easeInOut(duration: 0.60), value: activeSecondaryHex)

                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 18) {
                            headerSection

                            if showingSearch {
                                searchField
                            }

                            if filteredQuotes.isEmpty {
                                emptyQuotesView
                            } else {
                                ForEach(timeSections) { section in
                                    timeSectionView(section, focalY: focalY)
                                }
                            }
                        }
                        .padding(.top, 8)
                        .padding(.bottom, 114)
                    }
                    .coordinateSpace(name: "quotesScroll")
                    .onPreferenceChange(QuoteFocalPreferenceKey.self) { candidates in
                        if let best = candidates.min(by: { $0.distanceFromFocal < $1.distanceFromFocal }) {
                            if best.primaryHex != activePrimaryHex {
                                activePrimaryHex = best.primaryHex
                                activeSecondaryHex = best.secondaryHex
                            }
                        }
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                if let first = filteredQuotes.first {
                    activePrimaryHex = first.keyColorHex
                    activeSecondaryHex = first.secondaryColorHex
                }
            }
        }
    }

    // MARK: - Header & Sort / Search Controls

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Quotes")
                .font(AppTheme.uiTitle(32, weight: .bold))
                .foregroundStyle(AppTheme.primaryInk)

            HStack {
                Menu {
                    ForEach(SortOrder.allCases, id: \.self) { option in
                        Button {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                sortOrder = option
                            }
                        } label: {
                            if sortOrder == option {
                                Label(option.rawValue, systemImage: "checkmark")
                            } else {
                                Text(option.rawValue)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 12, weight: .medium))
                        Text(sortOrder.rawValue)
                            .font(.system(size: 14, weight: .medium))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(AppTheme.primaryInk)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.6), lineWidth: 0.7))
                }

                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        showingSearch.toggle()
                        if !showingSearch { searchText = "" }
                    }
                } label: {
                    Image(systemName: showingSearch ? "xmark" : "magnifyingglass")
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(AppTheme.primaryInk)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(AppTheme.secondaryInk)
            TextField("Search passages, authors, or publications", text: $searchText)
                .textInputAutocapitalization(.never)
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(AppTheme.tertiaryInk)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.6), lineWidth: 0.7))
        .padding(.horizontal, 20)
    }

    // MARK: - Time Section + Collapsible Article Quote Groups

    private func timeSectionView(_ section: TimeSection, focalY: CGFloat) -> some View {
        let isCollapsed = collapsedSections.contains(section.id)

        return VStack(alignment: .leading, spacing: 14) {
            Button {
                withAnimation(.easeInOut(duration: 0.22)) {
                    if isCollapsed {
                        collapsedSections.remove(section.id)
                    } else {
                        collapsedSections.insert(section.id)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(section.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryInk.opacity(0.75))
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AppTheme.primaryInk.opacity(0.55))
                }
                .padding(.horizontal, 20)
            }
            .buttonStyle(.plain)

            if !isCollapsed {
                LazyVStack(spacing: 16) {
                    ForEach(section.groups) { group in
                        articleQuoteGroupView(group, focalY: focalY)
                    }
                }
                .padding(.horizontal, 18)
            }
        }
    }

    private func articleQuoteGroupView(_ group: ArticleQuoteGroup, focalY: CGFloat) -> some View {
        let isExpanded = expandedGroupIDs.contains(group.id)
        let visibleQuotes = isExpanded ? group.quotes : Array(group.quotes.prefix(2))
        let hiddenCount = max(0, group.quotes.count - visibleQuotes.count)

        return VStack(spacing: 12) {
            ForEach(visibleQuotes) { quote in
                quoteCard(quote)
                    .background(
                        GeometryReader { geo in
                            let midY = geo.frame(in: .named("quotesScroll")).midY
                            Color.clear.preference(
                                key: QuoteFocalPreferenceKey.self,
                                value: [
                                    QuoteFocalCandidate(
                                        id: quote.id,
                                        primaryHex: quote.keyColorHex,
                                        secondaryHex: quote.secondaryColorHex,
                                        distanceFromFocal: abs(midY - focalY)
                                    )
                                ]
                            )
                        }
                    )
            }

            if hiddenCount > 0 {
                Button {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                        _ = expandedGroupIDs.insert(group.id)
                    }
                } label: {
                    Text("\(hiddenCount) more quote\(hiddenCount == 1 ? "" : "s")")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AppTheme.primaryInk.opacity(0.75))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(AppTheme.cardSurface.opacity(0.82))
                        .clipShape(Capsule())
                        .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Pure-White Elevated Quote Card

    private func quoteCard(_ quote: Quote) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                ZStack(alignment: .bottomTrailing) {
                    MontaigneCoverImage(urlString: quote.coverImageURL) {
                        Color.luminousWash(hex: quote.keyColorHex, intensity: 0.45)
                            .overlay {
                                Image(systemName: "quote.opening")
                                    .font(.caption)
                                    .foregroundStyle(Color(hex: quote.keyColorHex))
                            }
                    }
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 9))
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
                        Text("· \(DateFormatters.shortDate.string(from: quote.createdAt))")
                            .foregroundStyle(AppTheme.secondaryInk)
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(AppTheme.primaryInk.opacity(0.75))
                    .lineLimit(1)

                    FormattedSourceURLLine(urlString: quote.sourceURL)
                }

                Spacer(minLength: 0)
            }

            Text(quote.text)
                .font(AppTheme.serifBody(18))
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
                            .fill(Color(hex: quote.keyColorHex).opacity(0.55))
                            .frame(width: 2)
                    }
            }

            HStack {
                Text("Saved, \(DateFormatters.relativeSavedLabel(for: quote.createdAt))")
                    .font(.caption)
                    .foregroundStyle(AppTheme.secondaryInk)

                Spacer()

                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = quote.shareableText
                        copiedQuoteID = quote.id
                        Task {
                            try? await Task.sleep(nanoseconds: 1_400_000_000)
                            await MainActor.run {
                                if copiedQuoteID == quote.id { copiedQuoteID = nil }
                            }
                        }
                    } label: {
                        Image(systemName: copiedQuoteID == quote.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13))
                            .foregroundStyle(AppTheme.secondaryInk)
                    }
                    .buttonStyle(.plain)

                    ShareLink(item: quote.shareableText) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13))
                            .foregroundStyle(AppTheme.secondaryInk)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(18)
        .background(AppTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .shadow(color: .black.opacity(0.06), radius: 14, y: 5)
        .contextMenu {
            Button {
                UIPasteboard.general.string = quote.shareableText
            } label: {
                Label("Copy Quote", systemImage: "doc.on.doc")
            }

            Button(role: .destructive) {
                DiaryManager.detachItem(
                    quoteID: quote.id,
                    coverURL: quote.coverImageURL,
                    fromDayKey: quote.diaryDayKey,
                    in: modelContext
                )
                modelContext.delete(quote)
                try? modelContext.save()
            } label: {
                Label("Delete Quote", systemImage: "trash")
            }
        }
    }

    // MARK: - Empty State

    private var emptyQuotesView: some View {
        VStack(spacing: 14) {
            Image(systemName: "quote.opening")
                .font(.system(size: 38))
                .foregroundStyle(AppTheme.primaryInk.opacity(0.35))
            Text("Collect passages that stay with you")
                .font(AppTheme.uiTitle(20, weight: .semibold))
                .foregroundStyle(AppTheme.primaryInk)
                .multilineTextAlignment(.center)
            Text("Highlight text while reading any magazine essay or Substack post to build your color-shifting quote archive.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.secondaryInk)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 38)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 90)
    }
}
