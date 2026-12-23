import SwiftUI

struct DisclosureChevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }
}

struct InsightRow<Content: View, Trailing: View>: View {
    let symbol: String
    var trailingGap: CGFloat = 0
    @ViewBuilder let content: Content
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).foregroundStyle(HealthTheme.color(for: .activity))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) { content }
            Spacer(minLength: trailingGap)
            trailing
        }
    }
}

extension InsightRow where Trailing == DisclosureChevron {
    init(symbol: String, @ViewBuilder content: () -> Content) {
        self.init(symbol: symbol, content: content, trailing: { DisclosureChevron() })
    }
}

struct WorkingLabel: View {
    let title: String
    let isWorking: Bool

    var body: some View {
        HStack {
            if isWorking { ProgressView().tint(.white) }
            Text(title).font(.body.weight(.semibold))
        }
        .frame(maxWidth: .infinity, minHeight: 44)
    }
}

struct SkyDetailScreen<Header: View, Content: View, Value: Equatable>: View {
    let group: PatternGroup
    let animatedValue: Value
    @ViewBuilder let header: Header
    @ViewBuilder let content: Content
    @State private var heroBehindToolbar = true

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) { header }
                        .skyHeader(group, top: 8, fadeOverlap: 8)
                        .onGeometryChange(for: Bool.self) { $0.frame(in: .global).maxY > 150 } action: {
                            heroBehindToolbar = $0
                        }
                    content
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .animation(.snappy, value: animatedValue)
            }
            .hidesTopScrollEdge(heroBehindToolbar)
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

extension View {
    func insightCard(padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panelSurface(cornerRadius: 22)
    }

    func skyHeader(_ group: PatternGroup, top: CGFloat, fadeOverlap: CGFloat) -> some View {
        foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, top)
            .padding(.bottom, PatternsSky.bottomFade - fadeOverlap)
            .background { PatternsSky(group: group).padding(.horizontal, -16) }
    }

    @ViewBuilder func hidesTopScrollEdge(_ hidden: Bool) -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectHidden(hidden, for: .top)
        } else {
            self
        }
    }
}
