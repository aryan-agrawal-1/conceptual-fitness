import SwiftUI

struct FitnessDivider: View {
    var leading: CGFloat = 0

    var body: some View {
        Rectangle()
            .fill(HealthTheme.hairline)
            .frame(height: 1)
            .padding(.leading, leading)
    }
}

struct FitnessPlaceholder: View {
    let height: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
            .fill(HealthTheme.track)
            .frame(height: height)
            .accessibilityHidden(true)
    }
}

struct FitnessSectionTitle: View {
    let title: String
    let top: CGFloat

    var body: some View {
        Text(title)
            .secondaryInk(.footnote.weight(.semibold))
            .padding(.horizontal, 4)
            .padding(.top, top)
            .accessibilityAddTraits(.isHeader)
    }
}

struct FitnessMenuIcon: View {
    let width: CGFloat

    var body: some View {
        Image(systemName: "ellipsis")
            .secondaryInk(.body.weight(.semibold))
            .frame(width: width, height: 44)
            .contentShape(Rectangle())
    }
}

extension View {
    func secondaryInk(_ font: Font) -> some View {
        self.font(font).foregroundStyle(HealthTheme.secondaryInk)
    }

    func choiceBackground(
        _ shape: some InsettableShape,
        isSelected: Bool,
        strokeOpacity: Double = 0.24,
        lineWidth: CGFloat = 1.5
    ) -> some View {
        background {
            if isSelected {
                shape.fill(HealthTheme.ink)
            } else {
                shape.strokeBorder(HealthTheme.ink.opacity(strokeOpacity), lineWidth: lineWidth)
            }
        }
    }
}
