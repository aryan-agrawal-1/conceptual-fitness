enum DataSourceDevice: String, CaseIterable, Identifiable {
    case appleWatch = "apple_health"
    case fitbit = "google_health"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .appleWatch: "Apple Watch"
        case .fitbit: "Fitbit / Google devices"
        }
    }

    var detail: String {
        switch self {
        case .appleWatch: "Through Apple Health"
        case .fitbit: "Use the Google account from your Google Health app"
        }
    }

    var shortName: String {
        switch self {
        case .appleWatch: "Apple Watch"
        case .fitbit: "Fitbit"
        }
    }

    var disconnectPath: String {
        switch self {
        case .appleWatch: "/connections/apple-health/disconnect"
        case .fitbit: "/connections/google-health/disconnect"
        }
    }
}
