import SwiftUI

@MainActor
final class DragFilter {
    private var isDragging = false

    func follow(_ phase: ScrollPhase) { isDragging = phase == .interacting || phase == .decelerating }

    func tap(_ action: () -> Void) {
        if !isDragging { action() }
    }
}

extension EnvironmentValues {
    @Entry var dragFilter: DragFilter?
}

struct ScrollSafeButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @Environment(\.dragFilter) private var filter

    var body: some View {
        Button { if let filter { filter.tap(action) } else { action() } } label: { label }
    }
}

private struct DragFilterModifier: ViewModifier {
    @State private var filter = DragFilter()

    func body(content: Content) -> some View {
        content
            .environment(\.dragFilter, filter)
            .onScrollPhaseChange { _, phase in filter.follow(phase) }
    }
}

extension View {
    func keepsDragsFromTapping() -> some View { modifier(DragFilterModifier()) }
}
