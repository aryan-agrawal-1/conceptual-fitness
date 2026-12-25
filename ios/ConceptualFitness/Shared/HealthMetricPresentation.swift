import SwiftUI

struct HealthMetricPresentation {
    let title: String
    let unit: String
    let systemImage: String
    let domain: HealthMetricDomain
    var drawsBars = false
    let higherIsBetter: Bool?

    var tint: Color { HealthTheme.color(for: domain) }

    static func presentation(for key: String) -> HealthMetricPresentation {
        switch key {
        case "heart_rate_variability":
            return .init(title: "HRV", unit: "ms", systemImage: "waveform.path.ecg", domain: .recovery, higherIsBetter: true)
        case "resting_heart_rate":
            return .init(title: "Resting HR", unit: "bpm", systemImage: "heart.fill", domain: .heart, higherIsBetter: false)
        case "heart_rate":
            return .init(title: "Heart Rate", unit: "bpm", systemImage: "heart.text.square.fill", domain: .heart, higherIsBetter: nil)
        case "skin_temperature_variation":
            return .init(title: "Skin Temp", unit: "C", systemImage: "thermometer", domain: .temperature, higherIsBetter: nil)
        case "oxygen_saturation":
            return .init(title: "SpO2", unit: "%", systemImage: "lungs.fill", domain: .respiratory, higherIsBetter: true)
        case "respiratory_rate":
            return .init(title: "Respiratory", unit: "br/min", systemImage: "wind", domain: .respiratory, higherIsBetter: false)
        case "vo2_max":
            return .init(title: "VO2 Max", unit: "ml/kg/min", systemImage: "figure.run", domain: .activity, higherIsBetter: true)
        case "sleep":
            return .init(title: "Sleep", unit: "min", systemImage: "bed.double.fill", domain: .sleep, drawsBars: true, higherIsBetter: true)
        case "steps":
            return .init(title: "Steps", unit: "", systemImage: "shoeprints.fill", domain: .activity, drawsBars: true, higherIsBetter: true)
        case "total_calories":
            return .init(title: "Calories Burned", unit: "kcal", systemImage: "flame.fill", domain: .energy, drawsBars: true, higherIsBetter: nil)
        case "distance":
            return .init(title: "Distance", unit: "km", systemImage: "point.topleft.down.curvedto.point.bottomright.up", domain: .activity, drawsBars: true, higherIsBetter: true)
        default:
            return .init(title: key.displayTitle, unit: "", systemImage: "chart.xyaxis.line", domain: .neutral, higherIsBetter: nil)
        }
    }
}
