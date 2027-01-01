import SwiftUI

struct FoodDraft {
    var name = ""
    var meal: Meal?
    var loggedAt: Date
    var amounts: [Nutrient: String] = [:]
    private var exactAmounts: [Nutrient: Double] = [:]

    static let maximum = 100_000.0

    init(name: String = "", meal: Meal?, loggedAt: Date) {
        self.name = name
        self.meal = meal
        self.loggedAt = loggedAt
    }

    init(_ value: FoodValue) {
        loggedAt = JournalCoding.instant(value.loggedAt)
        meal = value.meal
        name = value.name ?? ""
        amounts = Nutrient.allCases.reduce(into: [:]) { result, nutrient in
            result[nutrient] = value[keyPath: nutrient.amount].map(ProfileInput.number)
        }
        exactAmounts = Nutrient.allCases.reduce(into: [:]) { $0[$1] = value[keyPath: $1.amount] }
    }

    private var cleanName: String {
        name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    private func text(_ nutrient: Nutrient) -> String {
        (amounts[nutrient] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func amount(_ nutrient: Nutrient) -> Double? {
        if let exact = exactAmounts[nutrient], ProfileInput.number(exact) == text(nutrient) { return exact }
        return ProfileInput.decimal(text(nutrient))
    }

    func hasSameAmounts(as value: FoodValue) -> Bool {
        Nutrient.allCases.allSatisfy { amount($0) == value[keyPath: $0.amount] }
    }

    mutating func takeAmounts(from value: FoodValue) {
        let other = FoodDraft(value)
        amounts = other.amounts
        exactAmounts = other.exactAmounts
    }

    var problem: String? {
        if let invalid { return invalid }
        if cleanName.isEmpty, Nutrient.allCases.allSatisfy({ text($0).isEmpty }) {
            return "Add a name or an amount."
        }
        return nil
    }

    /// What can't be saved. Unlike `problem`, this allows a draft with nothing in it.
    var invalid: String? {
        if let nutrient = Nutrient.allCases.first(where: { !isValid($0) }) {
            return "\(nutrient.title) needs a number from \(Self.range)."
        }
        if cleanName.count > 200 { return "Use a name of up to 200 characters." }
        return nil
    }

    static let range = "0 to \(Nutrient.calories.number(maximum))"

    func isValid(_ nutrient: Nutrient) -> Bool {
        text(nutrient).isEmpty || ProfileInput.decimal(text(nutrient)).map { (0...Self.maximum).contains($0) } == true
    }

    func value(timezone: String, origin: String = "manual") -> FoodValue {
        var value = FoodValue(
            entryDate: JournalCoding.day(loggedAt, timezone: timezone), loggedAt: JournalCoding.timestamp(loggedAt),
            origin: origin, name: cleanName.isEmpty ? nil : cleanName, meal: meal
        )
        for nutrient in Nutrient.allCases {
            value[keyPath: nutrient.amount] = amount(nutrient)
        }
        return value
    }
}

extension FoodDraft {
    /// Puts what was typed over the imported food into its correction. Fields nobody touched stay as they were,
    /// and one that is emptied or matches the import goes back to following it.
    func correct(_ correction: inout FoodCorrection, of imported: FoodValue, timezone: String) {
        let original = FoodDraft(imported), before = FoodDraft(imported.applying(correction))
        for nutrient in Nutrient.allCases where text(nutrient) != before.text(nutrient) {
            correction[keyPath: nutrient.path()] = text(nutrient) == original.text(nutrient)
                ? nil : ProfileInput.decimal(text(nutrient))
        }
        if cleanName != before.cleanName {
            correction.name = cleanName.isEmpty || cleanName == original.cleanName ? nil : cleanName
        }
        if meal != before.meal { correction.meal = meal == original.meal ? nil : meal }
        if loggedAt != before.loggedAt {
            let isOriginal = loggedAt == original.loggedAt
            correction.loggedAt = isOriginal ? nil : JournalCoding.timestamp(loggedAt)
            correction.entryDate = isOriginal ? nil : JournalCoding.day(loggedAt, timezone: timezone)
        }
    }
}

/// Corrects food from another app, where an empty field goes back to what was imported.
private struct FoodCorrectionEditor: View {
    @ObservedObject var store: NutritionStore
    let log: NutritionLog<FoodValue>
    @State private var draft: FoodDraft
    @State private var saveFailed = false
    @Environment(\.dismiss) private var dismiss

    init(store: NutritionStore, log: NutritionLog<FoodValue>) {
        self.store = store
        self.log = log
        _draft = State(initialValue: log.corrected.value.map(FoodDraft.init) ?? FoodDraft(meal: nil, loggedAt: Date()))
    }

    var body: some View {
        NutritionForm(title: "Correct food") {
            Section {
                TextField(log.value?.name ?? "Name", text: $draft.name, axis: .vertical)
                    .accessibilityIdentifier("nutrition.name")
                Picker("Meal", selection: $draft.meal) {
                    ForEach(Meal.allCases) { Text($0.title).tag(Optional($0)) }
                    // A correction can't remove a meal the other app set.
                    if log.value?.meal == nil { Text("Not set").tag(Meal?.none) }
                }
                DatePicker("Time", selection: $draft.loggedAt, in: ...max(Date(), draft.loggedAt))
                    .environment(\.timeZone, NutritionTime.calendar(store.timezone).timeZone)
            }
            Section {
                ForEach(Nutrient.allCases) { amountField($0) }
            } header: {
                Text("Amounts")
            } footer: {
                Text(draft.invalid ?? "Empty an amount to go back to what was imported.")
            }
            if saveFailed, let message = store.message {
                Section { Text(message) }
            }
        } save: {
            finish(correct())
        }
        .problem(draft.invalid)
    }

    private func correct() -> Bool {
        guard let imported = log.value else { return false }
        return store.correctFood(log.id) { draft.correct(&$0, of: imported, timezone: store.timezone) }
    }

    private func placeholder(_ nutrient: Nutrient) -> String {
        guard let amount = log.value?[keyPath: nutrient.amount] else { return "Unknown" }
        return ProfileInput.number(amount)
    }

    private func finish(_ hasSaved: Bool) {
        saveFailed = !hasSaved
        if hasSaved { dismiss() }
    }

    private func amountField(_ nutrient: Nutrient) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                TextField(placeholder(nutrient), text: Binding(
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
            // The keyboard can cover the footer, so the reason also shows here.
            if !draft.isValid(nutrient) {
                Text("Use \(FoodDraft.range)").fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A food that was logged here, on the same page that foods are added from.
struct LoggedFoodPage<Extra: View>: View {
    let store: NutritionStore
    let count: Int
    /// Takes the food with its meal and time, and returns what went wrong, or nil when it was saved.
    let save: (FoodDraft) -> String?
    let extra: Extra
    private let food: FoundFood
    @State private var moment: LogMoment

    init(store: NutritionStore, value: FoodValue, count: Int = 1, save: @escaping (FoodDraft) -> String?,
         @ViewBuilder extra: () -> Extra = { EmptyView() }) {
        self.store = store
        self.count = count
        self.save = save
        self.extra = extra()
        food = FoundFood(logged: value)
        _moment = State(initialValue: LogMoment(of: value, today: store.today, timezone: store.timezone))
    }

    var body: some View {
        FoundFoodPage(
            food: food, catalogue: store.catalogue, moment: $moment, chooseMeal: { moment.keepTime(for: $0) },
            saveTitle: count > 1 ? "Save all \(count)" : "Save"
        ) { draft, _ in
            var draft = draft
            draft.loggedAt = moment.instant()
            return save(draft)
        } extra: {
            extra
        }
    }
}

struct LoggedFoodSheet: View {
    @ObservedObject var store: NutritionStore
    let log: NutritionLog<FoodValue>
    let value: FoodValue
    @State private var confirmsDelete = false
    @State private var deleteFailed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            LoggedFoodPage(store: store, value: value) { draft in
                guard store.saveFood(draft.value(timezone: store.timezone, origin: value.origin), id: log.id) else { return store.message }
                dismiss()
                return nil
            } extra: {
                FoodDuplicateSection(store: store, log: log)
                Button("Delete food", role: .destructive) { confirmsDelete = true }
                    .font(.body.weight(.semibold))
                    .foregroundStyle(HealthTheme.color(for: .risk))
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .panelSurface(cornerRadius: 16)
                    .accessibilityIdentifier("foundFood.delete")
                    .confirmationDialog("Delete this food?", isPresented: $confirmsDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) {
                            deleteFailed = !store.deleteFood(log.id)
                            if !deleteFailed { dismiss() }
                        }
                        Button("Cancel", role: .cancel) {}
                    }
                if deleteFailed, let message = store.message { Text(message).secondaryInk(.footnote) }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .tint(HealthTheme.ink)
    }
}

/// Points out a food that looks logged in two apps, and lets the person say which one counts.
private struct FoodDuplicateSection: View {
    @ObservedObject var store: NutritionStore
    let log: NutritionLog<FoodValue>
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @State private var changeFailed = false

    var body: some View {
        if let other = store.duplicate(of: log), let value = other.value {
            if log.isImported {
                Section {
                    LabeledContent {
                        if let energy = energy(value) { Text(energy) }
                    } label: {
                        Text(value.displayName)
                        Text(origin(other, value))
                    }
                    .accessibilityElement(children: .combine)
                    if other.isImported { Button(leaveOutTitle(other)) { leaveOut(other) } }
                    Button("Leave out this one") { leaveOut(log) }
                    Button("Keep both") { keepBoth(other) }
                } header: {
                    Text("Possible duplicate")
                } footer: {
                    Text(note)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    NutritionSectionTitle(title: "Possible duplicate")
                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(value.displayName).foregroundStyle(HealthTheme.ink)
                                Text(origin(other, value)).secondaryInk(.subheadline)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if let energy = energy(value) { Text(energy).secondaryInk(.body) }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .accessibilityElement(children: .combine)
                        if other.isImported {
                            FitnessDivider(leading: 16)
                            row(leaveOutTitle(other)) { leaveOut(other) }
                        }
                        FitnessDivider(leading: 16)
                        row("Keep both") { keepBoth(other) }
                    }
                    .panelSurface()
                    Text(note).secondaryInk(.footnote).padding(.horizontal, 4)
                }
            }
        }
    }

    private var note: String { changeFailed ? store.message ?? "" : "Both count until you choose. Nothing is deleted." }

    private func energy(_ value: FoodValue) -> String? {
        hidesNumbers ? nil : Nutrient.calories.text(value.caloriesKcal) ?? "Calories unknown"
    }

    private func origin(_ other: NutritionLog<FoodValue>, _ value: FoodValue) -> String {
        "\(source(other)) · \(NutritionTime.clock(value.loggedAt, timezone: store.timezone))"
    }

    private func row(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func leaveOutTitle(_ other: NutritionLog<FoodValue>) -> String { "Leave out the one from \(source(other))" }

    private func keepBoth(_ other: NutritionLog<FoodValue>) { changeFailed = !store.keepBoth(log, other) }

    private func source(_ log: NutritionLog<FoodValue>) -> String {
        log.isImported ? log.value?.sourceName ?? "another app" : "Logged here"
    }

    private func leaveOut(_ log: NutritionLog<FoodValue>) {
        changeFailed = !store.correctFood(log.id) { $0.counts = false }
    }
}

struct FoodDetails: View {
    @ObservedObject var store: NutritionStore
    let id: String
    let hidesNumbers: Bool
    @State private var isCorrecting = false
    @State private var changeFailed = false

    var body: some View {
        let log = store.snapshot.food[id]
        NutritionForm(title: log?.corrected.value?.displayName ?? "Food") {
            if let log, let imported = log.value, let value = log.corrected.value {
                let source = imported.sourceName ?? "another app"
                FoodDuplicateSection(store: store, log: log)
                Section {
                    if value.name != imported.name { row("Name", value.displayName, was: imported.displayName) }
                    row("Meal", value.meal?.title ?? "Not set", was: imported.meal?.title ?? "Not set")
                    row("Time", time(value), was: time(imported))
                    LabeledContent("From", value: imported.sourceName ?? "Another app")
                }
                if !hidesNumbers {
                    Section("Amounts") {
                        ForEach(Nutrient.allCases) { nutrient in
                            row(nutrient.title, text(nutrient, value), was: text(nutrient, imported))
                        }
                    }
                }
                Section {
                    Button("Correct this food") { isCorrecting = true }
                        .accessibilityIdentifier("nutrition.correct")
                    if log.correction?.value?.changesValues == true {
                        Button("Undo corrections") { change { $0 = FoodCorrection(counts: $0.counts) } }
                    }
                    Button(log.isLeftOut ? "Count in totals" : "Leave out of totals") {
                        change { $0.counts = log.isLeftOut }
                    }
                    .accessibilityIdentifier("nutrition.counts")
                } footer: {
                    Text(changeFailed ? store.message ?? "" : "Changes apply only in this app. The original in \(source) stays the same.")
                }
            } else {
                Section { Text("This food was removed in the app it came from.").foregroundStyle(HealthTheme.secondaryInk) }
            }
        }
        .sheet(isPresented: $isCorrecting) {
            if let log { FoodCorrectionEditor(store: store, log: log) }
        }
    }

    private func change(_ change: (inout FoodCorrection) -> Void) {
        changeFailed = !store.correctFood(id, change)
    }

    private func time(_ value: FoodValue) -> String {
        let clock = NutritionTime.clock(value.loggedAt, timezone: store.timezone)
        guard value.entryDate != store.snapshot.food[id]?.corrected.value?.entryDate else { return clock }
        return "\(JournalDay.title(value.entryDate, today: store.today)), \(clock)"
    }

    private func text(_ nutrient: Nutrient, _ value: FoodValue) -> String {
        nutrient.text(value[keyPath: nutrient.amount]) ?? "Unknown"
    }

    private func row(_ title: String, _ value: String, was original: String) -> some View {
        LabeledContent {
            Text(value)
        } label: {
            Text(title)
            if value != original { Text("Imported as \(original)") }
        }
        .accessibilityElement(children: .combine)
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
            let day = store.day(date)
            let water = (day.water + day.leftOutWater).sorted { ($0.value?.loggedAt ?? "") < ($1.value?.loggedAt ?? "") }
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
                    if let source = value.sourceName { Text(log.isLeftOut ? "\(source) · Not counted" : source) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if log.isImported {
                    Button { changeFailed = !store.countWater(log.id, log.isLeftOut) } label: {
                        Text(log.isLeftOut ? "Count" : "Leave out")
                            .fontWeight(.semibold).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        "\(log.isLeftOut ? "Count" : "Leave out") water at \(NutritionTime.clock(value.loggedAt, timezone: store.timezone))"
                    )
                } else {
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
