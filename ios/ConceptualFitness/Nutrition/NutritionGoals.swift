import SwiftUI

struct GoalValue: Codable, Equatable {
    var caloriesKcal: Double?
    var proteinG: Double?
    var carbsG: Double?
    var fatG: Double?

    static let nutrients = [Nutrient.calories] + Nutrient.macros

    var isEmpty: Bool { self == GoalValue() }

    subscript(nutrient: Nutrient) -> Double? {
        get {
            switch nutrient {
            case .calories: caloriesKcal
            case .protein: proteinG
            case .carbs: carbsG
            case .fat: fatG
            default: nil
            }
        }
        set {
            switch nutrient {
            case .calories: caloriesKcal = newValue
            case .protein: proteinG = newValue
            case .carbs: carbsG = newValue
            case .fat: fatG = newValue
            default: break
            }
        }
    }
}

/// The goals from a day until the next ones start.
struct NutritionGoal: Codable, JournalEdit {
    let startDate: String
    var editedAt: String
    var mutationId: String
    var value: GoalValue
}

struct GoalDraft {
    var amounts: [Nutrient: String]

    init(_ value: GoalValue) {
        amounts = GoalValue.nutrients.reduce(into: [:]) { $0[$1] = value[$1].map(ProfileInput.number) }
    }

    private func text(_ nutrient: Nutrient) -> String {
        (amounts[nutrient] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var problem: String? {
        for nutrient in GoalValue.nutrients where !text(nutrient).isEmpty {
            guard let amount = ProfileInput.decimal(text(nutrient)), (1...FoodDraft.maximum).contains(amount) else {
                return "\(nutrient.title) needs a number from 1 to \(FoodDraft.maximum.formatted())."
            }
        }
        return nil
    }

    var value: GoalValue {
        GoalValue.nutrients.reduce(into: GoalValue()) { $0[$1] = ProfileInput.decimal(text($1)) }
    }

    /// The least that Harvard Health advises without a health professional's supervision.
    static func calorieFloor(sex: String?) -> Double { sex == "male" ? 1500 : 1200 }

    func warning(sex: String?) -> String? {
        let floor = Self.calorieFloor(sex: sex)
        guard problem == nil, let calories = value.caloriesKcal, calories < floor else { return nil }
        return "This is very low. \(sex == "male" ? "Men" : "Adults") are advised to eat at least \(floor.formatted()) kcal a day unless a health professional is supervising them."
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
                amountField(.calories)
            } footer: {
                if let warning = draft.warning(sex: sex) {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(HealthTheme.ink)
                        .accessibilityIdentifier("nutrition.goalWarning")
                }
            }
            Section {
                ForEach(Nutrient.macros) { amountField($0) }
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
