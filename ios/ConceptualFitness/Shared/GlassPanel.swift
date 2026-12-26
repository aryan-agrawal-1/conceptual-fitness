import SwiftUI

struct AppBackground: View {
    var body: some View {
        HealthTheme.page.ignoresSafeArea()
    }
}

struct ScenePanelSurface: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.panelSurface(cornerRadius: cornerRadius)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay { shape.strokeBorder(edge, lineWidth: 1) }
                .shadow(color: .black.opacity(0.08), radius: 20, y: 10)
        }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    }

    private var edge: Color {
        if contrast == .increased { return HealthTheme.ink.opacity(0.5) }
        return .white.opacity(colorScheme == .dark ? 0.14 : 0.55)
    }
}

extension View {
    func panelSurface(cornerRadius: CGFloat = 22) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background(HealthTheme.card, in: shape)
            .overlay { shape.strokeBorder(HealthTheme.hairline, lineWidth: 1) }
    }

    func paddedPanel(_ padding: CGFloat = 18, cornerRadius: CGFloat = 20) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelSurface(cornerRadius: cornerRadius)
    }

    func scenePanelSurface(cornerRadius: CGFloat = 22) -> some View {
        modifier(ScenePanelSurface(cornerRadius: cornerRadius))
    }

    @ViewBuilder
    func glassControlSurface(cornerRadius: CGFloat = 22) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
        } else {
            self.scenePanelSurface(cornerRadius: cornerRadius)
        }
    }
}

private struct ScaledNumberFont: ViewModifier {
    @ScaledMetric private var size: CGFloat

    init(size: CGFloat, relativeTo style: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: .bold, design: .rounded))
    }
}

/// A row that becomes a column when its content no longer fits side by side at the larger text sizes.
struct AdaptiveStack<Content: View>: View {
    var alignment: VerticalAlignment = .center
    var spacing: CGFloat?
    var largeSpacing: CGFloat = 8
    var stacksFrom: DynamicTypeSize = .accessibility1
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize < stacksFrom {
            row
        } else {
            ViewThatFits(in: .horizontal) {
                row
                VStack(alignment: .leading, spacing: largeSpacing) { content }
            }
        }
    }

    private var row: some View {
        HStack(alignment: alignment, spacing: typeSize < stacksFrom ? spacing : spacing ?? 8) { content }
    }
}

private struct ChartPanelHeight: ViewModifier {
    let height: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content.frame(height: typeSize.isAccessibilitySize ? height + 110 : height)
    }
}

extension View {
    /// Leaves room above the chart for the readout, which wraps onto more lines at the accessibility text sizes.
    func chartPanelHeight(_ height: CGFloat) -> some View {
        modifier(ChartPanelHeight(height: height))
    }

    func chartTextSize() -> some View {
        dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    func scaledNumberFont(_ size: CGFloat, relativeTo style: Font.TextStyle) -> some View {
        modifier(ScaledNumberFont(size: size, relativeTo: style))
    }
}

struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.smooth(duration: 0.15), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == PressScaleButtonStyle {
    static var pressScale: PressScaleButtonStyle { PressScaleButtonStyle() }
}

struct PrimaryActionLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(.body, design: .rounded, weight: .bold))
            .foregroundStyle(HealthTheme.inverseInk)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(HealthTheme.ink, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct SectionTitle: View {
    let title: String
    var top: CGFloat = 4

    var body: some View {
        Text(title)
            .secondaryInk(.footnote.weight(.semibold))
            .padding(.horizontal, 4)
            .padding(.top, top)
            .accessibilityAddTraits(.isHeader)
    }
}
