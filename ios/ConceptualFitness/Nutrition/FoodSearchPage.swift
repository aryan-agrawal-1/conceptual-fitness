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
                if !name.isEmpty {
                    if searched.isEmpty {
                        searchButton
                    } else {
                        AllFoodsSection(results: results, hidesNumbers: hidesNumbers, open: open)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .keepsDragsFromTapping()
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
struct OpenFoodFactsCredit: View {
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
            Text("Everyday foods are from USDA FoodData Central and UK CoFID (Open Government Licence).")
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
        if (error as? URLError)?.code == .notConnectedToInternet { return "You’re offline." }
        if InsightsConnection.status(error) == 429 { return "Too many searches. Try again in a minute." }
        return missing.map { "\($0) couldn’t load." }
            ?? "Search isn’t working right now."
    }
}

private struct FoundFoodRow: View {
    let food: FoundFood
    let hidesNumbers: Bool
    let open: () -> Void

    var body: some View {
        ScrollSafeButton(action: open) {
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
        case .usda, .cofid: "Everyday"
        case .openFoodFacts: food.brand ?? "Packaged"
        case .label: "From a label"
        case .estimate: "Estimate"
        case .logged: "Logged before"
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

/// A found food while its amount is chosen and its values are corrected.
struct FoundFoodDraft {
    private(set) var food: FoundFood
    var amount: FoodAmount {
        didSet { if amount != oldValue { typed = [:] } }
    }
    /// What was typed for the current amount. It is worked out again when the amount changes.
    private var typed: [Nutrient: String] = [:]
    private var corrected: Set<Nutrient> = []
    private var isRenamed = false
    var name: String {
        get { food.name }
        set {
            guard newValue != food.name else { return }
            food.name = newValue
            isRenamed = true
        }
    }

    init(_ food: FoundFood) {
        self.food = food
        amount = FoodAmount(for: food)
    }

    func text(_ nutrient: Nutrient) -> String {
        if let typed = typed[nutrient] { return typed }
        guard let grams = amount.grams, let per100 = food.per100[nutrient] else { return "" }
        let isWhole = nutrient == .calories || nutrient == .sodium
        let value = per100 * grams / 100
        return ProfileInput.number(isWhole ? value.rounded() : (value * 10).rounded() / 10)
    }

    /// Corrects the food itself, so that the value still follows the amount.
    mutating func correct(_ nutrient: Nutrient, _ text: String) {
        guard let grams = amount.grams, text != self.text(nutrient) else { return }
        typed[nutrient] = text
        let isEmpty = text.trimmingCharacters(in: .whitespaces).isEmpty
        guard isEmpty || Self.value(text) != nil else { return }
        food.per100[nutrient] = Self.value(text).map { $0 * 100 / grams }
        corrected.insert(nutrient)
    }

    /// Takes in portions that loaded later without undoing what someone already changed.
    mutating func update(_ detailed: FoundFood, isTyping: Bool) {
        let isUntouched = amount == FoodAmount(for: food) && corrected.isEmpty && !isTyping
        var detailed = detailed
        for nutrient in corrected { detailed.per100[nutrient] = food.per100[nutrient] }
        if isRenamed { detailed.name = food.name }
        food = detailed
        if isUntouched { amount = FoodAmount(for: detailed) }
    }

    func value(meal: Meal) -> FoodDraft? { amount.grams.map { FoodDraft(food.value(grams: $0, meal: meal)) } }

    var problem: String? {
        guard let draft = value(meal: .snack) else {
            guard food.isWeighed else { return "Enter a number above 0, up to \(ProfileInput.number(FoodAmount.mostGrams / 100))." }
            return "Enter an amount above 0, up to \(ProfileInput.number(FoodAmount.mostGrams / 1000)) \(food.unit == "ml" ? "litres" : "kg")."
        }
        let wrong = Nutrient.allCases.first { nutrient in
            typed[nutrient].map { !$0.trimmingCharacters(in: .whitespaces).isEmpty && Self.value($0) == nil } ?? false
        }
        return wrong.map { "\($0.title) needs a number from \(FoodDraft.range)." } ?? draft.problem
    }

    private static func value(_ text: String) -> Double? {
        ProfileInput.decimal(text).flatMap { (0...FoodDraft.maximum).contains($0) ? $0 : nil }
    }
}

/// A number of portions, or a weight, with the choice between them.
struct FoodAmountField<Field: Hashable>: View {
    let food: FoundFood
    @Binding var amount: FoodAmount
    let focus: FocusState<Field?>.Binding
    let field: Field
    var font = Font.system(.title, design: .rounded, weight: .bold)
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            TextField("0", text: $amount.text)
                .font(font)
                .foregroundStyle(HealthTheme.ink)
                .keyboardType(.decimalPad)
                .focused(focus, equals: field)
                .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : 90, minHeight: 44)
                .accessibilityLabel(amount.portion == nil ? "Amount in \(spokenUnit)" : "Number of portions")
                .accessibilityIdentifier("foundFood.amount")
            Menu {
                Picker("Measure", selection: Binding(get: { amount.portion }, set: { amount.measure(in: $0) })) {
                    ForEach(food.portions, id: \.self) { Text(label($0)).tag(Optional($0)) }
                    if food.isWeighed { Text(food.unit).tag(FoundFood.Portion?.none) }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(amount.portion.map { "× \(label($0))" } ?? food.unit)
                        .multilineTextAlignment(.leading)
                    if canMeasure {
                        Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                    }
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .disabled(!canMeasure)
            .accessibilityLabel("Measure, \(amount.portion.map(label) ?? spokenUnit)")
            .accessibilityIdentifier("foundFood.measure")
        }
    }

    private var spokenUnit: String { food.unit == "ml" ? "millilitres" : "grams" }

    private var canMeasure: Bool { food.isWeighed && !food.portions.isEmpty }

    private func label(_ portion: FoundFood.Portion) -> String {
        guard food.isWeighed else { return portion.name }
        return "\(portion.name) (\(ProfileInput.number((portion.grams * 10).rounded() / 10)) \(food.unit))"
    }
}

/// Where any food is checked and changed, whether it is about to be added or was logged already.
struct FoundFoodPage<Extra: View>: View {
    private enum Field: Hashable {
        case name, amount
        case value(Nutrient)
    }

    let catalogue: FoodCatalogue
    @Binding var moment: LogMoment
    let chooseMeal: (Meal) -> Void
    /// What the button says instead of adding to the meal, for food that is already logged.
    let saveTitle: String?
    /// Takes the food and its origin, and returns what went wrong, or nil when it was saved.
    let save: (FoodDraft, String) -> String?
    /// Takes the corrected food instead of saving it.
    var done: ((FoundFoodDraft) -> Void)?
    let extra: Extra
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft: FoundFoodDraft
    @State private var isLoading: Bool
    @State private var loadFailed = false
    @State private var failure: String?
    @FocusState private var focus: Field?

    init(food: FoundFood, catalogue: FoodCatalogue, moment: Binding<LogMoment>, chooseMeal: @escaping (Meal) -> Void,
         saveTitle: String? = nil, save: @escaping (FoodDraft, String) -> String?,
         @ViewBuilder extra: () -> Extra = { EmptyView() }) {
        self.catalogue = catalogue
        _moment = moment
        self.chooseMeal = chooseMeal
        self.saveTitle = saveTitle
        self.save = save
        self.extra = extra()
        _draft = State(initialValue: FoundFoodDraft(food))
        _isLoading = State(initialValue: food.lacksDetails)
    }

    /// For one food of a meal that is not added yet. The meal and time belong to all of them.
    init(draft: FoundFoodDraft, catalogue: FoodCatalogue, moment: LogMoment, done: @escaping (FoundFoodDraft) -> Void)
    where Extra == EmptyView {
        self.catalogue = catalogue
        _moment = .constant(moment)
        chooseMeal = { _ in }
        saveTitle = "Done"
        save = { _, _ in nil }
        self.done = done
        extra = EmptyView()
        _draft = State(initialValue: draft)
        _isLoading = State(initialValue: false)
    }

    private var food: FoundFood { draft.food }
    private var amount: FoodAmount { draft.amount }
    private var problem: String? { draft.problem }

    var body: some View {
        ScrollViewReader { page in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("Name", text: $draft.name, axis: .vertical)
                            .font(.system(.title2, design: .rounded, weight: .bold))
                            .foregroundStyle(HealthTheme.ink)
                            .focused($focus, equals: .name)
                            .accessibilityLabel("Name")
                            .accessibilityIdentifier("foundFood.name")
                        if let brand = food.brand { Text(brand).secondaryInk(.body) }
                    }
                    .padding(.horizontal, 4)
                    FoodAmountField(food: food, amount: $draft.amount, focus: $focus, field: .amount)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .panelSurface()
                        .id(Field.amount)
                    if isLoading {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Loading portion sizes").secondaryInk(.footnote)
                        }
                        .padding(.horizontal, 4)
                        .accessibilityElement(children: .combine)
                    } else if loadFailed {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Portion sizes couldn’t load.").secondaryInk(.footnote)
                            Button("Retry") { Task { await load() } }
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(HealthTheme.ink)
                                .frame(minHeight: 44)
                        }
                        .padding(.horizontal, 4)
                    }
                    // Numbers stay hidden while adding, but someone who opens their own food came to change it.
                    if !hidesNumbers || !food.isWeighed { nutrients }
                    if done == nil { when }
                    extra
                    credit.secondaryInk(.footnote).padding(.horizontal, 4)
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background { AppBackground() }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    if let message = failure ?? problem {
                        Text(message).secondaryInk(.footnote).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                    }
                    Button {
                        if let done { return done(draft) }
                        failure = draft.value(meal: moment.meal).flatMap { save($0, food.origin) }
                    } label: {
                        PrimaryActionLabel(title: saveTitle ?? "Add to \(moment.meal.phrase)")
                    }
                    .buttonStyle(.pressScale)
                    .disabled(problem != nil)
                    .opacity(problem == nil ? 1 : 0.4)
                    .accessibilityIdentifier("foundFood.add")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(HealthTheme.page)
            }
            .onChange(of: problem) {
                if let focus { withAnimation(.smooth(duration: 0.25)) { page.scrollTo(focus, anchor: .center) } }
            }
        }
        .navigationTitle(saveTitle == nil ? "Add food" : "Edit food")
        .interactiveDismissDisabled()
        .navigationBarTitleDisplayMode(.inline)
        .task { if isLoading { await load() } }
    }

    private func load() async {
        isLoading = true
        loadFailed = false
        do {
            let detailed = try await catalogue.details(of: food)
            draft.update(detailed, isTyping: focus != nil)
            isLoading = false
        } catch let error where InsightsConnection.isCancellation(error) {
        } catch {
            loadFailed = true
            isLoading = false
        }
    }

    private var nutrients: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                ForEach(Nutrient.allCases) { nutrient in
                    if nutrient != .calories { FitnessDivider(leading: 16) }
                    FoodFieldRow(title: nutrient.title) {
                        TextField("Unknown", text: Binding(get: { draft.text(nutrient) }, set: { draft.correct(nutrient, $0) }))
                            .keyboardType(.decimalPad)
                            .monospacedDigit()
                            .focused($focus, equals: .value(nutrient))
                            .accessibilityLabel("\(nutrient.title) in \(nutrient.spokenUnit)")
                            .accessibilityIdentifier("foundFood.\(nutrient)")
                        Text(nutrient.unit).secondaryInk(.body).accessibilityHidden(true)
                    }
                    .id(Field.value(nutrient))
                }
            }
            .panelSurface()
            .disabled(amount.grams == nil)
        }
    }

    private var when: some View {
        VStack(spacing: 0) {
            FoodFieldRow(title: "Meal") {
                Menu {
                    Picker("Meal", selection: Binding(get: { moment.meal }, set: chooseMeal)) {
                        ForEach(Meal.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(moment.meal.title)
                        Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold)).accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Meal, \(moment.meal.title)")
                .accessibilityIdentifier("foundFood.meal")
            }
            FitnessDivider(leading: 16)
            FoodFieldRow(title: "Time") {
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        timePicker("Date", showing: .date)
                        timePicker("Time", showing: .hourAndMinute)
                    }
                } else {
                    timePicker("Time", showing: [.date, .hourAndMinute])
                }
            }
        }
        .panelSurface()
    }

    private func timePicker(_ title: String, showing components: DatePickerComponents) -> some View {
        DatePicker(
            title, selection: Binding(get: { moment.instant() }, set: { moment.move(to: $0) }),
            in: ...max(Date(), moment.instant()), displayedComponents: components
        )
        .labelsHidden()
        .environment(\.timeZone, NutritionTime.calendar(moment.timezone).timeZone)
        .accessibilityIdentifier("foundFood.\(title.lowercased())")
    }

    @ViewBuilder private var credit: some View {
        switch food.id {
        case .usda: Text("From USDA FoodData Central")
        case .cofid: Text("From UK CoFID (Open Government Licence)")
        case .estimate: EstimateLabel()
        case .label, .logged: EmptyView()
        case .openFoodFacts(let barcode): OpenFoodFactsCredit(link: OpenFoodFacts.productPage(barcode))
        }
    }
}
