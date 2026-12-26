import SwiftUI

enum AppTab {
    case dashboard
    case fitness
    case nutrition
    case insights

    @ViewBuilder
    var label: some View {
        switch self {
        case .dashboard: Label("Dashboard", systemImage: "house.fill")
        case .fitness: Label("Fitness", systemImage: "figure.run")
        case .nutrition: Label("Nutrition", systemImage: "fork.knife")
        case .insights: Label("Insights", systemImage: "sparkles")
        }
    }
}

enum AppRoute: Hashable {
    case metric(String)
    case workout(String)
}
