import SwiftUI

enum NutritionSettings {
    static let hidesNumbers = "hidesNutritionNumbers"
    static let showsDashboardCard = "showsNutritionCard"
}

struct NutritionView: View {
    @ObservedObject var store: NutritionStore
    let sex: String?
    let refresh: () async -> Void
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @AppStorage(NutritionSettings.showsDashboardCard) private var showsDashboardCard = true
    @Environment(\.profileUnits) private var units
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedDate: String?
    @State private var choiceCount = 0
    @State private var sheet: NutritionSheet?
    @State private var heroBehindBar = true
    @State private var heroBehindClock = true
    @State private var isAtTop = true

    private static let sectionSpacing: CGFloat = 28

    private var date: String { selectedDate ?? store.today }
    private var day: NutritionDay { store.day(date) }

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    hero
                    VStack(spacing: 10) {
                        actions
                        if let message = store.message { status(message) }
                    }
                    if !store.isWaitingForFirstSync {
                        entries
                        otherNutrients
                        if !hidesNumbers { NutritionTrend(store: store).padding(.top, Self.sectionSpacing) }
                    }
                }
                .padding(.horizontal, NutritionHero.sideInset)
                .padding(.bottom, 32)
            }
            .refreshable { await refresh() }
            .hidesTopScrollEdge(heroBehindBar)
            .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top < 4 } action: { isAtTop = $1 }
            .overlay(alignment: .top) { statusBarShade }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(heroBehindBar ? .dark : colorScheme, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { sheet = .calendar } label: { barIcon("calendar") }
                    .accessibilityLabel("Choose a day")
                Menu {
                    Button("Daily goals", systemImage: "target") { sheet = .goals }
                        .disabled(store.storageBlocked)
                    Toggle("Hide numbers", isOn: $hidesNumbers)
                    Toggle("Show on Dashboard", isOn: $showsDashboardCard)
                } label: {
                    barIcon("ellipsis")
                }
                .accessibilityLabel("Nutrition settings")
            }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .newFood: LogFoodPage(store: store, date: date)
            case .food(let log) where log.isImported: FoodDetails(store: store, id: log.id, hidesNumbers: hidesNumbers)
            case .food(let log): if let value = log.value { LoggedFoodSheet(store: store, log: log, value: value) }
            case .water: WaterEditor(store: store, date: date)
            case .goals: GoalsEditor(store: store, sex: sex)
            case .calendar: NutritionCalendar(date: date, today: store.today, choose: select)
            }
        }
        .task { await store.synchronize() }
        .task(id: date) { await store.loadBurned(on: date) }
    }

    private func select(_ day: String) {
        selectedDate = day == store.today ? nil : day
        choiceCount += 1
    }

    private func barIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).foregroundStyle(heroBehindBar ? .white : HealthTheme.ink)
            .environment(\.colorScheme, colorScheme)
    }

    private var shadesStatusBar: Bool { heroBehindClock && !isAtTop }

    private var statusBarShade: some View {
        Rectangle()
            .fill(.thinMaterial)
            .environment(\.colorScheme, .dark)
            .mask {
                LinearGradient(
                    stops: [.init(color: .black, location: 0.45), .init(color: .clear, location: 0.7)],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .ignoresSafeArea(edges: .top)
            .frame(height: 0)
            .opacity(shadesStatusBar ? 1 : 0)
            .animation(.easeOut(duration: 0.2), value: shadesStatusBar)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var hero: some View {
        NutritionHero(
            day: day, goals: store.goals(on: date), calorieRange: store.calorieRange(on: date), date: date,
            today: store.today, choiceCount: choiceCount, fullCalories: store.fullCalories(on: date),
            isLoading: store.isWaitingForFirstSync, hidesNumbers: hidesNumbers,
            hasLogs: { !store.day($0).isEmpty }, choose: select
        )
        .padding(.bottom, -18)
        .onGeometryChange(for: Bool.self) { $0.frame(in: .global).maxY > 130 } action: { heroBehindBar = $0 }
        .onGeometryChange(for: Bool.self) { $0.frame(in: .global).maxY > 60 } action: { heroBehindClock = $0 }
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

    private var actions: some View {
        VStack(spacing: 10) {
            Button { sheet = .newFood } label: { PrimaryActionLabel(title: "Log food") }
                .buttonStyle(.pressScale)
                .accessibilityIdentifier("nutrition.logFood")
            AdaptiveRow(spacing: 10) {
                ForEach(units.quickVolumes, id: \.self) { volume in
                    Button { store.addWater(volume, on: date) } label: {
                        Label {
                            Text("+\(units.volumeText(volume))")
                        } icon: {
                            Image(systemName: "drop.fill").foregroundStyle(HealthTheme.color(for: .activity))
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(HealthTheme.ink)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .panelSurface(cornerRadius: 16)
                    }
                    .buttonStyle(.pressScale)
                    .accessibilityLabel("Add \(units.volumeNumber(volume)) \(units.volumeName) of water")
                }
            }
        }
        .disabled(store.storageBlocked)
        .opacity(store.storageBlocked ? 0.4 : 1)
    }

    private var entries: some View {
        VStack(alignment: .leading, spacing: 10) {
            NutritionSectionTitle(title: JournalDay.title(date, today: store.today))
            if day.entries.isEmpty {
                Text("Food and water you log appear here, along with what you log in Google Health or Apple Health.")
                    .secondaryInk(.subheadline)
                    .paddedPanel(16, cornerRadius: 22)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(day.entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { FitnessDivider(leading: 66) }
                        Button { open(entry) } label: {
                            NutritionEntryRow(
                                entry: entry, timezone: store.timezone, hidesNumbers: hidesNumbers,
                                isDuplicate: day.duplicates[entry.id] != nil
                            )
                        }
                        .buttonStyle(.pressScale)
                    }
                }
                .panelSurface(cornerRadius: 22)
            }
        }
        .padding(.top, Self.sectionSpacing)
    }

    private func open(_ entry: NutritionEntry) {
        switch entry {
        case .food(let log): sheet = .food(log)
        case .water: sheet = .water
        }
    }

    @ViewBuilder private var otherNutrients: some View {
        let known = Nutrient.others.filter { day.total($0) != nil }
        if !hidesNumbers, !known.isEmpty || day.hasPartialTotals {
            VStack(alignment: .leading, spacing: 12) {
                if !known.isEmpty {
                    AdaptiveRow {
                        ForEach(known) { MetricHeroStat(title: $0.title, value: $0.text(day.total($0)) ?? "") }
                    }
                }
                if day.hasPartialTotals {
                    Text("Some foods don’t list every amount, so totals may be low.").secondaryInk(.footnote)
                }
            }
            .paddedPanel(16, cornerRadius: 22)
            .padding(.top, 10)
        }
    }
}

private enum NutritionSheet: Identifiable {
    case newFood
    case food(NutritionLog<FoodValue>)
    case water
    case calendar
    case goals

    var id: String {
        switch self {
        case .newFood: "new"
        case .food(let log): log.id
        case .water: "water"
        case .calendar: "calendar"
        case .goals: "goals"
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

private struct NutritionEntryRow: View {
    let entry: NutritionEntry
    let timezone: String
    let hidesNumbers: Bool
    let isDuplicate: Bool
    @Environment(\.profileUnits) private var units
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        AdaptiveRow(alignment: .center) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: 40, height: 40)
                .background(tint.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(HealthTheme.ink)
                Text(details).secondaryInk(.subheadline)
                if let note {
                    HStack(spacing: 5) {
                        Image(systemName: note.symbol).accessibilityHidden(true)
                        Text(note.text)
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HealthTheme.ink)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !hidesNumbers {
                VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 0) {
                    Text(amount ?? "--")
                        .font(.system(.title3, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .strikethrough(entry.isLeftOut)
                        .foregroundStyle(entry.isLeftOut ? HealthTheme.secondaryInk : HealthTheme.ink)
                    Text(unit).secondaryInk(.caption)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(amount.map { "\($0) \(unit)" } ?? "Calories unknown")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var note: (text: String, symbol: String)? {
        if entry.isLeftOut { return ("Not counted", "minus.circle") }
        return isDuplicate ? ("Possible duplicate", "square.on.square") : nil
    }

    private var meal: Meal? {
        if case .food(let log) = entry { log.value?.meal } else { nil }
    }

    private var title: String {
        if case .food(let log) = entry { log.value?.displayName ?? "Food" } else { "Water" }
    }

    private var details: String {
        [NutritionTime.clock(entry.loggedAt, timezone: timezone), meal?.title].compactMap(\.self).joined(separator: " · ")
    }

    private var amount: String? {
        switch entry {
        case .food(let log): log.value?.caloriesKcal.map(Nutrient.calories.number)
        case .water(let log): log.value.map { units.volumeNumber($0.amountMl) }
        }
    }

    private var unit: String {
        if case .food = entry { Nutrient.calories.unit } else { units.volumeSymbol }
    }

    private var symbol: String {
        if case .water = entry { return "drop.fill" }
        return switch meal {
        case .breakfast: "sunrise.fill"
        case .lunch: "sun.max.fill"
        case .dinner: "moon.fill"
        case .snack: "carrot.fill"
        case nil: "fork.knife"
        }
    }

    private var tint: Color {
        if case .water = entry { return HealthTheme.color(for: .activity) }
        return switch meal {
        case .breakfast: HealthTheme.color(for: .temperature)
        case .lunch: HealthTheme.color(for: .energy)
        case .dinner: HealthTheme.color(for: .sleep)
        case .snack: HealthTheme.color(for: .readiness)
        case nil: NutritionPalette.accent
        }
    }
}

private struct NutritionTrend: View {
    private enum Metric: String, CaseIterable, Identifiable {
        case calories = "Calories"
        case protein = "Protein"
        case carbs = "Carbs"
        case fat = "Fat"
        case water = "Water"

        var id: Self { self }

        /// Nil for water, which is not part of a food.
        var nutrient: Nutrient? {
            switch self {
            case .calories: .calories
            case .protein: .protein
            case .carbs: .carbs
            case .fat: .fat
            case .water: nil
            }
        }

        var color: Color {
            switch self {
            case .calories, .protein: NutritionPalette.accent
            case .carbs: NutritionPalette.coralBar
            case .fat: NutritionPalette.honeyBar
            case .water: HealthTheme.color(for: .activity)
            }
        }
    }

    @ObservedObject var store: NutritionStore
    @Environment(\.profileUnits) private var units
    @State private var metric = Metric.calories
    @State private var selectedID: String?

    var body: some View {
        let points = points
        VStack(alignment: .leading, spacing: 10) {
            NutritionSectionTitle(title: "Last 7 days")
            VStack(alignment: .leading, spacing: 14) {
                Picker("Show", selection: $metric) {
                    ForEach(Metric.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if points.latest == nil {
                    Text("Nothing logged in the last 7 days.").secondaryInk(.subheadline)
                        .frame(maxWidth: .infinity, minHeight: hasLogs ? 200 : nil)
                    if hasLogs {
                        // Keeps the card as tall as it is for the other amounts, so the choices stay in place.
                        ChartReadout(title: "Yesterday", subtitle: "0 g average before today", value: "0 g").hidden()
                    }
                } else {
                    chart(points)
                        .frame(height: 200)
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                    if let selected = points.selected(selectedID, default: \.latest) {
                        ChartReadout(title: selected.readoutLabel, subtitle: goalText(selected) ?? average(points),
                                     value: text(selected.value))
                    }
                }
            }
            .paddedPanel(16, cornerRadius: 22)
        }
    }

    private var hasLogs: Bool {
        JournalDay.week(endingOn: store.today).contains { item in
            let day = store.day(item.id)
            return !day.food.isEmpty || day.waterMl != nil
        }
    }

    /// Bars show how much of a goal was reached. Calories have a range that moves with each day's burn, so with
    /// that goal they are a line inside a band, like the health metrics that have a usual range.
    @ViewBuilder private func chart(_ points: [MetricBarPoint]) -> some View {
        let linePoints = linePoints(points)
        if linePoints.contains(where: { $0.baselineValue != nil }) {
            MetricLineChart(
                points: linePoints,
                selectedPoint: linePoints.first { $0.id == selectedID } ?? linePoints.latest,
                timeframe: .week,
                style: MetricLineStyle(
                    color: metric.color, band: HealthTheme.color(for: .readiness),
                    bounds: { points in
                        let padded = points.paddedBounds(minimumSpan: 400, padding: 0.15)
                        return (max(padded.lowerBound, 0)...padded.upperBound).roundedOutward(to: 100)
                    },
                    text: compactNumberText
                ),
                markColor: { _ in metric.color },
                spokenValue: { text($0) },
                selectedID: $selectedID
            )
        } else {
            MetricBarChart(points: points, timeframe: .week, style: style, selectedID: $selectedID)
        }
    }

    /// Today's goals, so that the whole week is compared with the same ones.
    private var goals: GoalValue { store.goals(on: store.today) }

    private func calorieRange(on date: String) -> CalorieRange? {
        metric == .calories ? CalorieRange(goals.balance, burned: store.burned(on: date)) : nil
    }

    private func linePoints(_ points: [MetricBarPoint]) -> [MetricDisplayPoint] {
        points.map { point in
            let range = calorieRange(on: point.id)
            return MetricDisplayPoint(
                id: point.id, date: ScoreDateFormatters.date(fromDay: point.id) ?? JournalDay.date(point.id),
                value: point.value, baselineValue: range.map { ($0.low + $0.high) / 2 },
                baselineLowerBound: range?.low, baselineUpperBound: range?.high, comparison: nil, sampleCount: 1
            )
        }
    }

    private func goalText(_ point: MetricBarPoint) -> String? {
        if let range = calorieRange(on: point.id) {
            return point.value.map(range.status) ?? "Range \(range.text)"
        }
        if metric == .calories, goals.balance != nil { return "Calories burned not known" }
        return metric.nutrient.flatMap { nutrient in goals[nutrient].flatMap(nutrient.text) }.map { "Goal \($0)" }
    }

    private var points: [MetricBarPoint] {
        JournalDay.week(endingOn: store.today).map { item in
            MetricBarPoint(id: item.id, axisLabel: item.letter,
                           readoutLabel: JournalDay.title(item.id, today: store.today), value: value(on: item.id))
        }
    }

    private func value(on date: String) -> Double? {
        let day = store.day(date)
        guard let nutrient = metric.nutrient else { return day.waterMl.map(units.volume) }
        return day.total(nutrient)
    }

    private func average(_ points: [MetricBarPoint]) -> String {
        let earlier = points.filter { $0.id != store.today }.compactMap(\.value)
        guard !earlier.isEmpty else { return "No earlier days to compare" }
        return "\(text(earlier.reduce(0, +) / Double(earlier.count))) average before today"
    }

    private func text(_ value: Double?) -> String {
        guard let value else { return "No amount" }
        let unit = metric.nutrient?.unit ?? units.volumeSymbol
        return "\(value.formatted(.number.precision(.fractionLength(0)).grouping(.never))) \(unit)"
    }

    private var style: MetricBarStyle {
        let color = metric.color
        let goal = metric.nutrient.flatMap { goals[$0] }
        return MetricBarStyle(
            yAxisWidth: 38, barWidth: 8...24,
            goal: goal.map {
                MetricBarGoal(value: $0, rule: ChartGridRule(color: HealthTheme.ink.opacity(0.4), height: 1.5))
            },
            color: { value, _ in color.opacity(goal.map { value >= $0 } ?? true ? 1 : 0.6) }, defaultReadout: \.latest,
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
                            .foregroundStyle(NutritionPalette.accent)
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
