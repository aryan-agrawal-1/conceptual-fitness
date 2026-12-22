enum DataSourceDevice: String, CaseIterable, Identifiable {
    case appleWatch = "apple_health"
    case fitbit = "google_health"

    var id: String { rawValue }

    init?(provider: String?) {
        guard let provider, let device = DataSourceDevice(rawValue: provider) else { return nil }
        self = device
    }

    var title: String {
        switch self {
        case .appleWatch: "Apple Watch"
        case .fitbit: "Fitbit / Google devices"
        }
    }

    var detail: String {
        switch self {
        case .appleWatch: "Reads from Apple Health on this iPhone."
        case .fitbit: "Sign in with the Google account you use in the Google Health app."
        }
    }

    var systemImage: String {
        switch self {
        case .appleWatch: "applewatch"
        case .fitbit: "sensor.tag.radiowaves.forward"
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
