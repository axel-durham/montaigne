import SwiftData
import SwiftUI
import UIKit

/// Color-shifting Quote Browser inspired by Celine Nguyen's Montaigne & Emergence Magazine Vol. 6:
/// As you scroll through saved passages from Substack, magazines, and Kindle, the background
/// smoothly shifts to match each quote's k-means extracted cover palette.
struct QuotesBrowserView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \Quote.createdAt, order: .reverse) private var allQuotes: [Quote]

    enum QuoteFilter: String, CaseIterable {
        case all = "All"
        case article = "Magazines"
        case substack = "Substack"
        case kindle = "Kindle"
    }

    @State private var filter: QuoteFilter = .all
    @State private var searchText = ""
    @State private var activeQuoteID: UUID?
    @State private var showingKindleSync = false
    @State private var showingNotionSync = false
    @State private var copiedQuoteID: UUID?
    @ObservedObject private var notionSync = NotionSyncService.shared

    private var filteredQuotes: [Quote] {
        allQuotes.filter { q in
            let matchesKind: Bool
            switch filter {
            case .all: matchesKind = true
            case .article: matchesKind = q.sourceKind == .article
            case .substack: matchesKind = q.sourceKind == .substack
            case .kindle: matchesKind = q.sourceKind == .kindle
            }
            guard matchesKind else { return false }
            guard !searchText.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
            let query = searchText.lowercased()
            return q.text.lowercased().contains(query)
                || q.sourceTitle.lowercased().contains(query)
                || q.sourceAuthor.lowercased().contains(query)
                || q.publicationName.lowercased().contains(query)
        }
    }

    private var activeQuote: Quote? {
        filteredQuotes.first { $0.id == activeQuoteID } ?? filteredQuotes.first
    }

    private var activePrimaryColor: Color {
        Color(hex: activeQuote?.keyColorHex ?? "#8F5D47")
    }

    private var activeSecondaryColor: Color {
        Color(hex: activeQuote?.secondaryColorHex ?? "#D6BFA9")
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [
                        activePrimaryColor.opacity(0.32),
                        activeSecondaryColor.opacity(0.18),
                        AppTheme.paperBackground
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.55), value: activeQuote?.keyColorHex)

                VStack(spacing: 12) {
                    filterStrip

                    if filteredQuotes.isEmpty {
                        emptyQuotesView
                    } else {
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVStack(spacing: 18) {
                                ForEach(filteredQuotes) { quote in
                                    quoteCard(quote)
                                        .id(quote.id)
                                        .onAppear {
                                            if activeQuoteID == nil {
                                                activeQuoteID = quote.id
                                            }
                                        }
                                }
                            }
                            .scrollTargetLayout()
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                        }
                        .scrollPosition(id: $activeQuoteID)
                    }
                }
            }
            .navigationTitle("Quotes")
            .searchable(text: $searchText, prompt: "Search passages, authors, or books")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingNotionSync = true
                    } label: {
                        if notionSync.isSyncing {
                            ProgressView()
                        } else {
                            Label(
                                "Sync to Notion",
                                systemImage: NotionKeychainStore.hasToken
                                    ? "square.and.arrow.up.on.square.fill"
                                    : "square.and.arrow.up.on.square"
                            )
                        }
                    }
                    .accessibilityLabel("Sync Quotes to Notion")

                    Button {
                        showingKindleSync = true
                    } label: {
                        Label("Sync Kindle", systemImage: "ipad.landscape")
                    }
                }
            }
            .sheet(isPresented: $showingKindleSync) {
                KindleSyncSheet()
            }
            .sheet(isPresented: $showingNotionSync) {
                NotionSyncSheet()
            }
        }
    }

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(QuoteFilter.allCases, id: \.self) { f in
                    let selected = filter == f
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            filter = f
                            activeQuoteID = nil
                        }
                    } label: {
                        Text(f.rawValue)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(selected ? activePrimaryColor : AppTheme.cardSurface.opacity(0.85))
                            .foregroundStyle(selected ? .white : AppTheme.primaryInk)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(AppTheme.subtleBorder, lineWidth: selected ? 0 : 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
        }
    }

    private func quoteCard(_ quote: Quote) -> some View {
        let cardAccent = Color(hex: quote.keyColorHex)
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(quote.publicationName.uppercased())
                    .font(.caption2.weight(.bold))
                    .tracking(1.0)
                    .foregroundStyle(cardAccent)

                Spacer()

                Text(quote.sourceKind.rawValue)
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(cardAccent.opacity(0.14))
                    .foregroundStyle(cardAccent)
                    .clipShape(Capsule())
            }

            Text("“\(quote.text)”")
                .font(AppTheme.serifBody(20))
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
                            .fill(cardAccent.opacity(0.5))
                            .frame(width: 2.5)
                    }
            }

            Divider()

            HStack(alignment: .center, spacing: 10) {
                if let coverStr = quote.coverImageURL, !coverStr.isEmpty {
                    MontaigneCoverImage(urlString: coverStr) {
                        cardAccent.opacity(0.2)
                    }
                    .frame(width: 34, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(quote.sourceTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AppTheme.primaryInk)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if !quote.sourceAuthor.isEmpty {
                            Text(quote.sourceAuthor)
                        }
                        if let loc = quote.kindleLocation, !loc.isEmpty {
                            Text("· \(loc)")
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(AppTheme.secondaryInk)
                    .lineLimit(1)
                }

                Spacer()

                Button {
                    UIPasteboard.general.string = quote.shareableText
                    copiedQuoteID = quote.id
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        await MainActor.run {
                            if copiedQuoteID == quote.id { copiedQuoteID = nil }
                        }
                    }
                } label: {
                    Image(systemName: copiedQuoteID == quote.id ? "checkmark" : "doc.on.doc")
                        .font(.subheadline)
                        .foregroundStyle(cardAccent)
                        .padding(8)
                        .background(cardAccent.opacity(0.12))
                        .clipShape(Circle())
                }

                ShareLink(item: quote.shareableText) {
                    Image(systemName: "paperplane")
                        .font(.subheadline)
                        .foregroundStyle(cardAccent)
                        .padding(8)
                        .background(cardAccent.opacity(0.12))
                        .clipShape(Circle())
                }
            }
        }
        .padding(20)
        .background(AppTheme.cardSurface.opacity(0.92))
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(cardAccent.opacity(0.22), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .shadow(color: cardAccent.opacity(0.10), radius: 14, y: 6)
    }

    private var emptyQuotesView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "quote.opening")
                .font(.system(size: 42))
                .foregroundStyle(AppTheme.accentTerracotta)
            Text("Collect passages that stay with you")
                .font(AppTheme.serifTitle(22, weight: .semibold))
                .multilineTextAlignment(.center)
            Text("Highlight text while reading essays in Montaigne, or sync your Kindle highlights directly.")
                .font(.subheadline)
                .foregroundStyle(AppTheme.secondaryInk)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)

            Button {
                showingKindleSync = true
            } label: {
                Label("Sync Kindle Highlights", systemImage: "ipad.landscape")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(AppTheme.accentTerracotta)
            Spacer()
        }
    }
}
