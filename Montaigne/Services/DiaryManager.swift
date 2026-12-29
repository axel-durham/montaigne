import Foundation
import SwiftData

/// Central manager for Montaigne's 0→1 Reading Diary.
/// Whenever the user saves an article or highlights a quote from a magazine or Substack,
/// DiaryManager stamps that day's DiaryEntry, collects cover image candidates, and runs k-means tinting.
@MainActor
enum DiaryManager {

    @discardableResult
    static func ensureEntry(for date: Date, in context: ModelContext) -> DiaryEntry {
        let key = date.diaryDayKey
        let descriptor = FetchDescriptor<DiaryEntry>(
            predicate: #Predicate { $0.dayKey == key }
        )
        if let existing = try? context.fetch(descriptor).first {
            return existing
        }
        let created = DiaryEntry(date: date)
        context.insert(created)
        return created
    }

    static func recordArticleSaved(_ article: Article, date: Date = Date(), in context: ModelContext) {
        let entry = ensureEntry(for: date, in: context)
        if !entry.savedArticleIDs.contains(article.id) {
            entry.savedArticleIDs.append(article.id)
        }
        let cover = article.coverImageURL ?? article.issue?.coverImageURL
        registerCover(cover, fallbackHex: article.keyColorHex, on: entry)
        try? context.save()
    }

    static func recordQuoteSaved(_ quote: Quote, in context: ModelContext) {
        let entry = ensureEntry(for: quote.createdAt, in: context)
        if !entry.savedQuoteIDs.contains(quote.id) {
            entry.savedQuoteIDs.append(quote.id)
        }
        let cover = quote.coverImageURL ?? quote.article?.coverImageURL ?? quote.article?.issue?.coverImageURL
        if quote.coverImageURL == nil, let cover {
            quote.coverImageURL = cover
        }
        registerCover(cover, fallbackHex: quote.keyColorHex, on: entry)
        try? context.save()
    }

    /// Removes a quote from a DiaryEntry and deletes the entry if no activity remains on that day.
    static func detachItem(
        quoteID: UUID? = nil,
        coverURL: String? = nil,
        fromDayKey oldKey: String,
        in context: ModelContext
    ) {
        let descriptor = FetchDescriptor<DiaryEntry>(
            predicate: #Predicate { $0.dayKey == oldKey }
        )
        guard let entry = try? context.fetch(descriptor).first else { return }

        if let quoteID {
            entry.savedQuoteIDs.removeAll { $0 == quoteID }
        }
        if let coverURL, !coverURL.isEmpty {
            entry.availableCoverImageURLs.removeAll { $0 == coverURL }
            if entry.selectedCoverImageURL == coverURL {
                entry.selectedCoverImageURL = entry.availableCoverImageURLs.first
            }
        }

        if !entry.hasActivity {
            context.delete(entry)
        }
    }

    static func selectCover(_ coverURL: String, for entry: DiaryEntry, in context: ModelContext) {
        entry.selectedCoverImageURL = coverURL
        if !entry.availableCoverImageURLs.contains(coverURL) {
            entry.availableCoverImageURLs.insert(coverURL, at: 0)
        }
        try? context.save()

        Task {
            let palette = await ColorExtractor.shared.palette(
                forImageURL: coverURL,
                fallbackHex: entry.primaryColorHex
            )
            await MainActor.run {
                entry.dominantHexColors = palette.allHexes
                try? context.save()
            }
        }
    }

    private static func registerCover(_ coverURL: String?, fallbackHex: String, on entry: DiaryEntry) {
        guard let coverURL, !coverURL.isEmpty else {
            if entry.dominantHexColors.isEmpty {
                entry.dominantHexColors = [fallbackHex, "#D9C7B8"]
            }
            return
        }

        if !entry.availableCoverImageURLs.contains(coverURL) {
            entry.availableCoverImageURLs.append(coverURL)
        }

        if entry.selectedCoverImageURL == nil {
            entry.selectedCoverImageURL = coverURL
            Task {
                let palette = await ColorExtractor.shared.palette(
                    forImageURL: coverURL,
                    fallbackHex: fallbackHex
                )
                await MainActor.run {
                    entry.dominantHexColors = palette.allHexes
                }
            }
        }
    }
}
