import SwiftUI

/// What was read from a label, as text that can be corrected.
struct LabelDraft {
    var name: String
    var weight: String
    var unit: String
    var amounts: [Nutrient: String]
    private let label: NutritionLabel

    init(_ label: NutritionLabel, name: String) {
        self.label = label
        self.name = name
        weight = label.weight.map(ProfileInput.number) ?? ""
        unit = label.unit
        amounts = label.amounts.reduce(into: [:]) { result, amount in
            let value = label.listsSalt && amount.key == .sodium ? amount.value / 400 : amount.value
            result[amount.key] = ProfileInput.number(value)
        }
    }

    /// The nutrient as this label lists it.
    func title(_ nutrient: Nutrient) -> String { isSalt(nutrient) ? "Salt" : nutrient.title }
    func unit(_ nutrient: Nutrient) -> String { isSalt(nutrient) ? "g" : nutrient.unit }
    func spokenUnit(_ nutrient: Nutrient) -> String { isSalt(nutrient) ? "grams" : nutrient.spokenUnit }
    private func isSalt(_ nutrient: Nutrient) -> Bool { label.listsSalt && nutrient == .sodium }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var weighed: Double? {
        ProfileInput.decimal(weight).flatMap { $0 > 0 && $0 <= FoodAmount.mostGrams ? $0 : nil }
    }

    private func text(_ nutrient: Nutrient) -> String {
        (amounts[nutrient] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func value(_ nutrient: Nutrient) -> Double? {
        ProfileInput.decimal(text(nutrient)).map { isSalt(nutrient) ? $0 * 400 : $0 }
    }

    private var values: [Nutrient: Double] {
        Nutrient.allCases.reduce(into: [:]) { $0[$1] = value($1) }
    }

    var problem: String? {
        if weighed == nil { return "Enter the weight the label’s amounts are for, such as 100 g or one serving." }
        if let wrong = Nutrient.allCases.first(where: { nutrient in
            !text(nutrient).isEmpty && value(nutrient).map { (0...FoodDraft.maximum).contains($0) } != true
        }) {
            return "\(title(wrong)) needs a number, or leave it empty."
        }
        if values.isEmpty { return "Add at least one amount." }
        if cleanName.isEmpty { return "Add a name, so you can find it next time." }
        return nil
    }

    var looksWrong: Bool { weighed.map { NutritionLabel.looksWrong(values, weight: $0) } ?? false }

    /// Nil while there is a problem.
    var food: FoundFood? {
        guard problem == nil, let weighed else { return nil }
        // A label with only one column is for one serving, whose weight may just have been corrected.
        let serving = label.weight == 100 ? label.serving : weighed
        return FoundFood(
            id: .label(UUID()), name: cleanName, per100: values.mapValues { $0 * 100 / weighed },
            portions: serving.map { $0 == 100 ? [] : [FoundFood.Portion(name: "1 serving", grams: $0)] } ?? [],
            unit: unit, origin: "label"
        )
    }
}

/// Shows what was read next to the packet, so that mistakes are caught before anything is logged.
struct LabelForm: View {
    private enum Field: Hashable {
        case name, weight
        case amount(Nutrient)
    }

    let next: (FoundFood) -> Void
    @State private var draft: LabelDraft
    @FocusState private var focus: Field?

    init(label: NutritionLabel, name: String, next: @escaping (FoundFood) -> Void) {
        self.next = next
        _draft = State(initialValue: LabelDraft(label, name: name))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Check these against the packet, and fix anything that was misread.")
                    .secondaryInk(.subheadline)
                    .padding(.horizontal, 4)
                VStack(spacing: 0) {
                    FoodFieldRow(title: "Name") {
                        TextField("What is it?", text: $draft.name)
                            .focused($focus, equals: .name)
                            .accessibilityLabel("Name")
                            .accessibilityIdentifier("label.name")
                    }
                    FitnessDivider(leading: 16)
                    FoodFieldRow(title: "Amounts are for") {
                        number($draft.weight, field: .weight, label: "Weight the amounts are for")
                        Picker("Unit", selection: $draft.unit) {
                            Text("g").tag("g")
                            Text("ml").tag("ml")
                        }
                        .labelsHidden()
                        .tint(HealthTheme.ink)
                    }
                }
                .panelSurface()
                VStack(spacing: 0) {
                    ForEach(Nutrient.allCases) { nutrient in
                        if nutrient != .calories { FitnessDivider(leading: 16) }
                        FoodFieldRow(title: draft.title(nutrient)) {
                            number(
                                Binding(get: { draft.amounts[nutrient] ?? "" }, set: { draft.amounts[nutrient] = $0 }),
                                field: .amount(nutrient), label: "\(draft.title(nutrient)) in \(draft.spokenUnit(nutrient))"
                            )
                            Text(draft.unit(nutrient)).secondaryInk(.body).accessibilityHidden(true)
                        }
                    }
                }
                .panelSurface()
                if let notice { Text(notice).secondaryInk(.footnote).padding(.horizontal, 4) }
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .background { AppBackground() }
        .safeAreaInset(edge: .bottom) {
            Button { draft.food.map(next) } label: { PrimaryActionLabel(title: "Choose how much") }
                .buttonStyle(.pressScale)
                .disabled(draft.problem != nil)
                .opacity(draft.problem == nil ? 1 : 0.4)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(HealthTheme.page)
                .accessibilityIdentifier("label.next")
        }
        .navigationTitle("Check the label")
        .interactiveDismissDisabled()
        .navigationBarTitleDisplayMode(.inline)
    }

    private var notice: String? {
        draft.problem ?? (draft.looksWrong ? "The calories don’t fit the other amounts, so one of them may be misread." : nil)
    }

    private func number(_ text: Binding<String>, field: Field, label: String) -> some View {
        TextField("Unknown", text: text)
            .keyboardType(.decimalPad)
            .monospacedDigit()
            .focused($focus, equals: field)
            .accessibilityLabel(label)
    }
}

/// A named value that can be changed, which goes under its name at the accessibility text sizes.
struct FoodFieldRow<Input: View>: View {
    let title: String
    @ViewBuilder let input: Input
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let isLarge = typeSize.isAccessibilitySize
        let layout = isLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Text(title).secondaryInk(.body).accessibilityHidden(true)
            HStack(spacing: 6) { input }
                .font(.body.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .multilineTextAlignment(isLarge ? .leading : .trailing)
                .frame(maxWidth: .infinity, alignment: isLarge ? .leading : .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, isLarge ? 10 : 0)
        .frame(minHeight: 48)
    }
}
