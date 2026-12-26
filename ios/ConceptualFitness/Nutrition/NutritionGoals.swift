import SwiftUI

struct GoalValue: Codable, Equatable {
    /// The calorie goal, as a range compared with what is burned that day. A deficit is negative.
    var balanceFromKcal: Int?
    var balanceToKcal: Int?
    var proteinG: Double?
    var carbsG: Double?
    var fatG: Double?

    var isEmpty: Bool { self == GoalValue() }

    var balance: ClosedRange<Int>? {
        get {
            guard let balanceFromKcal, let balanceToKcal, balanceFromKcal <= balanceToKcal else { return nil }
            return balanceFromKcal...balanceToKcal
        }
        set { (balanceFromKcal, balanceToKcal) = (newValue?.lowerBound, newValue?.upperBound) }
    }

    subscript(nutrient: Nutrient) -> Double? {
        get {
            switch nutrient {
            case .protein: proteinG
            case .carbs: carbsG
            case .fat: fatG
            default: nil
            }
        }
        set {
            switch nutrient {
            case .protein: proteinG = newValue
            case .carbs: carbsG = newValue
            case .fat: fatG = newValue
            default: break
            }
        }
    }
}

/// How much to eat on a day to stay in the calorie goal.
struct CalorieRange: Equatable {
    let low: Double
    let high: Double

    init?(_ balance: ClosedRange<Int>?, burned: Double?) {
        guard let balance, let burned else { return nil }
        low = max(Self.rounded(burned + Double(balance.lowerBound)), 0)
        high = max(Self.rounded(burned + Double(balance.upperBound)), 0)
    }

    var text: String { "\(Nutrient.calories.number(low))–\(Nutrient.calories.number(high)) kcal" }
    var spoken: String { "\(Nutrient.calories.number(low)) to \(Nutrient.calories.number(high)) kilocalories" }

    func status(eaten: Double) -> String {
        let eaten = eaten.rounded()
        if eaten < low { return "\(Nutrient.calories.number(low - eaten)) below your range" }
        if eaten > high { return "\(Nutrient.calories.number(eaten - high)) above your range" }
        return "In your range"
    }

    static func rounded(_ calories: Double) -> Double { (calories / 10).rounded() * 10 }
}

struct BurnedDay: Decodable {
    let date: String
    let burnedKcal: Double?
}

struct BurnedDays: Decodable {
    let days: [BurnedDay]
}

/// The goals from a day until the next ones start.
struct NutritionGoal: Codable, JournalEdit {
    let startDate: String
    var editedAt: String
    var mutationId: String
    var value: GoalValue
}

struct GoalDraft {
    static let usualBalance = -200 ... -100
    static let balanceStep = 50
    static let balanceLimit = 1500

    var balance: ClosedRange<Int>?
    var amounts: [Nutrient: String]

    init(_ value: GoalValue) {
        balance = value.balance
        amounts = Nutrient.macros.reduce(into: [:]) { $0[$1] = value[$1].map(ProfileInput.number) }
    }

    /// Every step, and the current ends in case they were set to something between steps.
    var balanceChoices: [Int] {
        let steps = Set(stride(from: -Self.balanceLimit, through: Self.balanceLimit, by: Self.balanceStep))
        return steps.union([balance?.lowerBound, balance?.upperBound].compactMap(\.self)).sorted()
    }

    /// Moving one end past the other moves both, and they stay a step apart.
    var balanceFrom: Int {
        get { (balance ?? Self.usualBalance).lowerBound }
        set {
            let from = min(newValue, Self.balanceLimit - Self.balanceStep)
            balance = from...max(from + Self.balanceStep, balanceTo)
        }
    }

    var balanceTo: Int {
        get { (balance ?? Self.usualBalance).upperBound }
        set {
            let to = max(newValue, Self.balanceStep - Self.balanceLimit)
            balance = min(to - Self.balanceStep, balanceFrom)...to
        }
    }

    static func balanceText(_ balance: Int) -> String {
        balance == 0 ? "Break even" : "\(Nutrient.calories.number(Double(abs(balance)))) \(balance < 0 ? "under" : "over")"
    }

    private func text(_ nutrient: Nutrient) -> String {
        (amounts[nutrient] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var problem: String? {
        for nutrient in Nutrient.macros where !text(nutrient).isEmpty {
            guard let amount = ProfileInput.decimal(text(nutrient)), (1...FoodDraft.maximum).contains(amount) else {
                return "\(nutrient.title) needs a number from 1 to \(Nutrient.calories.number(FoodDraft.maximum))."
            }
        }
        return nil
    }

    var value: GoalValue {
        var value = Nutrient.macros.reduce(into: GoalValue()) { $0[$1] = ProfileInput.decimal(text($1)) }
        value.balance = balance
        return value
    }

    /// The least that Harvard Health advises without a health professional's supervision.
    static func calorieFloor(sex: String?) -> Double { sex == "male" ? 1500 : 1200 }

    func warning(sex: String?, burned: Double?) -> String? {
        let floor = Self.calorieFloor(sex: sex)
        guard let range = CalorieRange(balance, burned: burned), range.low < floor else { return nil }
        return "This can mean eating very little. \(sex == "male" ? "Men" : "Adults") are advised to eat at least \(Nutrient.calories.number(floor)) kcal a day unless a health professional is supervising them."
    }

    /// What the protein, carbs and fat goals add up to in calories, when all three are set.
    var macroCalories: Double? {
        let value = value
        guard problem == nil, let protein = value.proteinG, let carbs = value.carbsG, let fat = value.fatG else { return nil }
        return protein * 4 + carbs * 4 + fat * 9
    }
}

struct GoalsEditor: View {
    @ObservedObject var store: NutritionStore
    let sex: String?
    @State private var draft: GoalDraft
    @State private var saveFailed = false
    @Environment(\.dismiss) private var dismiss

    init(store: NutritionStore, sex: String?) {
        self.store = store
        self.sex = sex
        _draft = State(initialValue: GoalDraft(store.goals(on: store.today)))
    }

    var body: some View {
        NutritionForm(title: "Daily goals") {
            Section {
                Toggle("Calorie goal", isOn: Binding(
                    get: { draft.balance != nil }, set: { draft.balance = $0 ? GoalDraft.usualBalance : nil }
                ))
                .tint(HealthTheme.color(for: .readiness))
                .accessibilityIdentifier("nutrition.goal.calories")
                if draft.balance != nil {
                    HStack(spacing: 0) {
                        balancePicker("From", $draft.balanceFrom)
                        balancePicker("To", $draft.balanceTo)
                    }
                }
            } header: {
                Text("Calories")
            } footer: {
                calorieFooter
            }
            Section {
                ForEach(Nutrient.macros) { amountField($0) }
            } header: {
                Text("Protein, carbs and fat")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if let calories = draft.macroCalories {
                        Text("Together these are about \(Nutrient.calories.number(calories)) kcal.")
                    }
                    Text(draft.problem ?? "Leave a goal empty if you don’t want one. Changes start today, and past days keep the goals they had.")
                }
            }
            if saveFailed, let message = store.message {
                Section { Text(message) }
            }
            if !store.goals(on: store.today).isEmpty {
                Section {
                    Button("Remove all goals", role: .destructive) { finish(store.saveGoals(GoalValue())) }
                        .foregroundStyle(HealthTheme.color(for: .risk))
                }
            }
        } save: {
            finish(store.saveGoals(draft.value))
        }
        .problem(draft.problem)
    }

    private var calorieFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            let burned = store.burned(on: store.today)
            if let range = CalorieRange(draft.balance, burned: burned), let burned {
                Text("You’re likely to burn about \(Nutrient.calories.number(CalorieRange.rounded(burned))) kcal today, so your range is \(range.text). It moves with how active you are.")
            } else {
                Text("Eat under or over what you burn each day.")
            }
            if let warning = draft.warning(sex: sex, burned: burned) {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(HealthTheme.ink)
                    .accessibilityIdentifier("nutrition.goalWarning")
            }
        }
    }

    private func balancePicker(_ title: String, _ selection: Binding<Int>) -> some View {
        VStack(spacing: 0) {
            Text(title).secondaryInk(.subheadline).accessibilityHidden(true)
            Picker(title, selection: selection) {
                ForEach(draft.balanceChoices, id: \.self) { Text(GoalDraft.balanceText($0)).tag($0) }
            }
            .pickerStyle(.wheel)
            .frame(height: 130)
            .clipped()
            .accessibilityElement()
            .accessibilityLabel("\(title), compared with calories burned")
            .accessibilityValue(GoalDraft.balanceText(selection.wrappedValue))
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? GoalDraft.balanceStep : -GoalDraft.balanceStep
                selection.wrappedValue = min(max(selection.wrappedValue + step, -GoalDraft.balanceLimit), GoalDraft.balanceLimit)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func finish(_ hasSaved: Bool) {
        saveFailed = !hasSaved
        if hasSaved { dismiss() }
    }

    private func amountField(_ nutrient: Nutrient) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                TextField("No goal", text: Binding(
                    get: { draft.amounts[nutrient] ?? "" }, set: { draft.amounts[nutrient] = $0 }
                ))
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(HealthTheme.ink)
                .accessibilityLabel("\(nutrient.title) goal in \(nutrient.spokenUnit)")
                .accessibilityIdentifier("nutrition.goal.\(nutrient)")
                Text(nutrient.unit).foregroundStyle(HealthTheme.secondaryInk).accessibilityHidden(true)
            }
        } label: {
            Text(nutrient.title).accessibilityHidden(true)
        }
    }
}
