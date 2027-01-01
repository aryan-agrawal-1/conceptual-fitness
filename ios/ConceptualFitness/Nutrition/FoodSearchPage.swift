import SwiftUI

struct FoodSearchPage: View {
    let history: FoodHistory
    let row: (FoodValue) -> LogFoodRow
    let close: () -> Void
    let create: (String) -> Void
    let open: (FoundFood) -> Void
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var results: FoodResults
    @State private var query = ""
    @State private var searched = ""
    @State private var isSearching = true

    init(catalogue: FoodCatalogue, history: FoodHistory, row: @escaping (FoodValue) -> LogFoodRow,
         close: @escaping () -> Void, create: @escaping (String) -> Void, open: @escaping (FoundFood) -> Void) {
        self.history = history
        self.row = row
        self.close = close
        self.create = create
        self.open = open
        _results = StateObject(wrappedValue: FoodResults { try await catalogue.search($0, for: $1, page: $2) })
    }

    private var name: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let foods = history.matching(query)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if !foods.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        NutritionSectionTitle(title: "Your foods")
                        FoodPanel(foods: foods, row: row)
                    }
                }
                if name.isEmpty {
                    if foods.isEmpty { note("Search for any food, or for something you’ve logged before.") }
                } else if searched.isEmpty {
                    searchButton
                } else {
                    AllFoodsSection(results: results, hidesNumbers: hidesNumbers, open: open)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .background { AppBackground() }
        .safeAreaInset(edge: .bottom) {
            if !name.isEmpty { createButton }
        }
        .searchable(
            text: $query, isPresented: $isSearching, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search foods"
        )
        .onSubmit(of: .search, search)
        .onChange(of: name) { if name != searched { clear() } }
        .onChange(of: isSearching) { if !isSearching { close() } }
        .autocorrectionDisabled()
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func search() {
        guard !name.isEmpty, name != searched else { return }
        searched = name
        results.search(for: name)
    }

    private func clear() {
        guard !searched.isEmpty else { return }
        searched = ""
        results.clear()
    }

    private func note(_ text: String) -> some View {
        Text(text).secondaryInk(.subheadline).padding(.horizontal, 4)
    }

    private var searchButton: some View {
        wideButton("Search all foods for “\(name)”", symbol: "magnifyingglass", action: search)
            .accessibilityIdentifier("logFood.searchAll")
    }

    private var createButton: some View {
        wideButton("Add “\(name)” as a new food", symbol: "plus") { create(name) }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(HealthTheme.page)
            .accessibilityIdentifier("logFood.create")
    }

    private func wideButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .panelSurface(cornerRadius: 16)
        }
        .buttonStyle(.pressScale)
    }
}

/// The credit that the Open Database License asks for wherever the data is shown.
private struct OpenFoodFactsCredit: View {
    var source = "From"
    let link: URL

    private var markdown: String {
        "\(source) [Open Food Facts](\(link.absoluteString)), under the [Open Database License](\(OpenFoodFacts.license.absoluteString))"
    }

    var body: some View {
        Text(LocalizedStringKey(markdown))
            .tint(HealthTheme.ink)
    }
}

private struct AllFoodsSection: View {
    @ObservedObject var results: FoodResults
    let hidesNumbers: Bool
    let open: (FoundFood) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            NutritionSectionTitle(title: "All foods")
            if !results.visible.isEmpty {
                LazyVStack(spacing: 0) {
                    ForEach(results.visible) { food in
                        if food.id != results.visible.first?.id { FitnessDivider(leading: 56) }
                        FoundFoodRow(food: food, hidesNumbers: hidesNumbers) { open(food) }
                    }
                }
                .panelSurface()
            }
            if !results.loading.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .accessibilityLabel("Searching all foods")
            } else if results.hasMore {
                button("Show more", action: results.showMore).padding(.horizontal, 4)
            } else if results.foods.isEmpty, results.failures.isEmpty {
                Text("No foods match.").secondaryInk(.subheadline).padding(.horizontal, 4)
            }
            if let failure { failureNote(failure) }
            if !results.foods.isEmpty { credits.secondaryInk(.footnote).padding(.horizontal, 4) }
        }
    }

    private var failure: String? {
        let failures = results.failures
        guard let error = failures.values.first else { return nil }
        if failures.count == FoodCatalogue.Source.allCases.count { return FoodSearchFailure.message(for: error) }
        return FoodSearchFailure.message(for: error, missing: failures[.usda] == nil ? "Packaged foods" : "Everyday foods")
    }

    private func failureNote(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(message).secondaryInk(.subheadline)
            button("Retry", action: results.retry)
        }
        .paddedPanel(16, cornerRadius: 22)
    }

    private var credits: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Everyday foods are from USDA FoodData Central.")
            OpenFoodFactsCredit(source: "Packaged foods are from", link: OpenFoodFacts.website)
        }
    }

    private func button(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressScale)
        .accessibilityLabel("\(label), all foods")
    }
}

@MainActor
enum FoodSearchFailure {
    /// `missing` names the foods that are left out when only one source failed.
    static func message(for error: any Error, missing: String? = nil) -> String {
        if (error as? URLError)?.code == .notConnectedToInternet { return "You’re offline. Connect to search for foods." }
        if InsightsConnection.status(error) == 429 { return "That’s a lot of searches. Wait a minute, then try again." }
        return missing.map { "\($0) couldn’t load, so they’re missing here." }
            ?? "Search isn’t working right now. Try again, or add the food yourself."
    }
}

private struct FoundFoodRow: View {
    let food: FoundFood
    let hidesNumbers: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                FoodGlass(food: food.value(grams: 100), hidesNumbers: hidesNumbers)
                VStack(alignment: .leading, spacing: 1) {
                    Text(food.name).font(.body.weight(.semibold)).foregroundStyle(HealthTheme.ink)
                    Text(detail).secondaryInk(.subheadline)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(HealthTheme.secondaryInk)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens it to choose an amount")
        .accessibilityIdentifier("logFood.found")
    }

    private var kind: String {
        switch food.id {
        case .usda: "Everyday"
        case .openFoodFacts: food.brand ?? "Packaged"
        case .label: "From a label"
        }
    }

    private var detail: String {
        let energy = Nutrient.calories.text(food.per100[.calories]).map { "\($0) per 100 \(food.unit)" } ?? "Calories unknown"
        return hidesNumbers ? kind : "\(kind) · \(energy)"
    }
}

/// How much of a found food was eaten: a number of portions, or a weight.
struct FoodAmount: Equatable {
    static let mostGrams = 10_000.0
    var portion: FoundFood.Portion?
    var text: String

    /// The first portion the food lists, or 100 g.
    init(for food: FoundFood) {
        portion = food.portions.first
        text = portion == nil ? "100" : "1"
    }

    /// Nil when the amount can't be used.
    var grams: Double? {
        guard let number = ProfileInput.decimal(text), number > 0 else { return nil }
        let grams = number * (portion?.grams ?? 1)
        return grams <= Self.mostGrams ? grams : nil
    }

    /// Keeps the same amount of food when changing between portions and weight.
    mutating func measure(in portion: FoundFood.Portion?) {
        guard portion != self.portion else { return }
        text = portion == nil ? grams.map { ProfileInput.number(($0 * 10).rounded() / 10) } ?? "100" : "1"
        self.portion = portion
    }
}

struct FoundFoodPage: View {
    let catalogue: FoodCatalogue
    let meal: Meal
    /// Takes the food and its origin, and returns what went wrong, or nil when it was saved.
    let save: (FoodDraft, String) -> String?
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var food: FoundFood
    @State private var amount: FoodAmount
    @State private var isLoading: Bool
    @State private var loadFailed = false
    @State private var failure: String?
    @FocusState private var isTyping: Bool

    init(food: FoundFood, catalogue: FoodCatalogue, meal: Meal, save: @escaping (FoodDraft, String) -> String?) {
        self.catalogue = catalogue
        self.meal = meal
        self.save = save
        _food = State(initialValue: food)
        _amount = State(initialValue: FoodAmount(for: food))
        // Scanned foods arrive with everything that is known about them.
        _isLoading = State(initialValue: food.origin == "manual")
    }

    private var draft: FoodDraft? {
        amount.grams.map { FoodDraft(food.value(grams: $0, meal: meal)) }
    }

    private var problem: String? {
        guard let draft else {
            return "Enter an amount above 0, up to \(ProfileInput.number(FoodAmount.mostGrams / 1000)) \(food.unit == "ml" ? "litres" : "kg")."
        }
        return draft.problem
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(food.name)
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .foregroundStyle(HealthTheme.ink)
                        .accessibilityAddTraits(.isHeader)
                    if let brand = food.brand { Text(brand).secondaryInk(.body) }
                }
                .padding(.horizontal, 4)
                amountPanel
                if isLoading {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Loading portion sizes").secondaryInk(.footnote)
                    }
                    .padding(.horizontal, 4)
                    .accessibilityElement(children: .combine)
                } else if loadFailed {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Portion sizes couldn’t load. You can still enter an amount in \(food.unit).").secondaryInk(.footnote)
                        Button("Retry") { Task { await load() } }
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(HealthTheme.ink)
                            .frame(minHeight: 44)
                    }
                    .padding(.horizontal, 4)
                }
                if !hidesNumbers { nutrients }
                if let message = failure ?? problem { Text(message).secondaryInk(.footnote).padding(.horizontal, 4) }
                credit.secondaryInk(.footnote).padding(.horizontal, 4)
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
        .background { AppBackground() }
        .safeAreaInset(edge: .bottom) {
            Button { failure = draft.flatMap { save($0, food.origin) } } label: { PrimaryActionLabel(title: "Add to \(meal.phrase)") }
                .buttonStyle(.pressScale)
                .disabled(problem != nil)
                .opacity(problem == nil ? 1 : 0.4)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(HealthTheme.page)
                .accessibilityIdentifier("foundFood.add")
        }
        .navigationTitle("Add food")
        .navigationBarTitleDisplayMode(.inline)
        .task { if isLoading { await load() } }
    }

    private func load() async {
        isLoading = true
        loadFailed = false
        do {
            let untouched = amount == FoodAmount(for: food)
            let detailed = try await catalogue.details(of: food)
            let isStillUntouched = untouched && amount == FoodAmount(for: food)
            food = detailed
            if isStillUntouched, !isTyping { amount = FoodAmount(for: detailed) }
            isLoading = false
        } catch let error where InsightsConnection.isCancellation(error) {
        } catch {
            loadFailed = true
            isLoading = false
        }
    }

    private var amountPanel: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            TextField("0", text: $amount.text)
                .font(.system(.title, design: .rounded, weight: .bold))
                .foregroundStyle(HealthTheme.ink)
                .keyboardType(.decimalPad)
                .focused($isTyping)
                .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 90, minHeight: 44)
                .accessibilityLabel(amount.portion == nil ? "Amount in \(spokenUnit)" : "Number of portions")
                .accessibilityIdentifier("foundFood.amount")
            Menu {
                Picker("Measure", selection: Binding(get: { amount.portion }, set: { amount.measure(in: $0) })) {
                    ForEach(food.portions, id: \.self) { Text(label($0)).tag(Optional($0)) }
                    Text(food.unit).tag(FoundFood.Portion?.none)
                }
            } label: {
                HStack(spacing: 6) {
                    Text(amount.portion.map { "× \(label($0))" } ?? food.unit)
                        .multilineTextAlignment(.leading)
                    if !food.portions.isEmpty {
                        Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                    }
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .disabled(food.portions.isEmpty)
            .accessibilityLabel("Measure, \(amount.portion.map(label) ?? spokenUnit)")
            .accessibilityIdentifier("foundFood.measure")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .panelSurface()
    }

    private var spokenUnit: String { food.unit == "ml" ? "millilitres" : "grams" }

    private func label(_ portion: FoundFood.Portion) -> String {
        "\(portion.name) (\(ProfileInput.number((portion.grams * 10).rounded() / 10)) \(food.unit))"
    }

    private var nutrients: some View {
        let value = food.value(grams: amount.grams ?? 0)
        return VStack(spacing: 0) {
            ForEach(Nutrient.allCases) { nutrient in
                if nutrient != .calories { FitnessDivider(leading: 16) }
                LabeledContent {
                    Text(amount.grams == nil ? "–" : nutrient.text(value[keyPath: nutrient.amount]) ?? "Unknown")
                        .monospacedDigit()
                        .foregroundStyle(HealthTheme.ink)
                } label: {
                    Text(nutrient.title).foregroundStyle(HealthTheme.secondaryInk)
                }
                .font(nutrient == .calories ? .body.weight(.bold) : .body)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .accessibilityElement(children: .combine)
            }
        }
        .panelSurface()
    }

    @ViewBuilder private var credit: some View {
        switch food.id {
        case .usda: Text("From USDA FoodData Central")
        case .label: Text("Read from the label")
        case .openFoodFacts(let barcode): OpenFoodFactsCredit(link: OpenFoodFacts.productPage(barcode))
        }
    }
}
