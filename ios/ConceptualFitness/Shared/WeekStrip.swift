import SwiftUI

/// Seven days at a time, ending today. Swiping sideways shows earlier weeks without changing the chosen day.
struct WeekStrip<DayLabel: View>: View {
    let today: String
    let selected: String
    /// Goes up with each choice made in the calendar, so choosing the selected day again returns to its week.
    let choiceCount: Int
    let sideInset: CGFloat
    let choose: (String) -> Void
    let spokenValue: (String) -> String
    @ViewBuilder let label: (JournalDay.Item, _ isSelected: Bool) -> DayLabel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var weeksAgo: Int?

    init(today: String, selected: String, choiceCount: Int, sideInset: CGFloat,
         choose: @escaping (String) -> Void,
         spokenValue: @escaping (String) -> String,
         @ViewBuilder label: @escaping (JournalDay.Item, _ isSelected: Bool) -> DayLabel) {
        self.today = today
        self.selected = selected
        self.choiceCount = choiceCount
        self.sideInset = sideInset
        self.choose = choose
        self.spokenValue = spokenValue
        self.label = label
        _weeksAgo = State(initialValue: JournalDay.weeksAgo(selected, today: today))
    }

    /// Ten years, or more when an older day was chosen in the calendar.
    private var weekCount: Int { max(520, JournalDay.weeksAgo(selected, today: today) + 1) }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach((0..<weekCount).reversed(), id: \.self) { weeksAgo in
                    week(endingOn: JournalDay.shift(today, by: -7 * weeksAgo))
                        .padding(.horizontal, sideInset)
                        .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $weeksAgo)
        .defaultScrollAnchor(.trailing, for: .initialOffset)
        .scrollIndicators(.hidden)
        .padding(.horizontal, -sideInset)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .onChange(of: [selected, today]) { showSelectedWeek() }
        .onChange(of: choiceCount) { showSelectedWeek() }
    }

    private func showSelectedWeek() {
        withAnimation(reduceMotion ? nil : .snappy) { weeksAgo = JournalDay.weeksAgo(selected, today: today) }
    }

    private func week(endingOn end: String) -> some View {
        HStack(spacing: 4) {
            ForEach(JournalDay.week(endingOn: end)) { item in
                let isSelected = item.id == selected
                Button { choose(item.id) } label: {
                    label(item, isSelected).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(JournalDay.title(item.id, today: today))
                .accessibilityValue(spokenValue(item.id))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}
