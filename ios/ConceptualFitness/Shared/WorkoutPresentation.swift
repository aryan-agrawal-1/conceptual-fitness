import SwiftUI

enum WorkoutActivityFamily {
    case walking
    case running
    case cycling
    case swimming
    case strength
    case mobility
    case mixed

    var symbolName: String {
        switch self {
        case .walking: return "figure.walk"
        case .running: return "figure.run"
        case .cycling: return "bicycle"
        case .swimming: return "figure.pool.swim"
        case .strength: return "dumbbell.fill"
        case .mobility: return "figure.cooldown"
        case .mixed: return "figure.mixed.cardio"
        }
    }

    var accent: Color {
        switch self {
        case .walking: return Color(red: 0.10, green: 0.55, blue: 0.64)
        case .running: return Color(red: 0.82, green: 0.22, blue: 0.28)
        case .cycling: return Color(red: 0.08, green: 0.50, blue: 0.78)
        case .swimming: return Color(red: 0.05, green: 0.58, blue: 0.76)
        case .strength: return Color(red: 0.39, green: 0.37, blue: 0.46)
        case .mobility: return Color(red: 0.10, green: 0.55, blue: 0.42)
        case .mixed: return HealthTheme.color(for: .activity)
        }
    }
}

struct WorkoutPresentation {
    let displayName: String
    let family: WorkoutActivityFamily
    let strainAccent: Color
    let intensityLabel: String?

    init(type: String?, intensity: String?, strainLoadPoints: Double?) {
        displayName = Self.normalizedName(type)
        family = Self.activityFamily(for: type)
        strainAccent = Self.strainAccent(for: intensity, strainLoadPoints: strainLoadPoints)
        intensityLabel = Self.normalizedIntensity(intensity)
    }

    private static func normalizedName(_ type: String?) -> String {
        guard let type else { return "Workout" }
        let normalized = type
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "Workout" }
        return normalized.capitalized
    }

    private static func normalizedIntensity(_ intensity: String?) -> String? {
        guard let intensity, !intensity.isEmpty, intensity != "unknown" else { return nil }
        return intensity.displayTitle
    }

    private static func activityFamily(for type: String?) -> WorkoutActivityFamily {
        let type = type?.lowercased() ?? ""
        if type.contains("run") { return .running }
        if type.contains("cycl") || type.contains("bike") { return .cycling }
        if type.contains("walk") { return .walking }
        if type.contains("swim") { return .swimming }
        if type.contains("strength") || type.contains("weight") { return .strength }
        if type.contains("yoga") || type.contains("mobility") || type.contains("stretch") { return .mobility }
        return .mixed
    }

    private static func strainAccent(for intensity: String?, strainLoadPoints: Double?) -> Color {
        switch intensity?.lowercased() {
        case "peak":
            return HealthTheme.color(for: .risk)
        case "vigorous", "high":
            return HealthTheme.color(for: .strain)
        case "moderate":
            return HealthTheme.color(for: .stable)
        case "light", "low":
            return HealthTheme.color(for: .positive)
        default:
            if let strainLoadPoints {
                if strainLoadPoints >= 80 { return HealthTheme.color(for: .risk) }
                if strainLoadPoints >= 45 { return HealthTheme.color(for: .strain) }
                if strainLoadPoints >= 18 { return HealthTheme.color(for: .stable) }
            }
            return HealthTheme.color(for: .missing)
        }
    }
}
