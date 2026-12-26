import SwiftUI

struct FoodDraft {
    var name = ""
    var meal: Meal?
    var loggedAt: Date
    var amounts: [Nutrient: String] = [:]

    static let maximum = 100_000.0

    init(new loggedAt: Date, timezone: String) {
        self.loggedAt = loggedAt
        meal = .usual(atHour: NutritionTime.calendar(timezone).component(.hour, from: loggedAt))
    }

    init(_ value: FoodValue) {
        loggedAt = JournalCoding.instant(value.loggedAt)
        meal = value.meal
        copyFood(from: value)
    }

    mutating func copyFood(from value: FoodValue) {
        name = value.name ?? ""
        amounts = Nutrient.allCases.reduce(into: [:]) { result, nutrient in
            result[nutrient] = value[keyPath: nutrient.amount].map(ProfileInput.number)
        }
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func text(_ nutrient: Nutrient) -> String {
        (amounts[nutrient] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var problem: String? {
        for nutrient in Nutrient.allCases where !text(nutrient).isEmpty {
            guard let amount = ProfileInput.decimal(text(nutrient)), (0...Self.maximum).contains(amount) else {
                return "\(nutrient.title) needs a number from 0 to \(Nutrient.calories.number(Self.maximum))."
            }
        }
        if cleanName.count > 200 { return "Use a name of up to 200 characters." }
        if cleanName.isEmpty, Nutrient.allCases.allSatisfy({ text($0).isEmpty }) {
            return "Add a name or an amount."
        }
        return nil
    }

    func value(timezone: String, origin: String = "manual") -> FoodValue {
        var value = FoodValue(
            entryDate: JournalCoding.day(loggedAt, timezone: timezone), loggedAt: JournalCoding.timestamp(loggedAt),
            origin: origin, name: cleanName.isEmpty ? nil : cleanName, meal: meal
        )
        for nutrient in Nutrient.allCases {
            value[keyPath: nutrient.amount] = ProfileInput.decimal(text(nutrient))
        }
        return value
    }
}

struct FoodEditor: View {
    @ObservedObject var store: NutritionStore
    let log: NutritionLog<FoodValue>?
    @State private var draft: FoodDraft
    @State private var confirmsDelete = false
    @State private var saveFailed = false
    @State private var hasCopiedFood = false
    @AccessibilityFocusState private var focusesName: Bool
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @Environment(\.dismiss) private var dismiss

    init(store: NutritionStore, log: NutritionLog<FoodValue>?, date: String) {
        self.store = store
        self.log = log
        let now = Date()
        let time = date == store.today ? now : NutritionTime.sameTime(as: now, on: date, timezone: store.timezone)
        _draft = State(initialValue: log?.value.map(FoodDraft.init) ?? FoodDraft(new: time, timezone: store.timezone))
    }

    var body: some View {
        NutritionForm(title: log == nil ? "Log food" : "Edit food") {
            if log == nil, !hasCopiedFood { recentFoods }
            Section {
                TextField("Name", text: $draft.name)
                    .accessibilityIdentifier("nutrition.name")
                    .accessibilityFocused($focusesName)
                Picker("Meal", selection: $draft.meal) {
                    ForEach(Meal.allCases) { Text($0.title).tag(Optional($0)) }
                    if log != nil { Text("Not set").tag(Meal?.none) }
                }
                DatePicker("Time", selection: $draft.loggedAt, in: ...max(Date(), draft.loggedAt))
                    .environment(\.timeZone, NutritionTime.calendar(store.timezone).timeZone)
            }
            Section {
                ForEach(Nutrient.allCases) { amountField($0) }
            } header: {
                Text("Amounts")
            } footer: {
                Text(draft.problem ?? "Leave anything you don’t know empty.")
            }
            if saveFailed, let message = store.message {
                Section { Text(message) }
            }
            if log != nil {
                Section {
                    Button("Delete food", role: .destructive) { confirmsDelete = true }
                        .foregroundStyle(HealthTheme.color(for: .risk))
                        .confirmationDialog("Delete this food?", isPresented: $confirmsDelete, titleVisibility: .visible) {
                            Button("Delete", role: .destructive) { if let log { finish(store.deleteFood(log.id)) } }
                            Button("Cancel", role: .cancel) {}
                        }
                }
            }
        } save: {
            finish(store.saveFood(draft.value(timezone: store.timezone, origin: log?.value?.origin ?? "manual"), id: log?.id))
        }
        .problem(draft.problem)
    }

    private func finish(_ hasSaved: Bool) {
        saveFailed = !hasSaved
        if hasSaved { dismiss() }
    }

    private func amountField(_ nutrient: Nutrient) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                TextField("Unknown", text: Binding(
                    get: { draft.amounts[nutrient] ?? "" }, set: { draft.amounts[nutrient] = $0 }
                ))
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(HealthTheme.ink)
                .accessibilityLabel("\(nutrient.title) in \(nutrient.spokenUnit)")
                .accessibilityIdentifier("nutrition.\(nutrient)")
                Text(nutrient.unit).foregroundStyle(HealthTheme.secondaryInk).accessibilityHidden(true)
            }
        } label: {
            Text(nutrient.title).accessibilityHidden(true)
        }
    }

    @ViewBuilder private var recentFoods: some View {
        let recent = store.recentFoods()
        if !recent.isEmpty {
            Section {
                ForEach(recent, id: \.name) { food in
                    let calories = hidesNumbers ? nil : Nutrient.calories.text(food.caloriesKcal)
                    Button {
                        draft.copyFood(from: food)
                        hasCopiedFood = true
                        focusesName = true
                    } label: {
                        LabeledContent(food.displayName, value: calories ?? "")
                            .contentShape(Rectangle())
                    }
                    .foregroundStyle(HealthTheme.ink)
                    .accessibilityLabel([food.displayName, calories].compactMap { $0 }.joined(separator: ", "))
                    .accessibilityHint("Fills in this food’s name and amounts")
                }
            } header: {
                Text("Recent foods")
            }
        }
    }
}

struct FoodDetails: View {
    let log: NutritionLog<FoodValue>
    let timezone: String
    let hidesNumbers: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let value = log.value {
                    Section {
                        LabeledContent("Meal", value: value.meal?.title ?? "Not set")
                        LabeledContent("Time", value: NutritionTime.clock(value.loggedAt, timezone: timezone))
                        LabeledContent("From", value: value.sourceName ?? "Another app")
                    } footer: {
                        Text("Change or delete this in the app you logged it in.")
                    }
                    .listRowBackground(HealthTheme.card)
                    if !hidesNumbers {
                        Section("Amounts") {
                            ForEach(Nutrient.allCases) { nutrient in
                                LabeledContent(nutrient.title, value: nutrient.text(value[keyPath: nutrient.amount]) ?? "Unknown")
                            }
                        }
                        .listRowBackground(HealthTheme.card)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(HealthTheme.page)
            .navigationTitle(log.value?.displayName ?? "Food")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(HealthTheme.ink)
    }
}

struct WaterEditor: View {
    @ObservedObject var store: NutritionStore
    let date: String
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @Environment(\.profileUnits) private var units
    @State private var amount = ""
    @State private var changeFailed = false

    private var milliliters: Double? {
        ProfileInput.decimal(amount).map(units.milliliters).flatMap { $0 > 0 && $0 <= FoodDraft.maximum ? $0 : nil }
    }

    var body: some View {
        NutritionForm(title: "Water") {
            Section {
                HStack {
                    TextField("Amount", text: $amount)
                        .keyboardType(.decimalPad)
                        .accessibilityLabel("Amount in \(units.volumeName)")
                    Text(units.volumeSymbol).foregroundStyle(HealthTheme.secondaryInk).accessibilityHidden(true)
                    Button {
                        guard let milliliters else { return }
                        changeFailed = !store.addWater(milliliters, on: date)
                        if !changeFailed { amount = "" }
                    } label: {
                        Text("Add").fontWeight(.semibold).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(milliliters == nil)
                }
            } footer: {
                if !amount.isEmpty, milliliters == nil { Text("Enter a number above 0.") }
            }
            if changeFailed, let message = store.message {
                Section { Text(message) }
            }
            let water = store.day(date).water
            if water.isEmpty {
                Section { Text("No water logged for this day.").foregroundStyle(HealthTheme.secondaryInk) }
            } else {
                Section(JournalDay.title(date, today: store.today)) {
                    ForEach(water.reversed()) { row($0) }
                }
            }
        }
    }

    @ViewBuilder private func row(_ log: NutritionLog<WaterValue>) -> some View {
        if let value = log.value {
            HStack {
                LabeledContent {
                    Text(hidesNumbers ? "Logged" : units.volumeText(value.amountMl))
                } label: {
                    Text(NutritionTime.clock(value.loggedAt, timezone: store.timezone))
                    if let source = value.sourceName { Text(source) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if !log.isImported {
                    Button { changeFailed = !store.deleteWater(log.id) } label: {
                        Image(systemName: "trash").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(HealthTheme.color(for: .risk))
                    .accessibilityLabel("Delete water at \(NutritionTime.clock(value.loggedAt, timezone: store.timezone))")
                }
            }
        }
    }
}

struct NutritionForm<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var save: (() -> Void)?
    private var problem: String?
    @Environment(\.dismiss) private var dismiss

    init(title: String, @ViewBuilder content: () -> Content, save: (() -> Void)? = nil) {
        self.title = title
        self.content = content()
        self.save = save
    }

    func problem(_ problem: String?) -> Self {
        var form = self
        form.problem = problem
        return form
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    content
                }
                .listRowBackground(HealthTheme.card)
            }
            .scrollContentBackground(.hidden)
            .background(HealthTheme.page)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let save {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save", action: save).fontWeight(.semibold).disabled(problem != nil)
                    }
                } else {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        }
        .tint(HealthTheme.ink)
    }
}
