import SwiftUI

/// Says that nobody measured these amounts.
struct EstimateLabel: View {
    var title = "Best-effort estimate"

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "sparkles").accessibilityHidden(true)
            Text(title)
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(HealthTheme.ink)
    }
}

/// Describe a meal, check the foods that were found, and add them all at once.
struct DescribeFoodPage: View {
    private enum Field: Hashable {
        case description
        case amount(MealItem.ID)
    }

    let catalogue: FoodCatalogue
    let moment: LogMoment
    let chooseMeal: (Meal) -> Void
    /// Takes a food and its origin, and returns what went wrong, or nil when it was saved.
    let save: (FoodDraft, String) -> String?
    let finish: () -> Void
    let search: () -> Void
    @StateObject private var log: MealLog
    @State private var text = ""
    /// The description that the foods below came from.
    @State private var readText = ""
    @State private var editing: MealItem?
    @State private var failure: String?
    @FocusState private var focus: Field?
    @AppStorage(NutritionSettings.hidesNumbers) private var hidesNumbers = false
    @Environment(\.dynamicTypeSize) private var typeSize

    init(catalogue: FoodCatalogue, history: FoodHistory = FoodHistory(), moment: LogMoment, chooseMeal: @escaping (Meal) -> Void,
         save: @escaping (FoodDraft, String) -> String?, finish: @escaping () -> Void, search: @escaping () -> Void) {
        self.catalogue = catalogue
        self.moment = moment
        self.chooseMeal = chooseMeal
        self.save = save
        self.finish = finish
        self.search = search
        _log = StateObject(wrappedValue: MealLog(finder: MealFinder(
            read: MealReader.read, estimate: MealReader.estimate, decompose: MealReader.ingredients,
            history: history,
            search: { try await catalogue.search($0, for: $1, page: 1).foods }, details: { try await catalogue.details(of: $0) }
        )))
    }

    private var description: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showsItems: Bool { log.phase == .done && description == readText }

    var body: some View {
        ScrollViewReader { page in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    input
                    switch log.phase {
                    case .reading:
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Finding your foods").secondaryInk(.body)
                        }
                        .padding(.horizontal, 4)
                        .accessibilityElement(children: .combine)
                    case .failed(let message):
                        VStack(alignment: .leading, spacing: 4) {
                            Text(message).secondaryInk(.subheadline)
                            link("Search instead", action: search)
                        }
                        .paddedPanel(16, cornerRadius: 22)
                    case .done where showsItems:
                        foods.id("foods")
                    case .waiting, .done:
                        EmptyView()
                    }
                }
                .padding(16)
            }
            .onChange(of: log.phase) { _, phase in
                // At large text sizes the description fills the screen.
                if phase == .done, typeSize.isAccessibilitySize { withAnimation { page.scrollTo("foods", anchor: .top) } }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background { AppBackground() }
        .safeAreaInset(edge: .bottom) { action }
        .navigationTitle("Describe food")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(!log.items.isEmpty)
        .onAppear { if log.phase == .waiting { focus = .description } }
        .onDisappear { if editing == nil { log.stop() } }
        .onChange(of: log.phase) { _, phase in announce(phase) }
        .sheet(item: $editing) { item in
            NavigationStack {
                FoundFoodPage(draft: item.draft, catalogue: catalogue, moment: moment) { draft in
                    if let index = log.items.firstIndex(where: { $0.id == item.id }) { log.items[index].draft = draft }
                    editing = nil
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { editing = nil } }
                }
            }
            .tint(HealthTheme.ink)
        }
    }

    private func announce(_ phase: MealLog.Phase) {
        let message: String? = switch phase {
        case .waiting, .reading: nil
        case .done: "\(FitnessNumber.counted(log.items.count, "food")) found"
        case .failed(let message): message
        }
        if let message { AccessibilityNotification.Announcement(message).post() }
    }

    private func find() {
        focus = nil
        failure = nil
        readText = description
        log.find(text, found: chooseMeal)
    }

    private var input: some View {
        TextField("Two eggs on toast and a flat white", text: $text, axis: .vertical)
            .font(.title3)
            .foregroundStyle(HealthTheme.ink)
            .lineLimit(3...8)
            .focused($focus, equals: .description)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelSurface()
            .disabled(log.phase == .reading)
            .onChange(of: text) { if text.count > MealReader.longestText { text = String(text.prefix(MealReader.longestText)) } }
            .accessibilityLabel("What did you have?")
            .accessibilityIdentifier("describe.text")
    }

    private var action: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsItems {
                if let message = failure ?? log.problem {
                    Text(message).secondaryInk(.footnote).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                }
                button("Add \(FitnessNumber.counted(log.items.count, "food")) to \(moment.meal.phrase)",
                       isReady: log.problem == nil && log.changing == nil) {
                    failure = log.add(meal: moment.meal, save: save)
                    if failure == nil { finish() }
                }
                .accessibilityIdentifier("describe.add")
            } else {
                button("Find foods", isReady: !description.isEmpty && log.phase != .reading, action: find)
                    .accessibilityIdentifier("describe.find")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(HealthTheme.page)
    }

    private func button(_ title: String, isReady: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { PrimaryActionLabel(title: title) }
            .buttonStyle(.pressScale)
            .disabled(!isReady)
            .opacity(isReady ? 1 : 0.4)
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressScale)
    }

    // MARK: Foods

    private var foods: some View {
        VStack(alignment: .leading, spacing: 12) {
            if log.lookupFailed {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Food search isn’t working right now, so some amounts are estimates.").secondaryInk(.subheadline)
                    link("Retry", action: find)
                }
                .paddedPanel(16, cornerRadius: 22)
            }
            VStack(spacing: 0) {
                ForEach($log.items) { $item in
                    if item.id != log.items.first?.id { FitnessDivider(leading: 16) }
                    row($item)
                }
            }
            .panelSurface()
            credits.secondaryInk(.footnote).padding(.horizontal, 4)
        }
    }

    private func row(_ item: Binding<MealItem>) -> some View {
        let food = item.wrappedValue
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                Button { editing = food } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(food.draft.food.loggedName).font(.body.weight(.semibold)).foregroundStyle(HealthTheme.ink)
                        if !hidesNumbers { Text(energy(food)).monospacedDigit().secondaryInk(.subheadline) }
                        if let match = food.match {
                            Text(match.loggedName).secondaryInk(.footnote)
                            if food.isAmountGuessed { EstimateLabel(title: "Amount is a best-effort estimate") }
                        } else {
                            EstimateLabel()
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens it to edit")
                .accessibilityIdentifier("describe.food")
                if log.changing == food.id {
                    ProgressView().frame(width: 44, height: 44).accessibilityLabel("Changing the food")
                } else {
                    options(food)
                }
            }
            FoodAmountField(food: food.draft.food, amount: item.draft.amount, focus: $focus, field: .amount(food.id),
                            font: .system(.title3, design: .rounded, weight: .bold))
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
    }

    private func energy(_ item: MealItem) -> String {
        let text = item.draft.text(.calories)
        return text.isEmpty ? "Calories unknown" : "\(text) \(Nutrient.calories.unit)"
    }

    private func options(_ item: MealItem) -> some View {
        Menu {
            if !item.others.isEmpty || !item.isEstimate {
                Section("Use instead") {
                    ForEach(item.others) { other in
                        Button { log.replace(item, with: other) } label: {
                            Text(other.loggedName)
                            if !hidesNumbers, let energy = Nutrient.calories.text(other.per100[.calories]) {
                                Text("\(energy) per 100 \(other.unit)")
                            }
                        }
                    }
                    if !item.isEstimate { Button("An estimate", systemImage: "sparkles") { log.replace(item, with: nil) } }
                }
            }
            Button("Remove", systemImage: "trash", role: .destructive) { log.remove(item) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(log.changing != nil)
        .accessibilityLabel("Options for \(item.draft.name)")
        .accessibilityIdentifier("describe.options")
    }

    /// The credits that the food lists ask for, for the ones that were used.
    private var credits: some View {
        let sources = log.items.compactMap(\.match?.id)
        return VStack(alignment: .leading, spacing: 4) {
            if sources.contains(where: { if case .usda = $0 { true } else { false } }) {
                Text("Everyday foods are from USDA FoodData Central.")
            }
            if sources.contains(where: { if case .cofid = $0 { true } else { false } }) {
                Text("UK everyday foods are from CoFID (Open Government Licence).")
            }
            if sources.contains(where: { if case .openFoodFacts = $0 { true } else { false } }) {
                OpenFoodFactsCredit(source: "Packaged foods are from", link: OpenFoodFacts.website)
            }
        }
    }
}
