import SwiftUI

private enum LogFoodStep: Hashable {
    case search
    case newFood(name: String)
    case edit(FoodValue)
    case found(FoundFood)
    case describe
    case scan
    case label(NutritionLabel, name: String)
}

struct LogFoodPage: View {
    @ObservedObject var store: NutritionStore
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    private static let fade: CGFloat = 28
    @State private var moment: LogMoment
    @State private var path: [LogFoodStep] = []
    @State private var history = FoodHistory()
    /// The version of each food last added here to each meal of each day.
    @State private var extras: [(key: String, food: FoodValue)] = []
    @State private var added: [String: [String]] = [:]
    @State private var showsDayBefore = false
    @State private var picksTime = false
    @State private var saveFailed = false
    @State private var canDescribe = MealReader.isAvailable
    @Environment(\.scenePhase) private var scenePhase

    init(store: NutritionStore, date: String) {
        self.store = store
        _moment = State(initialValue: LogMoment(date: date, today: store.today, timezone: store.timezone))
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if typeSize.isAccessibilitySize { header }
                VStack(alignment: .leading, spacing: 20) {
                    if saveFailed, let message = store.message { Text(message).secondaryInk(.footnote) }
                    dayBefore
                    foods
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .keepsDragsFromTapping()
            .safeAreaInset(edge: .top, spacing: 0) { if !typeSize.isAccessibilitySize { header } }
            .safeAreaInset(edge: .bottom) { shortcuts }
            .ignoresSafeArea(.container, edges: .top)
            .background { AppBackground() }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: LogFoodStep.self) { step in
                switch step {
                case .search:
                    FoodSearchPage(catalogue: store.catalogue, history: history, row: row, close: {
                        if path.last == .search { path.removeLast() }
                    }, create: { path.append(.newFood(name: $0)) }, open: { path.append(.found($0)) })
                case .newFood(let name):
                    FoodForm(name: name, meal: moment.meal) { saveNew($0) }
                case .edit(let food):
                    if let log = addedLogs(food).last, let value = log.value {
                        LoggedFoodPage(store: store, value: value, count: count(food)) { save($0, for: food) }
                    } else {
                        FoundFoodPage(
                            food: FoundFood(logged: food), catalogue: store.catalogue, moment: $moment, chooseMeal: choose
                        ) { draft, _ in saveNew(draft) }
                    }
                case .found(let food):
                    FoundFoodPage(food: food, catalogue: store.catalogue, moment: $moment, chooseMeal: choose) { saveNew($0, origin: $1) }
                case .describe:
                    DescribeFoodPage(catalogue: store.catalogue, history: history, moment: moment, chooseMeal: choose, save: saveOne, finish: finish) {
                        path = [.search]
                    }
                case .scan:
                    FoodScanPage(catalogue: store.catalogue, open: { path.append(.found($0)) }, check: {
                        path.append(.label($0, name: $1))
                    }, search: { path.append(.search) }, create: { path.append(.newFood(name: $0)) })
                case .label(let label, let name):
                    LabelForm(label: label, name: name) { path.append(.found($0)) }
                }
            }
        }
        .tint(HealthTheme.ink)
        .onAppear { history = FoodHistory(store.days) }
        // Apple Intelligence can be turned on or finish downloading while the app is open.
        .onChange(of: scenePhase) { if scenePhase == .active { canDescribe = MealReader.isAvailable } }
    }

    // MARK: Header

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 12) {
            layout {
                total.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    timeButton
                    Button { dismiss() } label: {
                        Text("Done")
                            .font(.system(.body, design: .rounded, weight: .bold))
                            .foregroundStyle(Color(hex: 0x15171C))
                            .padding(.horizontal, 18)
                            .frame(minHeight: 44)
                            .background(.white, in: Capsule())
                    }
                    .buttonStyle(.pressScale)
                    .accessibilityIdentifier("logFood.done")
                }
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                .layoutPriority(1)
            }
            MealPicker(selection: moment.meal, choose: choose)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .padding(.bottom, Self.fade + 6)
        .background {
            // Foods disappear softly under the end of the purple.
            VStack(spacing: 0) {
                LinearGradient(colors: Array(NutritionPalette.sky.prefix(2)), startPoint: .top, endPoint: .bottom)
                LinearGradient(colors: [NutritionPalette.sky[1], NutritionPalette.sky[1].opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: Self.fade)
            }
            .background(alignment: .top) {
                if typeSize.isAccessibilitySize { NutritionPalette.sky[0].frame(height: 800).offset(y: -800) }
            }
            .ignoresSafeArea(edges: .top)
        }
    }

    private func choose(_ meal: Meal) {
        moment.choose(meal, usualMinute: history.usualMinute(for: meal, before: moment.date, timezone: moment.timezone))
    }

    private var total: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !moment.isToday {
                Text(JournalDay.title(moment.date, today: store.today)).font(.footnote.weight(.semibold)).opacity(0.86)
            }
            if hidesNumbers {
                Text("Log food").font(.system(.title2, design: .rounded, weight: .bold))
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(store.day(moment.date).total(.calories).map(Nutrient.calories.number) ?? "--")
                        .font(.system(.title, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    Text(Nutrient.calories.unit).font(.subheadline.weight(.semibold))
                }
                .accessibilityElement(children: .combine)
                if let range = store.calorieRange(on: moment.date), let eaten = store.day(moment.date).total(.calories) {
                    Text(range.status(eaten: eaten))
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .opacity(0.86)
                        .lineLimit(2)
                }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    private var timeButton: some View {
        let clock = NutritionTime.clock(JournalCoding.timestamp(moment.instant()), timezone: moment.timezone)
        return Button { picksTime = true } label: {
            Label(clock, systemImage: "clock")
                .font(.system(.body, design: .rounded, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(.white.opacity(0.18), in: Capsule())
        }
        .buttonStyle(.pressScale)
        .accessibilityLabel("Time, \(clock)")
        .accessibilityIdentifier("logFood.time")
        .popover(isPresented: $picksTime) {
            LogTimePicker(moment: $moment).presentationCompactAdaptation(.popover)
        }
    }

    // MARK: Foods

    @ViewBuilder private var dayBefore: some View {
        let meal = moment.meal
        let foods = history.dayBefore(moment.date, meal: meal)
        let missing = foods.filter { count($0) == 0 }
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        if !foods.isEmpty {
            VStack(spacing: 0) {
                layout {
                    ScrollSafeButton { withAnimation(.smooth(duration: 0.3)) { showsDayBefore.toggle() } } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(moment.isToday ? "Same as yesterday’s \(meal.phrase)" : "Same as the day before")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(HealthTheme.ink)
                                Image(systemName: "chevron.down")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(HealthTheme.secondaryInk)
                                    .rotationEffect(.degrees(showsDayBefore ? 180 : 0))
                                    .accessibilityHidden(true)
                            }
                            if !showsDayBefore {
                                Text(names(of: foods)).secondaryInk(.subheadline)
                                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(showsDayBefore ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("logFood.dayBefore")
                    if missing.isEmpty {
                        Label("Added", systemImage: "checkmark")
                            .font(.system(.subheadline, design: .rounded, weight: .bold))
                            .foregroundStyle(NutritionPalette.accent)
                            .frame(minHeight: 44)
                    } else {
                        ScrollSafeButton { missing.forEach { add($0) } } label: {
                            Text(missing.count < foods.count ? "Add rest" : foods.count == 1 ? "Add" : "Add all")
                                .font(.system(.subheadline, design: .rounded, weight: .bold))
                                .foregroundStyle(HealthTheme.inverseInk)
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(HealthTheme.ink, in: Capsule())
                        }
                        .buttonStyle(.pressScale)
                        .accessibilityLabel("Add the same \(meal.phrase) as the day before")
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 10)
                .padding(.vertical, 12)
                if showsDayBefore {
                    ForEach(Array(foods.enumerated()), id: \.offset) { _, food in
                        FitnessDivider(leading: 56)
                        row(food)
                    }
                }
            }
            .panelSurface()
        }
    }

    private func names(of foods: [FoodValue]) -> String {
        let named = foods.compactMap(\.name)
        let unnamed = foods.count - named.count
        return (named + (unnamed > 0 ? [FitnessNumber.counted(unnamed, "unnamed food")] : [])).formatted(.list(type: .and))
    }

    private var foods: some View {
        let usual = history.usual(for: moment.meal, before: moment.date)
        let shown = usual + extras.filter { extra in
            extra.key == key(extra.food) && count(extra.food) > 0 && !usual.contains { key($0) == extra.key }
        }.map { $0.food }
        return VStack(alignment: .leading, spacing: 10) {
            if shown.isEmpty {
                Text("Foods you log appear here.")
                    .secondaryInk(.subheadline)
                    .paddedPanel(16, cornerRadius: 22)
            } else {
                NutritionSectionTitle(title: moment.meal == .snack ? "Usual snacks" : "Usual at \(moment.meal.phrase)")
                FoodPanel(foods: shown, row: row)
            }
        }
    }

    private func row(_ listed: FoodValue) -> LogFoodRow {
        let count = self.count(listed)
        let food = count > 0 ? extras.first { $0.key == key(listed) }?.food ?? listed : listed
        return LogFoodRow(
            food: food, count: count, hidesNumbers: hidesNumbers,
            edit: { path.append(.edit(food)) }, add: { add(food) }, remove: { remove(food) }
        )
    }

    private var shortcuts: some View {
        HStack(spacing: 8) {
            Button { path.append(.search) } label: {
                Label(typeSize.isAccessibilitySize ? "Search" : "Search foods", systemImage: "magnifyingglass")
                    .foregroundStyle(HealthTheme.secondaryInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                    .panelSurface(cornerRadius: 25)
            }
            .accessibilityLabel("Search foods")
            .accessibilityIdentifier("logFood.search")
            if canDescribe {
                Button { path.append(.describe) } label: { shortcutIcon("text.bubble") }
                    .accessibilityLabel(MealReader.canReadPhotos ? "Describe food or use a photo" : "Describe food")
                    .accessibilityIdentifier("logFood.describe")
            }
            Button { path.append(.scan) } label: { shortcutIcon("barcode.viewfinder") }
                .accessibilityLabel("Scan a barcode or label")
                .accessibilityIdentifier("logFood.scan")
            Button { path.append(.newFood(name: "")) } label: {
                // Four buttons leave no room for the word.
                if canDescribe {
                    shortcutIcon("square.and.pencil")
                } else {
                    Label("New", systemImage: "square.and.pencil")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(HealthTheme.ink)
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 50)
                        .panelSurface(cornerRadius: 25)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("New food")
            .accessibilityIdentifier("logFood.newFood")
        }
        .buttonStyle(.pressScale)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(HealthTheme.page)
    }

    private func shortcutIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.title3.weight(.semibold))
            .foregroundStyle(HealthTheme.ink)
            .frame(minWidth: 54, minHeight: 50)
            .panelSurface(cornerRadius: 25)
    }

    // MARK: Saving

    private func key(_ food: FoodValue) -> String { key(food, on: moment.date, meal: moment.meal) }

    private func key(_ food: FoodValue, on date: String, meal: Meal) -> String {
        let amounts = Nutrient.allCases.map { food[keyPath: $0.amount].map { "\($0)" } ?? "" }
        return ([date, meal.rawValue] + (food.name.map { [$0.lowercased()] } ?? amounts)).joined(separator: "|")
    }

    private func count(_ food: FoodValue) -> Int { added[key(food)]?.count ?? 0 }

    @discardableResult
    private func add(_ food: FoodValue, origin: String = "manual") -> Bool {
        let time = moment.instant()
        var value = food
        value.entryDate = JournalCoding.day(time, timezone: moment.timezone)
        value.loggedAt = JournalCoding.timestamp(time)
        value.origin = origin
        value.sourceName = nil
        value.meal = moment.meal
        let id = NutritionStore.newID()
        saveFailed = !store.saveFood(value, id: id)
        guard !saveFailed else { return false }
        added[key(food), default: []].append(id)
        remember(food, as: key(food))
        return true
    }

    private func remember(_ food: FoodValue, as key: String) {
        if let index = extras.firstIndex(where: { $0.key == key }) {
            extras[index].food = food
        } else {
            extras.append((key, food))
        }
    }

    private func remove(_ food: FoodValue) {
        guard let id = added[key(food)]?.last else { return }
        saveFailed = !store.deleteFood(id)
        guard !saveFailed else { return }
        added[key(food)]?.removeLast()
    }

    private func saveNew(_ draft: FoodDraft, origin: String = "manual") -> String? {
        if let failure = saveOne(draft, origin: origin) { return failure }
        finish()
        return nil
    }

    private func saveOne(_ draft: FoodDraft, origin: String) -> String? {
        add(draft.value(timezone: moment.timezone), origin: origin) ? nil : store.message
    }

    private func finish() {
        history = FoodHistory(store.days)
        path = []
    }

    private func addedLogs(_ food: FoodValue) -> [NutritionLog<FoodValue>] {
        let logs = store.day(moment.date).food
        return (added[key(food)] ?? []).compactMap { id in logs.first { $0.id == id } }
    }

    /// Changes a food everywhere it was added here. Each one keeps its own time and amounts unless they were changed.
    private func save(_ draft: FoodDraft, for food: FoodValue) -> String? {
        let logs = addedLogs(food)
        let opened = logs.last?.value
        let hasNewTime = opened.map { JournalCoding.instant($0.loggedAt) != draft.loggedAt } ?? false
        let hasNewAmounts = opened.map { !draft.hasSameAmounts(as: $0) } ?? false
        for log in logs {
            guard let old = log.value else { continue }
            var changed = draft
            if !hasNewTime { changed.loggedAt = JournalCoding.instant(old.loggedAt) }
            if !hasNewAmounts { changed.takeAmounts(from: old) }
            guard store.saveFood(changed.value(timezone: moment.timezone, origin: old.origin), id: log.id) else {
                return store.message
            }
        }
        let value = draft.value(timezone: moment.timezone)
        let old = key(food), new = key(value, on: value.entryDate, meal: value.meal ?? moment.meal)
        if new != old {
            added[new, default: []] += added.removeValue(forKey: old) ?? []
            extras.removeAll { $0.key == old }
        }
        remember(value, as: new)
        history = FoodHistory(store.days)
        path = []
        return nil
    }
}

private struct MealPicker: View {
    let selection: Meal
    let choose: (Meal) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = typeSize.isAccessibilitySize ? 2 : 4
        let meals = Meal.allCases
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            ForEach(Array(stride(from: 0, to: meals.count, by: columns)), id: \.self) { start in
                GridRow {
                    ForEach(meals[start..<min(start + columns, meals.count)]) { button($0) }
                }
            }
        }
        .padding(3)
        .background(Color(hex: 0x1C0824).opacity(0.5), in: RoundedRectangle(cornerRadius: 23, style: .continuous))
    }

    private func button(_ meal: Meal) -> some View {
        let isSelected = meal == selection
        return Button { choose(meal) } label: {
            Text(meal.title)
                .font(.system(.callout, design: .rounded, weight: .bold))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(isSelected ? NutritionPalette.selectedDay : .white)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.white.opacity(isSelected ? 1 : 0), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("logFood.\(meal.rawValue)")
    }
}

private struct LogTimePicker: View {
    @Binding var moment: LogMoment
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 12) {
            DatePicker(
                "Time", selection: Binding(get: { moment.instant() }, set: { moment.choose($0) }),
                in: moment.range(), displayedComponents: .hourAndMinute
            )
            .datePickerStyle(.wheel)
            .labelsHidden()
            .environment(\.timeZone, NutritionTime.calendar(moment.timezone).timeZone)
            .frame(height: 150)
            .clipped()
            if moment.isToday {
                HStack(spacing: 8) {
                    shortcut("Now") { moment.chooseNow() }
                    shortcut("30 min ago") { moment.choose(Date().addingTimeInterval(-1800)) }
                    shortcut("1 hour ago") { moment.choose(Date().addingTimeInterval(-3600)) }
                }
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
        }
        .padding(16)
        .frame(minWidth: 320)
        .background(HealthTheme.card)
        .tint(HealthTheme.ink)
    }

    private func shortcut(_ title: String, choose: @escaping () -> Void) -> some View {
        Button {
            choose()
            dismiss()
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(HealthTheme.track, in: Capsule())
        }
        .buttonStyle(.pressScale)
    }
}

struct FoodPanel: View {
    let foods: [FoodValue]
    let row: (FoodValue) -> LogFoodRow

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(foods.enumerated()), id: \.offset) { index, food in
                if index > 0 { FitnessDivider(leading: 56) }
                row(food)
            }
        }
        .panelSurface()
    }
}

struct LogFoodRow: View {
    let food: FoodValue
    let count: Int
    let hidesNumbers: Bool
    let edit: () -> Void
    let add: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            ScrollSafeButton(action: edit) {
                HStack(spacing: 14) {
                    FoodGlass(food: food, hidesNumbers: hidesNumbers)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(food.displayName).font(.body.weight(.semibold)).foregroundStyle(HealthTheme.ink)
                        if !hidesNumbers {
                            Text(Nutrient.calories.text(food.caloriesKcal) ?? "Calories unknown").secondaryInk(.subheadline)
                        }
                    }
                    .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressScale)
            .accessibilityHint("Opens it to edit")
            HStack(spacing: 0) {
                if count > 0 {
                    button("minus", label: "Remove one \(food.displayName)", action: remove)
                    Text("\(count)")
                        .font(.system(.body, design: .rounded, weight: .bold))
                        .monospacedDigit()
                        .frame(minWidth: 14)
                        .accessibilityLabel("\(count) added")
                }
                button("plus", label: count > 0 ? "Add another \(food.displayName)" : "Add \(food.displayName)", action: add)
            }
            .foregroundStyle(NutritionPalette.accent)
            .background(NutritionPalette.accent.opacity(0.14), in: Capsule())
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .sensoryFeedback(trigger: count) { old, new in new > old ? .success : .selection }
    }

    private func button(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        ScrollSafeButton(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.bold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// A small glass layered with the food's protein, carbs and fat, and empty when none are known.
struct FoodGlass: View {
    let food: FoodValue
    let hidesNumbers: Bool
    private static let colors = [NutritionPalette.berry, NutritionPalette.coral, NutritionPalette.honey]

    var body: some View {
        let log = NutritionLog(id: "", editedAt: "", mutationId: "", value: food)
        let pour = NutritionPour(day: NutritionDay(food: [log]), fullCalories: nil, hidesNumbers: hidesNumbers)
        let heights = pour.isUnlisted ? [0, 0, 0] : pour.heights(label: 0, spare: 28)
        VStack(spacing: 0) {
            ForEach(Self.colors.indices, id: \.self) { index in
                Self.colors[index].frame(height: heights[index])
            }
        }
        .frame(width: 26, height: 34, alignment: .bottom)
        .background(HealthTheme.track)
        .clipShape(UnevenRoundedRectangle(
            topLeadingRadius: 5, bottomLeadingRadius: 9, bottomTrailingRadius: 9, topTrailingRadius: 5, style: .continuous
        ))
        .accessibilityHidden(true)
    }
}

private struct FoodForm: View {
    private enum Field: Hashable {
        case name
        case amount(Nutrient)
    }

    let meal: Meal
    /// Returns what went wrong, or nil when the food was saved.
    let save: (FoodDraft) -> String?
    @State private var draft: FoodDraft
    @State private var failure: String?
    @State private var showsOthers = false
    @FocusState private var focus: Field?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(name: String, meal: Meal, save: @escaping (FoodDraft) -> String?) {
        self.meal = meal
        self.save = save
        _draft = State(initialValue: FoodDraft(name: name.prefix(1).uppercased() + name.dropFirst(), meal: meal, loggedAt: Date()))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                field("Name") {
                    TextField("Optional", text: $draft.name)
                        .focused($focus, equals: .name)
                        .accessibilityLabel("Name")
                        .accessibilityIdentifier("newFood.name")
                }
                calories
                amounts(Nutrient.macros)
                DisclosureGroup("Fibre, sugar and sodium", isExpanded: $showsOthers) {
                    amounts(Nutrient.others).padding(.top, 10)
                }
                .font(.subheadline.weight(.semibold))
                if let notice { Text(notice).secondaryInk(.footnote) }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .background { AppBackground() }
        .safeAreaInset(edge: .bottom) {
            Button { failure = save(draft) } label: { PrimaryActionLabel(title: "Add to \(meal.phrase)") }
                .buttonStyle(.pressScale)
                .disabled(draft.problem != nil)
                .opacity(draft.problem == nil ? 1 : 0.4)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(HealthTheme.page)
                .accessibilityIdentifier("newFood.save")
        }
        .navigationTitle("New food")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { focus = .amount(.calories) }
    }

    private var isEmpty: Bool {
        draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.amounts.values.allSatisfy(\.isEmpty)
    }

    private var notice: String? {
        failure ?? (isEmpty ? nil : draft.problem)
    }

    private func amount(_ nutrient: Nutrient) -> Binding<String> {
        Binding(get: { draft.amounts[nutrient] ?? "" }, set: { draft.amounts[nutrient] = $0 })
    }

    private var calories: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            TextField("0", text: amount(.calories))
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .focused($focus, equals: .amount(.calories))
                .accessibilityLabel("Calories")
                .accessibilityIdentifier("newFood.calories")
            Text(Nutrient.calories.unit)
                .secondaryInk(.title3.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(focus == .amount(.calories) ? NutritionPalette.accent : HealthTheme.hairline)
                .frame(height: 2)
                .padding(.horizontal, 60)
        }
        .contentShape(Rectangle())
        .onTapGesture { focus = .amount(.calories) }
    }

    private func amounts(_ nutrients: [Nutrient]) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            ForEach(nutrients) { nutrient in
                field("\(nutrient.title), \(nutrient.unit)") {
                    TextField("–", text: amount(nutrient))
                        .keyboardType(.decimalPad)
                        .focused($focus, equals: .amount(nutrient))
                        .accessibilityLabel("\(nutrient.title) in \(nutrient.spokenUnit)")
                        .accessibilityIdentifier("newFood.\(nutrient)")
                }
            }
        }
    }

    private func field(_ title: String, @ViewBuilder input: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).secondaryInk(.footnote.weight(.semibold)).accessibilityHidden(true)
            input().font(.body).foregroundStyle(HealthTheme.ink)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panelSurface(cornerRadius: 16)
    }
}
