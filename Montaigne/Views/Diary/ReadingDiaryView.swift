import SwiftData
import SwiftUI

/// Hobonichi Techo-inspired Reading Diary matching Celine Nguyen's Montaigne:
/// - Month view: edge-to-edge zero-gap calendar grid, full-bleed cover art squares,
///   white top-right day numbers, serif small-caps month headers, and "N DAYS OF MONTAIGNE" footer.
/// - Week view: "WEEK of NOVEMBER 23" serif headers with horizontal scrolling day-card strips.
/// - Pure 0→1 philosophy for magazines, Substacks, and saved quotes—blank quiet days, zero streak guilt.
struct ReadingDiaryView: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \DiaryEntry.date, order: .forward) private var diaryEntries: [DiaryEntry]

    enum DiaryMode {
        case month
        case week
    }

    @State private var mode: DiaryMode = .month
    @State private var selectedEntry: DiaryEntry?

    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2 // Monday-first Hobonichi layout (M Tu W Th F Sa Su)
        return cal
    }

    private let weekdayHeaders = ["M", "Tu", "W", "Th", "F", "Sa", "Su"]

    private var activeEntries: [DiaryEntry] {
        diaryEntries.filter(\.hasActivity)
    }

    private var entriesByDayKey: [String: DiaryEntry] {
        Dictionary(uniqueKeysWithValues: activeEntries.map { ($0.dayKey, $0) })
    }

    private var firstActiveDayKey: String? {
        activeEntries.first?.dayKey
    }

    /// Returns months from earliest activity (or 2 months ago) through the current month.
    private var displayedMonths: [Date] {
        let cal = calendar
        let now = Date()
        let currentMonthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now
        let earliestEntryMonth: Date = {
            if let firstDate = activeEntries.first?.date,
               let start = cal.date(from: cal.dateComponents([.year, .month], from: firstDate)) {
                return start
            }
            return cal.date(byAdding: .month, value: -1, to: currentMonthStart) ?? currentMonthStart
        }()

        let minStart = min(
            earliestEntryMonth,
            cal.date(byAdding: .month, value: -1, to: currentMonthStart) ?? currentMonthStart
        )

        var months: [Date] = []
        var cursor = minStart
        while cursor <= currentMonthStart && months.count < 18 {
            months.append(cursor)
            guard let next = cal.date(byAdding: .month, value: 1, to: cursor) else { break }
            cursor = next
        }
        return months.isEmpty ? [currentMonthStart] : months
    }

    /// Returns Monday-anchored weeks covering recent activity up through this week.
    private var displayedWeeks: [Date] {
        let cal = calendar
        let now = cal.startOfDay(for: Date())
        let currentWeekStart = startOfWeek(for: now)
        let earliestWeekStart: Date = {
            if let first = activeEntries.first?.date {
                return startOfWeek(for: first)
            }
            return cal.date(byAdding: .weekOfYear, value: -3, to: currentWeekStart) ?? currentWeekStart
        }()

        let start = min(
            earliestWeekStart,
            cal.date(byAdding: .weekOfYear, value: -3, to: currentWeekStart) ?? currentWeekStart
        )

        var weeks: [Date] = []
        var cursor = start
        while cursor <= currentWeekStart && weeks.count < 24 {
            weeks.append(cursor)
            guard let next = cal.date(byAdding: .weekOfYear, value: 1, to: cursor) else { break }
            cursor = next
        }
        return weeks.reversed()
    }

    var body: some View {
        ZStack(alignment: .top) {
            AppTheme.paperBackground.ignoresSafeArea()

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 30) {
                        if mode == .month {
                            ForEach(displayedMonths, id: \.self) { monthStart in
                                monthSection(for: monthStart)
                                    .id(monthStart)
                            }
                            daysCounterFooter
                        } else {
                            ForEach(displayedWeeks, id: \.self) { weekStart in
                                weekSection(for: weekStart)
                                    .id(weekStart)
                            }
                        }
                    }
                    .padding(.top, 88)
                    .padding(.bottom, 110)
                }
                .onAppear {
                    if mode == .month, let last = displayedMonths.last {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            proxy.scrollTo(last, anchor: .bottom)
                        }
                    }
                }
            }

            topFloatingHeader
        }
        .toolbar(.hidden, for: .navigationBar)
        .enableSwipeBack()
        .navigationDestination(item: $selectedEntry) { entry in
            DiaryDayDetailView(entry: entry)
        }
    }

    // MARK: - Top Floating Header

    private var topFloatingHeader: some View {
        HStack {
            GlassCircleButton(systemName: "chevron.left", size: 40, iconSize: 16) {
                dismiss()
            }

            Spacer()

            Text("Reading diary")
                .font(AppTheme.uiTitle(18, weight: .semibold))
                .foregroundStyle(AppTheme.primaryInk)

            Spacer()

            GlassCircleButton(
                systemName: mode == .month ? "line.3.horizontal.decrease" : "calendar",
                size: 40,
                iconSize: 15
            ) {
                withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                    mode = (mode == .month) ? .week : .month
                }
            }
            .accessibilityLabel(mode == .month ? "Switch to Week View" : "Switch to Month View")
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(
            LinearGradient(
                colors: [
                    AppTheme.paperBackground,
                    AppTheme.paperBackground.opacity(0.92),
                    AppTheme.paperBackground.opacity(0.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
        )
    }

    // MARK: - Month View (Zero-Gap Hobonichi Grid)

    private func monthSection(for monthStart: Date) -> some View {
        let cells = monthGridCells(for: monthStart)
        let columns = Array(repeating: GridItem(.flexible(), spacing: 0), count: 7)

        return VStack(spacing: 14) {
            Text(DateFormatters.monthYear.string(from: monthStart).uppercased())
                .font(AppTheme.stationeryHeader(17))
                .tracking(1.6)
                .foregroundStyle(AppTheme.primaryInk)

            VStack(spacing: 0) {
                // Weekday header bar
                LazyVGrid(columns: columns, spacing: 0) {
                    ForEach(weekdayHeaders, id: \.self) { label in
                        Text(label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AppTheme.secondaryInk)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                }
                .overlay(alignment: .bottom) {
                    Rectangle().fill(AppTheme.subtleBorder).frame(height: 0.6)
                }

                // Zero-gap square day cells
                LazyVGrid(columns: columns, spacing: 0) {
                    ForEach(Array(cells.enumerated()), id: \.offset) { _, date in
                        monthCell(for: date)
                    }
                }
            }
            .background(AppTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(AppTheme.subtleBorder, lineWidth: 0.8)
            )
            .padding(.horizontal, 16)
        }
    }

    private func monthCell(for date: Date?) -> some View {
        Group {
            if let date {
                let entry = entriesByDayKey[date.diaryDayKey]
                let dayNum = calendar.component(.day, from: date)
                let isToday = calendar.isDateInToday(date)

                Button {
                    if let entry { selectedEntry = entry }
                } label: {
                    Color.clear
                        .aspectRatio(1.0, contentMode: .fit)
                        .overlay {
                            if let entry {
                                MontaigneCoverImage(urlString: entry.selectedCoverImageURL) {
                                    LinearGradient(
                                        colors: [
                                            Color(hex: entry.primaryColorHex),
                                            Color(hex: entry.secondaryColorHex)
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    )
                                }
                                .clipped()
                            } else {
                                AppTheme.cardSurface
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            Text("\(dayNum)")
                                .font(.system(size: 12, weight: entry != nil || isToday ? .semibold : .medium))
                                .foregroundStyle(entry != nil ? .white : AppTheme.primaryInk)
                                .shadow(color: entry != nil ? .black.opacity(0.45) : .clear, radius: 2, y: 1)
                                .padding(.top, 4)
                                .padding(.trailing, 5)
                        }
                        .overlay {
                            Rectangle()
                                .stroke(AppTheme.subtleBorder.opacity(0.7), lineWidth: 0.4)
                        }
                        .clipped()
                }
                .buttonStyle(.plain)
                .disabled(entry == nil)
            } else {
                Color.clear
                    .aspectRatio(1.0, contentMode: .fit)
                    .background(AppTheme.cardSurface)
                    .overlay {
                        Rectangle()
                            .stroke(AppTheme.subtleBorder.opacity(0.5), lineWidth: 0.4)
                    }
            }
        }
    }

    private var daysCounterFooter: some View {
        let count = activeEntries.count
        return VStack(spacing: 12) {
            VStack(spacing: 3) {
                Text("\(count) \(count == 1 ? "DAY" : "DAYS") OF")
                Text("MONTAIGNE")
            }
            .font(AppTheme.stationeryHeader(13))
            .tracking(1.8)
            .foregroundStyle(AppTheme.secondaryInk)

            HStack(spacing: 5) {
                Image(systemName: "sparkle")
                    .font(.system(size: 10))
                Circle()
                    .frame(width: 7, height: 7)
            }
            .foregroundStyle(AppTheme.tertiaryInk)
        }
        .padding(.top, 12)
        .padding(.bottom, 16)
    }

    // MARK: - Week-by-Week View (Horizontal Hobonichi Strips)

    private func weekSection(for weekStart: Date) -> some View {
        let dates = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: weekStart) }

        return VStack(alignment: .leading, spacing: 12) {
            // "WEEK of NOVEMBER 23" mixed regular + italic serif header
            (
                Text("WEEK ")
                    .font(AppTheme.stationeryHeader(16))
                    .tracking(1.2)
                    .foregroundColor(AppTheme.primaryInk)
                + Text("of ")
                    .font(.system(size: 16, weight: .regular, design: .serif).italic())
                    .foregroundColor(AppTheme.secondaryInk)
                + Text(DateFormatters.monthDay.string(from: weekStart).uppercased())
                    .font(AppTheme.stationeryHeader(16))
                    .tracking(1.2)
                    .foregroundColor(AppTheme.primaryInk)
            )
            .padding(.horizontal, 18)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(dates.enumerated()), id: \.offset) { idx, date in
                        weekDayCard(date: date, entry: entriesByDayKey[date.diaryDayKey])

                        if idx < dates.count - 1 {
                            Rectangle()
                                .fill(AppTheme.subtleBorder)
                                .frame(width: 0.7)
                        }
                    }
                }
                .background(AppTheme.cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(AppTheme.subtleBorder, lineWidth: 0.8)
                )
                .padding(.horizontal, 16)
            }
        }
    }

    private func weekDayCard(date: Date, entry: DiaryEntry?) -> some View {
        let dayNum = calendar.component(.day, from: date)
        let weekday = hobonichiWeekdayLabel(for: date)
        let isFirstMontaigneDay = (entry?.dayKey == firstActiveDayKey) && firstActiveDayKey != nil

        return Button {
            if let entry { selectedEntry = entry }
        } label: {
            VStack(spacing: 10) {
                HStack {
                    if isFirstMontaigneDay {
                        HStack(spacing: 3) {
                            Image(systemName: "sparkle")
                                .font(.system(size: 9))
                            Circle().frame(width: 6, height: 6)
                        }
                        .foregroundStyle(AppTheme.primaryInk)
                    } else {
                        Text(weekday)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AppTheme.primaryInk)
                    }
                    Spacer()
                    Text("\(dayNum)")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(AppTheme.secondaryInk)
                }

                if let entry {
                    MontaigneCoverImage(urlString: entry.selectedCoverImageURL) {
                        LinearGradient(
                            colors: [
                                Color.luminousWash(hex: entry.primaryColorHex, intensity: 0.45),
                                Color.luminousWash(hex: entry.secondaryColorHex, intensity: 0.25)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    Color.clear
                        .frame(width: 96, height: 96)
                }
            }
            .padding(10)
            .frame(width: 116)
        }
        .buttonStyle(.plain)
        .disabled(entry == nil)
    }

    // MARK: - Calendar Helpers

    private func startOfWeek(for date: Date) -> Date {
        let startOfDay = calendar.startOfDay(for: date)
        let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: startOfDay)
        return calendar.date(from: comps) ?? startOfDay
    }

    private func monthGridCells(for monthStart: Date) -> [Date?] {
        guard let range = calendar.range(of: .day, in: .month, for: monthStart) else { return [] }
        // weekday: 1=Sun, 2=Mon, ... 7=Sat -> convert to Monday=0 ... Sunday=6
        let rawWeekday = calendar.component(.weekday, from: monthStart)
        let leadingBlanks = (rawWeekday + 5) % 7

        var cells: [Date?] = Array(repeating: nil, count: leadingBlanks)
        for day in range {
            if let d = calendar.date(byAdding: .day, value: day - 1, to: monthStart) {
                cells.append(d)
            }
        }
        while cells.count % 7 != 0 {
            cells.append(nil)
        }
        return cells
    }

    private func hobonichiWeekdayLabel(for date: Date) -> String {
        switch calendar.component(.weekday, from: date) {
        case 1: return "Su"
        case 2: return "M"
        case 3: return "Tu"
        case 4: return "W"
        case 5: return "Th"
        case 6: return "F"
        case 7: return "Sa"
        default: return ""
        }
    }
}
