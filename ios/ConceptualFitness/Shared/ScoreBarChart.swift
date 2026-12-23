import SwiftUI

struct ScoreBar: Identifiable {
    let id: String
    let axisLabel: String
    let value: Double?
    let fraction: Double
    var band: String?
    let color: Color
    var opacity: Double = 1
    let readout: ScoreReadoutText?
    var accessibilityLabel: String?
}

struct ScoreBarStyle {
    var spacing: CGFloat = 6
    var axisSpacing: CGFloat = 7
    var axisLabelHeight: CGFloat?
    var axisLabelScale: CGFloat = 0.6
    var selectsFromAxisLabels = false
    var outlinesSelection = false
    let fullBarHeight: (_ availableHeight: CGFloat) -> CGFloat
    var targetFraction: Double?
    var readoutValueScale: CGFloat?
    var readoutDetailScale: CGFloat?
    let emptyText: String
}

struct ScoreBarChart: View {
    let bars: [ScoreBar]
    let style: ScoreBarStyle
    @State private var selectedID: String?

    private var selectedBar: ScoreBar? {
        bars.first { $0.id == selectedID } ?? bars.last { $0.value != nil }
    }

    var body: some View {
        let selectedBar = self.selectedBar

        VStack(alignment: .leading, spacing: 14) {
            ScoreReadout(
                text: selectedBar?.readout,
                valueScale: style.readoutValueScale,
                detailScale: style.readoutDetailScale,
                emptyText: style.emptyText
            )

            GeometryReader { proxy in
                let chartHeight = max(1, proxy.size.height - 24)

                ZStack(alignment: .bottomLeading) {
                    if let targetFraction = style.targetFraction {
                        ScoreTargetLine(
                            y: chartHeight - chartHeight * CGFloat(targetFraction),
                            width: proxy.size.width
                        )
                    }

                    if let index = bars.firstIndex(where: { $0.id == selectedBar?.id }) {
                        ChartInspectionLine(
                            x: (CGFloat(index) + 0.5) / CGFloat(bars.count) * proxy.size.width,
                            top: 0,
                            height: chartHeight
                        )
                    }

                    HStack(alignment: .bottom, spacing: style.spacing) {
                        ForEach(bars) { bar in
                            mark(for: bar, isSelected: bar.id == selectedBar?.id, in: proxy.size)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                selectBar(atX: value.location.x, width: proxy.size.width)
                            }
                    )
                }
            }
        }
    }

    private func mark(for bar: ScoreBar, isSelected: Bool, in size: CGSize) -> some View {
        let height = max(4, style.fullBarHeight(size.height) * CGFloat(bar.fraction))

        return ChartMark(key: ChartMarkKey(
            id: bar.id,
            isSelected: isSelected,
            value: bar.value,
            band: bar.band,
            markCount: bars.count,
            geometry: CGRect(x: 0, y: 0, width: size.width, height: height)
        )) {
            VStack(spacing: style.axisSpacing) {
                barButton(for: bar, isSelected: isSelected, height: height)
                axisLabel(for: bar, isSelected: isSelected)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    @ViewBuilder
    private func barButton(for bar: ScoreBar, isSelected: Bool, height: CGFloat) -> some View {
        let button = Button {
            selectedID = bar.id
        } label: {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(bar.color.gradient)
                .opacity(bar.opacity)
                .overlay {
                    if style.outlinesSelection, isSelected {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(.primary.opacity(0.35), lineWidth: 2)
                    }
                }
                .frame(height: height)
        }
        .buttonStyle(.plain)

        if let accessibilityLabel = bar.accessibilityLabel {
            button.accessibilityLabel(accessibilityLabel)
        } else {
            button
        }
    }

    @ViewBuilder
    private func axisLabel(for bar: ScoreBar, isSelected: Bool) -> some View {
        let label = Text(bar.axisLabel)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(isSelected ? .primary : .secondary)
            .lineLimit(1)
            .minimumScaleFactor(style.axisLabelScale)
            .frame(height: style.axisLabelHeight)

        if style.selectsFromAxisLabels {
            label
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onTapGesture {
                    selectedID = bar.id
                }
        } else {
            label
        }
    }

    private func selectBar(atX x: CGFloat, width: CGFloat) {
        let index = SharedChartGeometry.nearestBucketIndex(to: x, width: width, count: bars.count)
        guard let index else { return }
        selectedID = bars[index].id
    }
}

private struct ScoreTargetLine: View {
    let y: CGFloat
    let width: CGFloat

    var body: some View {
        DashedChartLine(
            start: CGPoint(x: 0, y: y),
            end: CGPoint(x: width, y: y),
            style: .secondary.opacity(0.55),
            dash: [4, 4]
        )

        Text("Target")
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(HealthTheme.card, in: Capsule())
            .position(x: width - 24, y: max(10, y - 10))
    }
}

struct ScoreReadoutText {
    let value: String
    let detail: String
}

struct ScoreReadout: View {
    let text: ScoreReadoutText?
    var valueTint: Color = .primary
    var valueScale: CGFloat?
    var detailScale: CGFloat?
    let emptyText: String

    var body: some View {
        if let text {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(text.value)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(valueTint)
                    .lineLimit(valueScale == nil ? nil : 1)
                    .minimumScaleFactor(valueScale ?? 1)
                Text(text.detail)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(detailScale == nil ? nil : 1)
                    .minimumScaleFactor(detailScale ?? 1)
            }
        } else {
            Text(emptyText)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        }
    }
}
