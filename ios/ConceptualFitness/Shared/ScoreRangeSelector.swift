import SwiftUI

enum ScoreTimeframe: String, CaseIterable, Identifiable {
    case day
    case week
    case month
    case year

    var id: String { rawValue }

    var title: String {
        rawValue.sentenceCased
    }

    var calendarComponent: Calendar.Component {
        switch self {
        case .day: return .day
        case .week: return .weekOfYear
        case .month: return .month
        case .year: return .year
        }
    }
}

extension String {
    var sentenceCased: String {
        prefix(1).uppercased() + dropFirst()
    }
}

struct ScoreCalendarSelection: Identifiable {
    let id = UUID()
    let timeframe: ScoreTimeframe
    let date: Date
}

struct ScoreRangeNavigator: View {
    let timeframe: ScoreTimeframe
    let metricName: String
    @Binding var selectedDate: Date
    @Binding var calendarSelection: ScoreCalendarSelection?
    @Environment(\.dynamicTypeSize) private var typeSize

    private let calendar = ScoreDateFormatters.calendar

    var body: some View {
        HStack(spacing: 0) {
            Button {
                selectedDate = shiftedDate(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.subheadline.weight(.bold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Previous \(timeframe.rawValue)")

            Button {
                calendarSelection = ScoreCalendarSelection(timeframe: timeframe, date: selectedDate)
            } label: {
                Text(rangeTitle)
                    .font(.system(.body, design: .rounded, weight: .bold))
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                    .minimumScaleFactor(0.72)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Select \(metricName) \(timeframe.rawValue)")

            Button {
                selectedDate = shiftedDate(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.bold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canMoveForward)
            .opacity(canMoveForward ? 1 : 0.35)
            .accessibilityLabel("Next \(timeframe.rawValue)")
        }
        .panelSurface(cornerRadius: 23)
    }

    private var rangeTitle: String {
        ScoreDateFormatters.rangeTitle(for: timeframe, date: selectedDate, calendar: calendar)
    }

    private var canMoveForward: Bool {
        periodStart(for: shiftedDate(by: 1)) <= periodStart(for: Date())
    }

    private func shiftedDate(by value: Int) -> Date {
        calendar.date(byAdding: timeframe.calendarComponent, value: value, to: selectedDate)
            ?? selectedDate
    }

    private func periodStart(for date: Date) -> Date {
        calendar.dateInterval(of: timeframe.calendarComponent, for: date)?.start
            ?? calendar.startOfDay(for: date)
    }
}

struct ScoreCalendarPicker: View {
    let metricName: String
    let selection: ScoreCalendarSelection
    let onSelect: (Date) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draftDate: Date

    init(metricName: String, selection: ScoreCalendarSelection, onSelect: @escaping (Date) -> Void) {
        self.metricName = metricName
        self.selection = selection
        self.onSelect = onSelect
        _draftDate = State(initialValue: selection.date)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                DatePicker(
                    "Select \(selection.timeframe.rawValue)",
                    selection: $draftDate,
                    in: ...Date(),
                    displayedComponents: .date
                )
                .datePickerStyle(.graphical)
                .padding(.horizontal)

                Text("The selected date anchors the \(selection.timeframe.rawValue) shown on the \(metricName) page.")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .navigationTitle("Select \(selection.timeframe.title)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onSelect(draftDate)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

enum ScoreDateFormatters {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.firstWeekday = 2
        return calendar
    }()

    static let apiDate = formatter("yyyy-MM-dd")
    static let weekday = formatter("E")
    static let compactDate = formatter("d MMM")
    static let weekdayDate = formatter("E d MMM")
    static let compactDateWithYear = formatter("d MMM yy")
    static let monthYear = formatter("MMMM yyyy")
    static let year = formatter("yyyy")
    static let month = formatter("MMM")
    static let dayOfMonth = formatter("d")

    private static func formatter(_ dateFormat: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = dateFormat
        return formatter
    }

    static func date(fromDay value: String) -> Date? {
        FixedFormatDateParser.day(value, in: apiDate.timeZone) ?? apiDate.date(from: value)
    }

    static func startOfTomorrow() -> Date {
        let today = calendar.startOfDay(for: Date())
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)
        return calendar.startOfDay(for: tomorrow)
    }

    static func groupedByMonth<Item>(_ items: [(date: Date, item: Item)]) -> [(month: Date, items: [Item])] {
        var months: [Date: [Item]] = [:]
        var current: DateInterval?
        for (date, item) in items {
            if current.map({ date < $0.start || date >= $0.end }) ?? true {
                current = calendar.dateInterval(of: .month, for: date)
            }
            guard let month = current?.start else { continue }
            months[month, default: []].append(item)
        }
        return months.sorted { $0.key < $1.key }.map { (month: $0.key, items: $0.value) }
    }

    static func axisLabel(for date: Date, timeframe: ScoreTimeframe) -> String {
        switch timeframe {
        case .day, .week: return weekday.string(from: date)
        case .month: return dayOfMonth.string(from: date)
        case .year: return month.string(from: date)
        }
    }

    static func readoutLabel(
        for date: Date,
        timeframe: ScoreTimeframe,
        showsWeekday: Bool
    ) -> String {
        if timeframe == .year {
            return monthYear.string(from: date)
        }
        return (showsWeekday ? weekdayDate : compactDate).string(from: date)
    }

    static func weekdayLabel(from value: String) -> String {
        label(from: value, using: weekday)
    }

    static func shortDateLabel(from value: String) -> String {
        label(from: value, using: compactDate)
    }

    static func dayOfMonthLabel(from value: String) -> String {
        label(from: value, using: dayOfMonth)
    }

    static func monthLabel(from value: String) -> String {
        label(from: value, using: month)
    }

    static func monthReadoutLabel(from value: String) -> String {
        label(from: value, using: monthYear)
    }

    static func weeklySelectedDateLabel(from value: String) -> String {
        label(from: value, using: weekdayDate)
    }

    private static func label(from value: String, using formatter: DateFormatter) -> String {
        date(fromDay: value).map(formatter.string) ?? value
    }

    static func rangeTitle(for timeframe: ScoreTimeframe, date: Date, calendar: Calendar) -> String {
        switch timeframe {
        case .day:
            return dayTitle(date, calendar: calendar)
        case .week:
            let interval = calendar.dateInterval(of: .weekOfYear, for: date)
            let start = interval?.start ?? calendar.startOfDay(for: date)
            let end = calendar.date(byAdding: .day, value: 6, to: start) ?? start
            return "\(dayTitle(start, calendar: calendar)) - \(dayTitle(end, calendar: calendar))"
        case .month:
            return monthYear.string(from: date)
        case .year:
            return year.string(from: date)
        }
    }

    private static func dayTitle(_ date: Date, calendar: Calendar) -> String {
        if calendar.component(.year, from: date) == calendar.component(.year, from: Date()) {
            return compactDate.string(from: date)
        }
        return compactDateWithYear.string(from: date)
    }
}

extension Array where Element == BaselineMetricChartPoint {
    func elapsedByDate() -> [(date: Date, item: BaselineMetricChartPoint)] {
        let tomorrow = ScoreDateFormatters.startOfTomorrow()
        return compactMap { point in
            guard let day = point.date, let date = ScoreDateFormatters.date(fromDay: day), date < tomorrow else { return nil }
            return (date, point)
        }
    }
}
