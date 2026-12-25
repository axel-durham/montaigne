import Foundation
import SwiftData

@Model
final class DiaryEntry {
    @Attribute(.unique) var dayKey: String
    var date: Date
    var selectedCoverImageURL: String?
    var availableCoverImageURLs: [String]
    var dominantHexColors: [String]
    var savedArticleIDs: [UUID]
    var savedQuoteIDs: [UUID]
    var loggedBookActivityIDs: [UUID]

    var hasActivity: Bool {
        !savedArticleIDs.isEmpty || !savedQuoteIDs.isEmpty || !loggedBookActivityIDs.isEmpty
    }

    var primaryColorHex: String {
        dominantHexColors.first ?? "#9E785F"
    }

    var secondaryColorHex: String {
        dominantHexColors.dropFirst().first ?? "#D9C7B8"
    }

    init(
        date: Date = Date(),
        selectedCoverImageURL: String? = nil,
        availableCoverImageURLs: [String] = [],
        dominantHexColors: [String] = ["#9E785F", "#D9C7B8"],
        savedArticleIDs: [UUID] = [],
        savedQuoteIDs: [UUID] = [],
        loggedBookActivityIDs: [UUID] = []
    ) {
        self.dayKey = date.diaryDayKey
        self.date = Calendar.current.startOfDay(for: date)
        self.selectedCoverImageURL = selectedCoverImageURL
        self.availableCoverImageURLs = availableCoverImageURLs
        self.dominantHexColors = dominantHexColors
        self.savedArticleIDs = savedArticleIDs
        self.savedQuoteIDs = savedQuoteIDs
        self.loggedBookActivityIDs = loggedBookActivityIDs
    }
}
