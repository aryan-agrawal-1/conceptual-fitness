import SwiftUI

enum NutritionPalette {
    static let sky = [Color(light: 0x32123F, dark: 0x0F0712), Color(light: 0x6B2360, dark: 0x2A1030),
                      Color(light: 0x93306A, dark: 0x3B1638)]
    static let berry = Color(light: 0xC93A7C, dark: 0x8E2A5E)
    static let coral = Color(light: 0xEF6F5E, dark: 0xB8483F)
    static let honey = Color(light: 0xF5B23E, dark: 0x94610F)
    static let empty = [Color(light: 0x5A1E50, dark: 0x2B1230), Color(light: 0x64254F, dark: 0x301530),
                        Color(light: 0x6D2C4C, dark: 0x34182E)]
    static let layerInk = Color(light: 0x3A0F16, dark: 0xFFFFFF)
    static let selectedDay = Color(hex: 0x6B2360)
    static let honeyBar = Color(light: 0xD98E12, dark: 0xE0A23A)
    static let coralBar = Color(light: 0xE0604F, dark: 0xF08373)
    static let accent = Color(light: 0xC93A7C, dark: 0xE0609A)
    static let peel = Color(light: 0xF08A1D, dark: 0xB06A18)
    static let flesh = Color(light: 0xFBA93A, dark: 0xC98330)
    static let pith = Color(light: 0xFFEBC2, dark: 0xE0C79A)
    static let leaf = Color(light: 0x58A85C, dark: 0x3F7A45)
    static let vein = Color(hex: 0xCDEBC0)
}

/// How a day's protein, carbs and fat fill the glass, from the surface down.
struct NutritionPour: Equatable {
    /// The share of the glass for each of protein, carbs and fat. Nil when the amount is unknown.
    let shares: [Double?]
    let fill: Double
    let hasFood: Bool
    /// With goals, how far across each layer reaches. Nil for a layer with no amount and no goal.
    let reaches: [Double?]?

    init(day: NutritionDay, goals: GoalValue = GoalValue(), fullCalories: Double?, hidesNumbers: Bool) {
        let amounts = Nutrient.macros.map(day.total)
        let known = amounts.compactMap(\.self)
        let total = known.reduce(0, +)
        shares = amounts.map { amount in
            amount.map { hidesNumbers || total <= 0 ? 1 / Double(known.count) : $0 / total }
        }
        hasFood = !day.food.isEmpty
        if !hidesNumbers, let calories = day.total(.calories), let fullCalories, fullCalories > 0 {
            fill = min(calories / fullCalories, 1)
        } else {
            fill = 1
        }
        if !hidesNumbers, Nutrient.macros.contains(where: { goals[$0] != nil }) {
            reaches = Nutrient.macros.map { nutrient in
                let amount = day.total(nutrient)
                guard let goal = goals[nutrient] else { return amount.map { _ in 1 } }
                return min((amount ?? 0) / goal, 1)
            }
        } else {
            reaches = nil
        }
    }

    /// True when there is food but none of it lists protein, carbs or fat.
    var isUnlisted: Bool { reaches == nil && hasFood && shares.allSatisfy { $0 == nil } }

    /// Known layers always have room for their label, and share out the rest.
    func heights(label: CGFloat, spare: CGFloat) -> [CGFloat] {
        if let reaches {
            let shown = reaches.count(where: { $0 != nil })
            return reaches.map { $0 == nil ? 0 : label + spare / CGFloat(shown) }
        }
        guard shares.contains(where: { $0 != nil }) else { return [hasFood ? label + spare * fill : label / 2, 0, 0] }
        return shares.map { share in share.map { label + spare * fill * $0 } ?? 0 }
    }
}

struct NutritionHero: View {
    let day: NutritionDay
    let goals: GoalValue
    let calorieRange: CalorieRange?
    let date: String
    let today: String
    let fullCalories: Double?
    let isLoading: Bool
    let hidesNumbers: Bool
    let hasLogs: (String) -> Bool
    let choose: (String) -> Void
    @Environment(\.profileUnits) private var units
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var width: CGFloat = 0
    @ScaledMetric(relativeTo: .title2) private var labelHeight: CGFloat = 28
    @ScaledMetric(relativeTo: .largeTitle) private var valueSize: CGFloat = 40

    static let sideInset: CGFloat = 16
    private static let overscroll: CGFloat = 600
    private static let fade: CGFloat = 44
    private static let floor: CGFloat = 32
    private static let spare: CGFloat = 24
    private static let headroom: CGFloat = 34

    private var pour: NutritionPour {
        NutritionPour(day: day, goals: goals, fullCalories: fullCalories, hidesNumbers: hidesNumbers)
    }

    var body: some View {
        let pour = pour
        let heights = pour.heights(label: labelHeight, spare: Self.spare)
        VStack(alignment: .leading, spacing: 0) {
            summary
                .padding(.top, typeSize.isAccessibilitySize ? 8 : -36)
            week.padding(.top, 10)
            layers(pour, heights)
                .frame(height: labelHeight * 3 + Self.spare + Self.headroom, alignment: .bottom)
                .padding(.bottom, Self.floor)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { scene(pour, heights).padding(.horizontal, -Self.sideInset) }
        .animation(reduceMotion ? nil : .smooth(duration: 0.7), value: pour)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 + Self.sideInset * 2 }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(JournalDay.title(date, today: today))
                .font(.subheadline.weight(.semibold))
                .opacity(0.86)
                .accessibilityAddTraits(.isHeader)
            ZStack(alignment: .leading) {
                Text(verbatim: "0")
                    .font(.system(size: valueSize, weight: .bold, design: .rounded))
                    .hidden()
                if let headline {
                    Text(headline)
                        .font(.system(.title, design: .rounded, weight: .bold))
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    calories
                        .contentTransition(.numericText())
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(spoken(.calories))
                }
            }
            Text(details)
                .font(.subheadline.weight(.medium))
                .opacity(0.92)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var calories: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 0) {
                calorieAmount
                calorieUnit
            }
        } else {
            Text("\(calorieAmount)  \(calorieUnit)")
        }
    }

    private var calorieAmount: Text {
        Text(day.total(.calories).map(Nutrient.calories.number) ?? "--")
            .font(.system(size: valueSize, weight: .bold, design: .rounded).monospacedDigit())
    }

    private var calorieUnit: Text {
        Text(shownRange.map { "of \($0.text)" } ?? Nutrient.calories.unit)
            .font(.body.weight(.semibold))
            .foregroundStyle(.white.opacity(0.86))
    }

    private var shownRange: CalorieRange? { hidesNumbers ? nil : calorieRange }

    /// Where the day stands against the calorie goal, or the goal itself before anything is logged.
    private var progress: String? {
        guard !hidesNumbers, goals.balance != nil else { return nil }
        guard let shownRange else { return "Calories burned not known yet" }
        guard let calories = day.total(.calories) else {
            return day.food.isEmpty ? "Range \(shownRange.text)" : nil
        }
        return shownRange.status(eaten: calories)
    }

    private func spoken(_ nutrient: Nutrient) -> String {
        if day.food.isEmpty, let goal = goals[nutrient].flatMap(nutrient.text) {
            return "\(nutrient.title), nothing logged, goal \(goal)"
        }
        let amount = nutrient.text(day.total(nutrient)) ?? "unknown"
        if nutrient == .calories, let shownRange { return "Calories, \(amount), range \(shownRange.spoken)" }
        return "\(nutrient.title), \(amount)" + (goals[nutrient].map { " of \(nutrient.text($0) ?? "")" } ?? "")
    }

    private var headline: String? {
        if isLoading { return "Loading…" }
        if day.food.isEmpty { return date == today ? "No food yet" : "No food logged" }
        return hidesNumbers ? "Food logged" : nil
    }

    private var details: String {
        if isLoading { return "Getting your food and water" }
        var parts = [progress ?? (day.food.isEmpty ? nil : FitnessNumber.counted(day.food.count, "food"))].compactMap(\.self)
        if let water = day.waterMl { parts.append(hidesNumbers ? "Water logged" : "\(units.volumeText(water)) water") }
        if parts.isEmpty { return date == today ? "Log something to start filling your day." : "Nothing was logged on this day." }
        return parts.joined(separator: " · ")
    }

    private var week: some View {
        HStack(spacing: 4) {
            ForEach(JournalDay.week(endingOn: weekEnd)) { item in
                let isSelected = item.id == date
                Button { choose(item.id) } label: {
                    VStack(spacing: 2) {
                        Text(item.letter).font(.caption2.weight(.medium))
                        Text(item.number).font(.system(.subheadline, design: .rounded, weight: .bold))
                        Circle()
                            .frame(width: 5, height: 5)
                            .opacity(hasLogs(item.id) ? 1 : 0)
                    }
                    .padding(.vertical, 5)
                    .foregroundStyle(isSelected ? NutritionPalette.selectedDay : .white)
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(.white.opacity(isSelected ? 1 : 0.2), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(JournalDay.title(item.id, today: today))
                .accessibilityValue(hasLogs(item.id) ? "Something logged" : "Nothing logged")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
    }

    private var weekEnd: String {
        JournalDay.week(endingOn: today).contains { $0.id == date } ? today : date
    }

    private func layers(_ pour: NutritionPour, _ heights: [CGFloat]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if pour.isUnlisted {
                Text("Protein, carbs and fat not listed")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.top, 4)
                    .frame(height: heights[0])
            }
            ForEach(Array(Nutrient.macros.enumerated()), id: \.element) { index, nutrient in
                if heights[index] > 0, !pour.isUnlisted, pour.reaches != nil || day.total(nutrient) != nil {
                    layerLabel(nutrient, ink: index == 0 ? .white : NutritionPalette.layerInk, reach: pour.reaches?[index] ?? 1)
                        .padding(.top, 4)
                        .frame(height: heights[index])
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(hidesNumbers ? nutrient.title : spoken(nutrient))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Uses the layer's own ink where the layer is filled, and white past the end of it.
    private func layerLabel(_ nutrient: Nutrient, ink: Color, reach: Double) -> some View {
        let end = reach < 1 ? max(width * reach - Self.sideInset, 0) : width
        return layerText(nutrient)
            .foregroundStyle(ink)
            .mask(alignment: .leading) { Rectangle().frame(width: end) }
            .overlay(alignment: .leading) {
                layerText(nutrient)
                    .foregroundStyle(.white)
                    .mask { Rectangle().padding(.leading, end) }
            }
    }

    private func layerText(_ nutrient: Nutrient) -> some View {
        let title = Text(nutrient.title).font(.subheadline.weight(.semibold))
        return Group {
            if hidesNumbers {
                title
            } else {
                Text("\(layerAmount(nutrient))  \(title)").contentTransition(.numericText())
            }
        }
        .font(.subheadline)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }

    private func layerAmount(_ nutrient: Nutrient) -> Text {
        let amount = day.total(nutrient)
        let goal = goals[nutrient].flatMap(nutrient.text)
        let value = Text((goal == nil ? nutrient.text(amount) : amount.map(nutrient.number)) ?? "--")
            .font(.system(.headline, design: .rounded, weight: .bold).monospacedDigit())
        guard let goal else { return value }
        return Text("\(value) \(Text("of \(goal)").font(.system(.subheadline, design: .rounded, weight: .semibold).monospacedDigit()))")
    }

    private func scene(_ pour: NutritionPour, _ heights: [CGFloat]) -> some View {
        GeometryReader { proxy in
            let total = proxy.size.height + Self.overscroll
            NutritionPourScene(heights: heights, reaches: pour.reaches, width: proxy.size.width, floor: Self.floor)
                .frame(height: total, alignment: .bottom)
                .background {
                    LinearGradient(stops: [
                        .init(color: NutritionPalette.sky[0], location: Self.overscroll / total),
                        .init(color: NutritionPalette.sky[1], location: (Self.overscroll + proxy.size.height * 0.55) / total),
                        .init(color: NutritionPalette.sky[2], location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
                .mask { LinearGradient.bottomFade(Self.fade / total) }
                .offset(y: -Self.overscroll)
        }
        .accessibilityHidden(true)
    }
}

struct NutritionPourScene: View {
    let heights: [CGFloat]
    var reaches: [Double?]?
    var width: CGFloat = 0
    let floor: CGFloat
    var hasGarnish = true

    private static let restingTime = 12.0
    private static let colors = [NutritionPalette.berry, NutritionPalette.coral, NutritionPalette.honey]
    private static let waves: [(cycles: Double, phase: Double, speed: Double)] = [
        (1.4, 2.4, 0.55), (1.2, 0.6, -0.42), (1.5, 3.6, 0.34)
    ]

    private func reach(_ index: Int) -> Double { reaches.map { $0[index] ?? 0 } ?? 1 }

    /// With goals, the slice floats where the top layer ends.
    private var garnishInset: CGFloat {
        guard let reaches, let top = reaches.compactMap(\.self).first else { return 40 }
        return min(max(40, width * (1 - top) + 8), max(40, width - NutritionGarnish.width - 16))
    }

    private var surface: CGFloat { floor + heights.reduce(0, +) }

    var body: some View {
        SceneTimeline(restingTime: Self.restingTime) { time in
            ZStack(alignment: .bottom) {
                if reaches == nil {
                    NutritionWave(level: surface + 5, time: time, cycles: 1.3, phase: 1, speed: 0.4)
                        .fill(NutritionPalette.berry.opacity(0.45))
                }
                if hasGarnish {
                    NutritionGarnish()
                        .rotationEffect(.degrees(sin(time * 0.7) * 3))
                        .offset(y: sin(time * 0.9) * 2)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, garnishInset)
                        .offset(y: NutritionGarnish.size / 2 - surface - 4)
                }
                ForEach(Self.colors.indices, id: \.self) { index in
                    let wave = Self.waves[index]
                    let level = heights[index] > 0 ? floor + heights[index...].reduce(0, +) : 0
                    let layer = NutritionWave(level: level, time: time, cycles: wave.cycles, phase: wave.phase, speed: wave.speed)
                    if reaches != nil { layer.fill(NutritionPalette.empty[index]) }
                    layer.reaching(reach(index)).fill(Self.colors[index])
                }
                bubbles(time: time).frame(height: max(surface - 14, 0))
            }
        }
    }

    private func bubbles(time: Double) -> some View {
        Canvas(rendersAsynchronously: true) { context, size in
            for bubble in 0..<16 {
                let climb = (time * (0.03 + 0.03 * sceneNoise(bubble, 1)) + sceneNoise(bubble, 2)).truncatingRemainder(dividingBy: 1)
                let across = 0.36 + 0.62 * sceneNoise(bubble, 3)
                let radius = 1.5 + 3 * sceneNoise(bubble, 4)
                let center = CGPoint(x: size.width * across + sin(time * 0.8 + Double(bubble)) * 4, y: size.height * (1 - climb))
                let opacity = (0.14 + 0.22 * sceneNoise(bubble, 5)) * min(climb, 1 - climb, 0.15) / 0.15
                context.fill(Path(center: center, radius: radius), with: .color(.white.opacity(opacity)))
            }
        }
    }
}

private struct NutritionWave: Shape {
    var level: CGFloat
    var reach = 1.0
    let time: Double
    let cycles: Double
    let phase: Double
    let speed: Double

    var animatableData: AnimatablePair<CGFloat, Double> {
        get { AnimatablePair(level, reach) }
        set { (level, reach) = (newValue.first, newValue.second) }
    }

    func reaching(_ reach: Double) -> Self {
        var wave = self
        wave.reach = reach
        return wave
    }

    private func swell(at position: Double) -> Double {
        let turn = position * 2 * .pi * cycles
        return 3.5 * sin(turn + phase + time * speed) + 1.4 * sin(turn * 2.1 + phase * 1.7 - time * speed * 0.8)
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard level > 0, reach > 0, rect.width > 0 else { return path }
        let end = reach < 1 ? rect.width * reach : rect.width + 6
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        for x in stride(from: 0, through: end, by: 6) {
            path.addLine(to: CGPoint(x: rect.minX + x, y: rect.maxY - level + swell(at: x / rect.width)))
        }
        if reach < 1 {
            for depth in stride(from: swell(at: reach), through: level, by: 4) {
                let ripple = 3 * sin(depth / 9 + phase + time * 0.8)
                path.addLine(to: CGPoint(x: rect.minX + max(end + ripple, 0), y: rect.maxY - level + depth))
            }
        }
        path.addLine(to: CGPoint(x: rect.minX + end, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// A slice of orange with a leaf, floating on the surface.
private struct NutritionGarnish: View {
    static let size: CGFloat = 48
    static let width = size + leafWidth
    private static let leafWidth: CGFloat = 24

    var body: some View {
        Canvas { context, size in
            drawLeaf(in: context, base: CGPoint(x: 6, y: size.height / 2 + 4))
            drawSlice(in: context, center: CGPoint(x: size.width - Self.size / 2, y: size.height / 2), radius: Self.size / 2 - 2)
        }
        .frame(width: Self.width, height: Self.size)
    }

    private func drawLeaf(in context: GraphicsContext, base: CGPoint) {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: base.x + x * 0.75, y: base.y + y * 0.75) }
        var leaf = Path()
        leaf.move(to: point(0, 0))
        leaf.addCurve(to: point(22, -32), control1: point(-4, -18), control2: point(6, -30))
        leaf.addCurve(to: point(0, 0), control1: point(24, -16), control2: point(16, -2))
        context.fill(leaf, with: .color(NutritionPalette.leaf))
        var vein = Path()
        vein.move(to: point(0, 0))
        vein.addQuadCurve(to: point(20, -29), control: point(8, -17))
        context.stroke(vein, with: .color(NutritionPalette.vein.opacity(0.7)), lineWidth: 1.5)
    }

    private func drawSlice(in context: GraphicsContext, center: CGPoint, radius: CGFloat) {
        context.fill(Path(center: center, radius: radius), with: .color(NutritionPalette.peel))
        context.fill(Path(center: center, radius: radius * 0.88), with: .color(NutritionPalette.pith))
        for segment in 0..<8 {
            let start = Angle.degrees(Double(segment) * 45 + 15)
            let end = Angle.degrees(Double(segment) * 45 + 54)
            let middle = Angle.degrees(Double(segment) * 45 + 34.5).radians
            var wedge = Path()
            wedge.move(to: CGPoint(x: center.x + cos(middle) * radius * 0.1, y: center.y + sin(middle) * radius * 0.1))
            wedge.addArc(center: center, radius: radius * 0.8, startAngle: start, endAngle: end, clockwise: false)
            wedge.closeSubpath()
            context.fill(wedge, with: .color(NutritionPalette.flesh))
            context.stroke(wedge, with: .color(NutritionPalette.flesh), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
    }
}
