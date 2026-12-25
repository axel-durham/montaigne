import SwiftData
import SwiftUI

/// Hobonichi Techo-inspired Reading Diary:
/// Focuses gently on going from 0 → 1 reading action per day (saving a link, highlighting a quote,
/// or syncing a Kindle / Goodreads / Margins reading day). No daily counters, no streak warnings:
/// active days bloom with an illustration or book cover; quiet days stay calmly blank.
struct ReadingDiaryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \DiaryEntry.date, order: .reverse) private var diaryEntries: [DiaryEntry]
    @Query(sort: \BookReadingActivity.activityDate, order: .reverse) private var bookActivities: [BookReadingActivity]

    enum CalendarMode: String, CaseIterable {
        case month = "Month"
        case week = "Week"
    }

    @State private var mode: CalendarMode = .month
    @State private var displayedMonth: Date = Date()
    @State private var selectedEntry: DiaryEntry?
    @State private var showingAccountsHub = false

    private let calendar = Calendar.current
    private let weekdays = ["S", "M", "T", "W", "T", "F", "S"]

    private var entriesByDayKey: [String: DiaryEntry] {
        Dictionary(uniqueKeysWithValues: diaryEntries.map { ($0.dayKey, $0) })
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    headerControls

                    if mode == .month {
                        monthGrid
                    } else {
                        weekTimeline
                    }

                    quietPhilosophyFooter
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .background(AppTheme.paperBackground)
            .navigationTitle("Reading Diary")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingAccountsHub = true
                    } label: {
                        Label("Sync Books", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            }
            .sheet(item: $selectedEntry) { entry in
                DiaryDayDetailView(entry: entry)
            }
            .sheet(isPresented: $showingAccountsHub) {
                AccountConnectionsView()
            }
        }
    }

    // MARK: - Month / Week Switcher & Navigation

    private var headerControls: some View {
        VStack(spacing: 12) {
            Picker("Calendar View", selection: $mode) {
                ForEach(CalendarMode.allCases, id: \.self) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            HStack {
                Button {
                    shiftDisplayedPeriod(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .padding(8)
                        .background(AppTheme.cardSurface)
                        .clipShape(Circle())
                }

                Spacer()

                Text(DateFormatters.monthYear.string(from: displayedMonth))
                    .font(AppTheme.serifTitle(21, weight: .semibold))
                    .foregroundStyle(AppTheme.primaryInk)

                Spacer()

                Button {
                    shiftDisplayedPeriod(by: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .padding(8)
                        .background(AppTheme.cardSurface)
                        .clipShape(Circle())
                }
            }
        }
    }

    // MARK: - Monthly Grid (Hobonichi Square Tiles)

    private var monthGrid: some View {
        let days = daysInDisplayedMonth()
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 7)

        return VStack(spacing: 10) {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(weekdays.enumerated()), id: \.offset) { _, symbol in
                    Text(symbol)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AppTheme.secondaryInk)
                }
            }

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(days.enumerated()), id: \.offset) { _, date in
                    if let date {
                        monthDayCell(for: date)
                    } else {
                        Color.clear.aspectRatio(0.84, contentMode: .fit)
                    }
                }
            }
        }
        .padding(14)
        .background(AppTheme.cardSurface)
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(AppTheme.subtleBorder, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    private func monthDayCell(for date: Date) -> some View {
        let key = date.diaryDayKey
        let entry = entriesByDayKey[key]
        let dayNum = calendar.component(.day, from: date)
        let isToday = calendar.isDateInToday(date)

        return Button {
            if let entry, entry.hasActivity {
                selectedEntry = entry
            }
        } label: {
            Color.clear
                .aspectRatio(0.84, contentMode: .fit)
                .overlay {
                    if let entry, entry.hasActivity {
                        if let cover = KindleSyncService.highResAmazonCoverURL(entry.selectedCoverImageURL),
                           let url = URL(string: cover) {
                            AsyncImage(url: url) { phase in
                                switch phase {
                                case .success(let image):
                                    image
                                        .resizable()
                                        .scaledToFill()
                                default:
                                    tintedDayFill(entry)
                                }
                            }
                        } else {
                            tintedDayFill(entry)
                        }
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(AppTheme.paperBackground)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(isToday ? AppTheme.accentTerracotta : AppTheme.subtleBorder, lineWidth: isToday ? 1.5 : 1)
                            )
                    }
                }
                .overlay(alignment: .topLeading) {
                    Text("\(dayNum)")
                        .font(.caption2.weight(isToday ? .bold : .medium))
                        .foregroundStyle(
                            (entry?.hasActivity == true) ? .white : AppTheme.secondaryInk
                        )
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(
                            (entry?.hasActivity == true)
                                ? Color.black.opacity(0.42)
                                : Color.clear
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .padding(4)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(entry?.hasActivity != true)
    }

    // MARK: - Week-by-Week Planner View

    private var weekTimeline: some View {
        let weekDates = currentWeekDates()
        return VStack(spacing: 10) {
            ForEach(weekDates, id: \.self) { date in
                let key = date.diaryDayKey
                let entry = entriesByDayKey[key]
                let dayBooks = bookActivities.filter { $0.diaryDayKey == key }

                Button {
                    if let entry, entry.hasActivity {
                        selectedEntry = entry
                    }
                } label: {
                    HStack(spacing: 14) {
                        VStack(spacing: 2) {
                            Text(date.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(AppTheme.secondaryInk)
                            Text("\(calendar.component(.day, from: date))")
                                .font(AppTheme.serifTitle(20, weight: .bold))
                                .foregroundStyle(calendar.isDateInToday(date) ? AppTheme.accentTerracotta : AppTheme.primaryInk)
                        }
                        .frame(width: 46)

                        if let entry, entry.hasActivity {
                            if let cover = entry.selectedCoverImageURL, let url = URL(string: cover) {
                                AsyncImage(url: url) { phase in
                                    if case .success(let img) = phase {
                                        img.resizable().aspectRatio(contentMode: .fill)
                                    } else {
                                        tintedDayFill(entry)
                                    }
                                }
                                .frame(width: 52, height: 64)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            } else {
                                tintedDayFill(entry)
                                    .frame(width: 52, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text(weekRowHeadline(entry: entry, books: dayBooks))
                                    .font(AppTheme.serifTitle(15, weight: .medium))
                                    .foregroundStyle(AppTheme.primaryInk)
                                    .lineLimit(2)
                                Text(weekRowSources(entry: entry, books: dayBooks))
                                    .font(.caption)
                                    .foregroundStyle(AppTheme.secondaryInk)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Quiet day")
                                .font(.subheadline)
                                .foregroundStyle(AppTheme.secondaryInk.opacity(0.5))
                            Spacer()
                        }
                    }
                    .padding(14)
                    .background(
                        entry?.hasActivity == true
                            ? Color(hex: entry?.primaryColorHex ?? "#9E785F").opacity(0.09)
                            : AppTheme.cardSurface
                    )
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(AppTheme.subtleBorder, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .disabled(entry?.hasActivity != true)
            }
        }
    }

    private var quietPhilosophyFooter: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "leaf")
                .foregroundStyle(AppTheme.accentSage)
                .padding(.top, 2)
            Text("One saved essay, one quote, or a synced Kindle / Goodreads / Margins reading day fills a square. Empty days stay blank—no streaks, no guilt.")
                .font(.caption)
                .foregroundStyle(AppTheme.secondaryInk)
        }
        .padding(14)
        .background(AppTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(AppTheme.subtleBorder, lineWidth: 1))
    }

    // MARK: - Helpers

    private func tintedDayFill(_ entry: DiaryEntry) -> some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(hex: entry.primaryColorHex),
                    Color(hex: entry.secondaryColorHex)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: fallbackSymbol(for: entry))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))
                .padding(.top, 12)
        }
    }

    private func fallbackSymbol(for entry: DiaryEntry) -> String {
        if !entry.loggedBookActivityIDs.isEmpty { return "book.closed.fill" }
        if !entry.savedQuoteIDs.isEmpty { return "quote.opening" }
        return "doc.text.fill"
    }

    private func weekRowHeadline(entry: DiaryEntry, books: [BookReadingActivity]) -> String {
        if let firstBook = books.first {
            return firstBook.bookTitle
        }
        if !entry.savedQuoteIDs.isEmpty {
            return "Collected passages & reading notes"
        }
        return "Saved longform reading"
    }

    private func weekRowSources(entry: DiaryEntry, books: [BookReadingActivity]) -> String {
        var tags: [String] = []
        if !entry.savedArticleIDs.isEmpty { tags.append("Essays") }
        if !entry.savedQuoteIDs.isEmpty { tags.append("Quotes") }
        let bookSources = Set(books.map(\.source.rawValue)).sorted()
        tags.append(contentsOf: bookSources)
        return tags.joined(separator: " · ")
    }

    private func shiftDisplayedPeriod(by offset: Int) {
        let component: Calendar.Component = (mode == .month) ? .month : .weekOfYear
        if let next = calendar.date(byAdding: component, value: offset, to: displayedMonth) {
            displayedMonth = next
        }
    }

    private func daysInDisplayedMonth() -> [Date?] {
        guard let monthInterval = calendar.dateInterval(of: .month, for: displayedMonth),
              let dayRange = calendar.range(of: .day, in: .month, for: displayedMonth) else {
            return []
        }
        let firstWeekday = calendar.component(.weekday, from: monthInterval.start)
        let leadingBlanks = max(0, firstWeekday - 1)
        var result: [Date?] = Array(repeating: nil, count: leadingBlanks)

        for day in dayRange {
            if let date = calendar.date(byAdding: .day, value: day - 1, to: monthInterval.start) {
                result.append(date)
            }
        }
        return result
    }

    private func currentWeekDates() -> [Date] {
        guard let interval = calendar.dateInterval(of: .weekOfYear, for: displayedMonth) else {
            return []
        }
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: interval.start) }
    }
}
