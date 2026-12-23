import Foundation

enum OnboardingStep {
    case name
    case location
    case manualTimezone
    case birthday
    case sex
    case height
    case weight
    case device

    var scene: OnboardingScene {
        switch self {
        case .name: .name
        case .location: .location
        case .manualTimezone: .timezone
        case .birthday: .birthday
        case .sex: .sex
        case .height: .height
        case .weight: .weight
        case .device: .device
        }
    }

    var previous: OnboardingStep {
        switch self {
        case .name, .location: .name
        case .manualTimezone, .birthday: .location
        case .sex: .birthday
        case .height: .sex
        case .weight: .height
        case .device: .weight
        }
    }

    var headlineInset: CGFloat {
        switch self {
        case .location: 300
        case .name, .birthday, .sex, .height, .weight: 150
        case .manualTimezone, .device: 16
        }
    }

    var title: String {
        switch self {
        case .name: "What should we call you?"
        case .location: "Make every day line up"
        case .manualTimezone: "Choose your timezone"
        case .birthday: "When were you born?"
        case .sex: "What’s your sex?"
        case .height: "How tall are you?"
        case .weight: "What do you weigh?"
        case .device: "Which device do you wear?"
        }
    }

    var subtitle: String? {
        switch self {
        case .name: nil
        case .location: "Your location keeps sleep and workouts on your local day, and matches the dashboard sky to your weather."
        case .manualTimezone: "Weather stays off without location."
        case .birthday: "Age sets your heart-rate zones."
        case .sex: "Sets how heart-rate effort counts toward Strain."
        case .height: "Saved to your profile."
        case .weight: "The load for bodyweight exercises in Strain."
        case .device: "Scores come from your device. Journal and workouts work without one."
        }
    }

    var primaryActionTitle: String {
        switch self {
        case .location: "Use my location"
        case .device: "Finish"
        default: "Continue"
        }
    }
}

enum OnboardingSex: String, CaseIterable, Identifiable {
    case female
    case male
    case other
    case preferNotToSay

    var id: String { rawValue }

    var title: String {
        switch self {
        case .female: "Female"
        case .male: "Male"
        case .other: "Other"
        case .preferNotToSay: "Prefer not to say"
        }
    }

    var backendValue: String {
        switch self {
        case .female: "female"
        case .male: "male"
        case .other, .preferNotToSay: "not_specified"
        }
    }

    var cardioCoefficient: Double {
        switch self {
        case .female: 1.67
        case .male: 1.92
        case .other, .preferNotToSay: 1.795
        }
    }

    init?(backendValue: String) {
        let readable: [OnboardingSex] = [.female, .male, .preferNotToSay]
        guard let match = readable.first(where: { $0.backendValue == backendValue }) else { return nil }
        self = match
    }
}

extension ProfileUnits {
    static var regionDefault: ProfileUnits {
        Locale.current.region?.identifier == "US" ? .imperial : .metric
    }
}

struct TimezoneChoice: Identifiable, Hashable {
    let identifier: String
    let name: String

    var id: String { identifier }

    init(_ identifier: String, _ name: String) {
        self.identifier = identifier
        self.name = name
    }
}

struct TimezoneCountry: Identifiable, Hashable {
    let code: String
    let name: String
    let timezones: [TimezoneChoice]

    var id: String { code }

    init(_ code: String, _ name: String, _ timezones: [TimezoneChoice]) {
        self.code = code
        self.name = name
        self.timezones = timezones
    }

    init(_ code: String, _ name: String, zone identifier: String, named zoneName: String? = nil) {
        self.init(code, name, [TimezoneChoice(identifier, zoneName ?? name)])
    }

    static let defaultCountry = TimezoneCountry("GB", "United Kingdom", zone: "Europe/London")

    static let all: [TimezoneCountry] = [
        defaultCountry,
        TimezoneCountry("US", "United States", [
            TimezoneChoice("America/New_York", "Eastern"),
            TimezoneChoice("America/Chicago", "Central"),
            TimezoneChoice("America/Denver", "Mountain"),
            TimezoneChoice("America/Los_Angeles", "Pacific"),
            TimezoneChoice("America/Anchorage", "Alaska"),
            TimezoneChoice("Pacific/Honolulu", "Hawaii"),
        ]),
        TimezoneCountry("CA", "Canada", [
            TimezoneChoice("America/Toronto", "Eastern"),
            TimezoneChoice("America/Winnipeg", "Central"),
            TimezoneChoice("America/Edmonton", "Mountain"),
            TimezoneChoice("America/Vancouver", "Pacific"),
            TimezoneChoice("America/Halifax", "Atlantic"),
        ]),
        TimezoneCountry("AU", "Australia", [
            TimezoneChoice("Australia/Sydney", "Eastern"),
            TimezoneChoice("Australia/Adelaide", "Central"),
            TimezoneChoice("Australia/Perth", "Western"),
        ]),
        TimezoneCountry("IE", "Ireland", zone: "Europe/Dublin"),
        TimezoneCountry("FR", "France", zone: "Europe/Paris"),
        TimezoneCountry("DE", "Germany", zone: "Europe/Berlin"),
        TimezoneCountry("ES", "Spain", zone: "Europe/Madrid", named: "Mainland Spain"),
        TimezoneCountry("IT", "Italy", zone: "Europe/Rome"),
        TimezoneCountry("NL", "Netherlands", zone: "Europe/Amsterdam"),
        TimezoneCountry("SE", "Sweden", zone: "Europe/Stockholm"),
        TimezoneCountry("NO", "Norway", zone: "Europe/Oslo"),
        TimezoneCountry("DK", "Denmark", zone: "Europe/Copenhagen"),
        TimezoneCountry("CH", "Switzerland", zone: "Europe/Zurich"),
        TimezoneCountry("PT", "Portugal", zone: "Europe/Lisbon"),
        TimezoneCountry("IN", "India", zone: "Asia/Kolkata"),
        TimezoneCountry("SG", "Singapore", zone: "Asia/Singapore"),
        TimezoneCountry("JP", "Japan", zone: "Asia/Tokyo"),
        TimezoneCountry("KR", "South Korea", zone: "Asia/Seoul"),
        TimezoneCountry("CN", "China", zone: "Asia/Shanghai"),
        TimezoneCountry("BR", "Brazil", zone: "America/Sao_Paulo", named: "Brasilia"),
        TimezoneCountry("MX", "Mexico", zone: "America/Mexico_City", named: "Central"),
        TimezoneCountry("NZ", "New Zealand", zone: "Pacific/Auckland"),
        TimezoneCountry("ZA", "South Africa", zone: "Africa/Johannesburg"),
        TimezoneCountry("AE", "United Arab Emirates", zone: "Asia/Dubai", named: "UAE"),
        TimezoneCountry("OTHER", "Other", TimeZone.knownTimeZoneIdentifiers.map { TimezoneChoice($0, $0) }),
    ]
}
