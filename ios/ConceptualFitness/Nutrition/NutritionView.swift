import SwiftUI

enum NutritionSettings {
    static let hidesNumbers = "hidesNutritionNumbers"
    static let showsDashboardCard = "showsNutritionCard"
}

struct NutritionView: View {
    @ObservedObject var store: NutritionStore
    let refresh: () async -> Void
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @AppStorage(NutritionSettings.showsDashboardCard) private var showsDashboardCard = true
    @Environment(\.profileUnits) private var units
    @State private var selectedDate: String?
    @State private var sheet: NutritionSheet?

    private var date: String { selectedDate ?? store.today }
    private var day: NutritionDay { store.day(date) }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    dayPicker
                    if let message = store.message { status(message) }
                    if store.isWaitingForFirstSync {
                        ProgressView("Loading your food and water…").frame(maxWidth: .infinity, minHeight: 240)
                    } else {
                        NutritionTotals(day: day, isToday: date == store.today, hidesNumbers: hidesNumbers)
                        logButton
                        meals
                        water
                        if !hidesNumbers { NutritionTrend(store: store) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .refreshable { await refresh() }
        }
        .navigationTitle("Nutrition")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Toggle("Hide numbers", isOn: $hidesNumbers)
                    Toggle("Show on Dashboard", isOn: $showsDashboardCard)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Nutrition settings")
            }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .newFood: FoodEditor(store: store, log: nil, date: date)
            case .food(let log) where log.isImported: FoodDetails(log: log, timezone: store.timezone, hidesNumbers: hidesNumbers)
            case .food(let log): FoodEditor(store: store, log: log, date: date)
            case .water: WaterEditor(store: store, date: date)
            case .calendar: NutritionCalendar(date: date, today: store.today) { selectedDate = $0 == store.today ? nil : $0 }
            }
        }
        .task { await store.synchronize() }
    }

    private var dayPicker: some View {
        HStack {
            dayButton("Previous day", symbol: "chevron.left") { selectedDate = JournalDay.previous(date) }
            Spacer(minLength: 4)
            Button { sheet = .calendar } label: {
                Text(JournalDay.title(date, today: store.today))
                    .font(.title3.weight(.bold))
                    .foregroundStyle(HealthTheme.ink)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Choose a day")
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            dayButton("Next day", symbol: "chevron.right") {
                let next = JournalDay.next(date)
                selectedDate = next >= store.today ? nil : next
            }
            .disabled(date >= store.today)
            .opacity(date >= store.today ? 0.3 : 1)
        }
    }

    private func dayButton(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func status(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message).secondaryInk(.footnote).accessibilityIdentifier("nutrition.status")
            Button { Task { await store.synchronize() } } label: {
                Text("Retry")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HealthTheme.ink)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(store.isSyncing)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(cornerRadius: 16)
    }

    private var logButton: some View {
        Button { sheet = .newFood } label: { PrimaryActionLabel(title: "Log food") }
            .buttonStyle(.pressScale)
            .disabled(store.storageBlocked)
            .opacity(store.storageBlocked ? 0.4 : 1)
            .accessibilityIdentifier("nutrition.logFood")
    }

    private var meals: some View {
        ForEach(Meal.allCases.map(Optional.some) + [nil], id: \.self) { meal in
            let food = day.food(in: meal)
            if !food.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    mealHeader(meal?.title ?? "No meal set", calories: food.count > 1 ? NutritionDay.total(.calories, of: food) : nil)
                    VStack(spacing: 0) {
                        ForEach(Array(food.enumerated()), id: \.element.id) { index, log in
                            if index > 0 { FitnessDivider(leading: 16) }
                            Button { sheet = .food(log) } label: {
                                FoodRow(log: log, timezone: store.timezone, hidesNumbers: hidesNumbers)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .panelSurface(cornerRadius: 22)
                }
                .padding(.top, 8)
            }
        }
    }

    private func mealHeader(_ title: String, calories: Double?) -> some View {
        AdaptiveRow(alignment: .firstTextBaseline, spacing: 8) {
            NutritionSectionTitle(title: title).frame(maxWidth: .infinity, alignment: .leading)
            if !hidesNumbers, let calories = Nutrient.calories.text(calories) {
                Text(calories).secondaryInk(.subheadline.weight(.semibold)).monospacedDigit().padding(.leading, 4)
            }
        }
        .padding(.trailing, 4)
    }

    private var water: some View {
        VStack(alignment: .leading, spacing: 8) {
            NutritionSectionTitle(title: "Water")
            VStack(alignment: .leading, spacing: 14) {
                Button { sheet = .water } label: {
                    HStack {
                        Label(waterText, systemImage: "drop.fill")
                            .font(.system(.title3, design: .rounded, weight: .bold))
                            .foregroundStyle(HealthTheme.ink)
                        Spacer(minLength: 8)
                        DisclosureChevron()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Water, \(waterText)")
                .accessibilityHint("Add another amount or remove one")
                AdaptiveRow(spacing: 10) {
                    ForEach(units.quickVolumes, id: \.self) { volume in
                        Button { store.addWater(volume, on: date) } label: {
                            Text("+ \(units.volumeText(volume))")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(HealthTheme.ink)
                                .frame(maxWidth: .infinity, minHeight: 48)
                                .background(HealthTheme.track, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(.pressScale)
                        .accessibilityLabel("Add \(units.volume(volume).formatted(.number.precision(.fractionLength(0)))) \(units.volumeName) of water")
                    }
                }
                .disabled(store.storageBlocked)
            }
            .paddedPanel(16, cornerRadius: 22)
        }
        .padding(.top, 8)
    }

    private var waterText: String {
        guard let total = day.waterMl else { return "None logged" }
        return hidesNumbers ? "Logged" : units.volumeText(total)
    }
}

private enum NutritionSheet: Identifiable {
    case newFood
    case food(NutritionLog<FoodValue>)
    case water
    case calendar

    var id: String {
        switch self {
        case .newFood: "new"
        case .food(let log): log.id
        case .water: "water"
        case .calendar: "calendar"
        }
    }
}

struct NutritionSectionTitle: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(.title3, design: .rounded, weight: .bold))
            .padding(.leading, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct NutritionTotals: View {
    let day: NutritionDay
    let isToday: Bool
    let hidesNumbers: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if day.food.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No food logged").font(.headline)
                    Text(isToday ? "Log something to see today’s totals." : "Totals show once something is logged for this day.")
                        .secondaryInk(.subheadline)
                }
                .accessibilityElement(children: .combine)
            } else if hidesNumbers {
                Label("Food logged", systemImage: "checkmark.circle.fill").font(.headline)
            } else {
                calories
                AdaptiveRow {
                    ForEach(Nutrient.macros) { macro($0) }
                }
                let others = Nutrient.others.filter { day.total($0) != nil }
                if !others.isEmpty {
                    FitnessDivider()
                    VStack(spacing: 8) {
                        ForEach(others) { nutrient in
                            LabeledContent(nutrient.title, value: nutrient.text(day.total(nutrient)) ?? "")
                                .font(.subheadline)
                        }
                    }
                }
                if day.hasPartialTotals {
                    Text("Some foods don’t list every amount, so totals may be low.").secondaryInk(.footnote)
                }
            }
        }
        .paddedPanel(cornerRadius: 22)
    }

    private var calories: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(day.total(.calories).map(Nutrient.calories.number) ?? "--")
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(HealthTheme.ink)
            Text(Nutrient.calories.unit).secondaryInk(.headline)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Calories, \(Nutrient.calories.text(day.total(.calories)) ?? "unknown")")
    }

    private func macro(_ nutrient: Nutrient) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(nutrient.title).secondaryInk(.footnote.weight(.semibold))
            Text(nutrient.text(day.total(nutrient)) ?? "--")
                .font(.system(.title3, design: .rounded, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(HealthTheme.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(nutrient.title), \(nutrient.text(day.total(nutrient)) ?? "unknown")")
    }
}

/// A row that becomes a column at the accessibility text sizes.
private struct AdaptiveRow<Content: View>: View {
    var alignment = VerticalAlignment.top
    var spacing: CGFloat = 12
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: alignment, spacing: spacing))
        layout { content }
    }
}

private struct FoodRow: View {
    let log: NutritionLog<FoodValue>
    let timezone: String
    let hidesNumbers: Bool

    var body: some View {
        if let value = log.value {
            HStack(spacing: 12) {
                AdaptiveRow(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(value.displayName)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(HealthTheme.ink)
                            .multilineTextAlignment(.leading)
                        Text(details(value)).secondaryInk(.footnote).multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !hidesNumbers {
                        Text(Nutrient.calories.text(value.caloriesKcal) ?? "--")
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(HealthTheme.ink)
                            .accessibilityLabel(Nutrient.calories.text(value.caloriesKcal) ?? "Calories unknown")
                    }
                }
                DisclosureChevron()
            }
            .padding(16)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
    }

    private func details(_ value: FoodValue) -> String {
        [NutritionTime.clock(value.loggedAt, timezone: timezone), value.sourceName].compactMap(\.self).joined(separator: " · ")
    }
}

private struct NutritionTrend: View {
    private enum Metric: String, CaseIterable, Identifiable {
        case calories = "Calories"
        case protein = "Protein"
        case water = "Water"
        var id: Self { self }
    }

    @ObservedObject var store: NutritionStore
    @Environment(\.profileUnits) private var units
    @State private var metric = Metric.calories
    @State private var selectedID: String?

    var body: some View {
        let points = points
        VStack(alignment: .leading, spacing: 8) {
            NutritionSectionTitle(title: "Last 7 days")
            VStack(alignment: .leading, spacing: 14) {
                Picker("Show", selection: $metric) {
                    ForEach(Metric.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if points.latest == nil {
                    Text("Nothing logged in the last 7 days.").secondaryInk(.subheadline)
                } else {
                    MetricBarChart(points: points, timeframe: .week, style: style, selectedID: $selectedID)
                        .frame(height: 200)
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                    if let selected = points.selected(selectedID, default: \.latest) {
                        ChartReadout(title: selected.readoutLabel, subtitle: average(points),
                                     value: text(selected.value))
                    }
                }
            }
            .paddedPanel(16, cornerRadius: 22)
        }
        .padding(.top, 8)
    }

    private var points: [MetricBarPoint] {
        JournalDay.week(endingOn: store.today).map { item in
            MetricBarPoint(id: item.id, axisLabel: item.letter,
                           readoutLabel: JournalDay.title(item.id, today: store.today), value: value(on: item.id))
        }
    }

    private func value(on date: String) -> Double? {
        let day = store.day(date)
        switch metric {
        case .calories: return day.total(.calories)
        case .protein: return day.total(.protein)
        case .water: return day.waterMl.map(units.volume)
        }
    }

    private func average(_ points: [MetricBarPoint]) -> String {
        let earlier = points.filter { $0.id != store.today }.compactMap(\.value)
        guard !earlier.isEmpty else { return "No earlier days to compare" }
        return "\(text(earlier.reduce(0, +) / Double(earlier.count))) average before today"
    }

    private func text(_ value: Double?) -> String {
        guard let value else { return "Not logged" }
        let unit = metric == .water ? units.volumeSymbol : metric == .protein ? Nutrient.protein.unit : Nutrient.calories.unit
        return "\(wholeNumberText(value)) \(unit)"
    }

    private var style: MetricBarStyle {
        let color = HealthTheme.color(for: metric == .water ? .activity : .energy)
        return MetricBarStyle(
            yAxisWidth: 38, barWidth: 8...24, color: { _, _ in color }, defaultReadout: \.latest,
            text: text, tickText: compactNumberText
        )
    }
}

private struct NutritionCalendar: View {
    let today: String
    let choose: (String) -> Void
    private let calendar: Calendar
    @State private var selection: Date
    @Environment(\.dismiss) private var dismiss

    init(date: String, today: String, choose: @escaping (String) -> Void) {
        self.today = today
        self.choose = choose
        var calendar = JournalDay.utcCalendar
        calendar.firstWeekday = Calendar.current.firstWeekday
        self.calendar = calendar
        _selection = State(initialValue: JournalDay.date(date))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                DatePicker("Day", selection: $selection, in: ...JournalDay.date(today), displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .environment(\.timeZone, .gmt)
                    .environment(\.calendar, calendar)
                    .padding(.horizontal, 16)
            }
            .background(HealthTheme.page)
            .navigationTitle("Choose a day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        choose(JournalCoding.day(selection, timezone: "UTC"))
                        dismiss()
                    }
                }
            }
        }
        .tint(HealthTheme.ink)
        .presentationDetents([.medium, .large])
    }
}

struct NutritionDashboardCard: View {
    @ObservedObject var store: NutritionStore
    let open: () -> Void
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @AppStorage(NutritionSettings.showsDashboardCard) private var isShown = true
    @Environment(\.profileUnits) private var units

    var body: some View {
        if isShown {
            Button(action: open) {
                HStack(spacing: 14) {
                    AdaptiveRow(alignment: .center, spacing: 14) {
                        Image(systemName: "fork.knife")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(HealthTheme.color(for: .energy))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Nutrition").font(.headline).foregroundStyle(HealthTheme.ink)
                            Text(Self.unbroken(Self.summary(store.day(store.today), units: units, hidesNumbers: hidesNumbers)))
                                .secondaryInk(.subheadline)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    Spacer(minLength: 8)
                    DisclosureChevron()
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .panelSurface(cornerRadius: 20)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressScale)
            .accessibilityElement(children: .combine)
            .accessibilityHint("Opens Nutrition")
        }
    }

    private static func unbroken(_ summary: String) -> String {
        summary.components(separatedBy: " · ").map { $0.replacing(" ", with: "\u{00A0}") }.joined(separator: " · ")
    }

    static func summary(_ day: NutritionDay, units: ProfileUnits, hidesNumbers: Bool) -> String {
        if day.isEmpty { return "Nothing logged today" }
        if hidesNumbers { return "Logged today" }
        var parts: [String] = []
        if !day.food.isEmpty { parts.append(Nutrient.calories.text(day.total(.calories)) ?? "Food logged") }
        if let protein = Nutrient.protein.text(day.total(.protein)) { parts.append("\(protein) protein") }
        if let water = day.waterMl { parts.append("\(units.volumeText(water)) water") }
        return parts.joined(separator: " · ")
    }
}
