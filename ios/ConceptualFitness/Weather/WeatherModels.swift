import Foundation

struct WeatherData: Equatable {
    var weatherCode: String
    var cloudCover: Double
    var precipitationIntensity: Double
    var isDay: Bool
    var sunrise: Date?
    var sunset: Date?
    var date: Date
    var locationName: String?
    var windSpeed: Double?

    var isNearSunriseOrSunset: Bool {
        [sunrise, sunset].compactMap(\.self).contains { abs(date.timeIntervalSince($0) / 60) < 75 }
    }

    var daylightBlend: Double {
        guard let sunrise, let sunset else { return isDay ? 1 : 0 }
        let dayStart = sunrise.timeIntervalSinceReferenceDate
        let dayEnd = sunset.timeIntervalSinceReferenceDate
        let now = date.timeIntervalSinceReferenceDate
        let fade: TimeInterval = 90 * 60
        let sunriseBlend = ((now - (dayStart - fade)) / (fade * 2)).clamped(to: 0...1)
        let sunsetBlend = (1 - ((now - (dayEnd - fade)) / (fade * 2))).clamped(to: 0...1)
        return min(sunriseBlend, sunsetBlend)
    }

    static var fallback: WeatherData {
        let now = Date()
        let sunrise = Calendar.current.date(bySettingHour: 5, minute: 12, second: 0, of: now)
        let sunset = Calendar.current.date(bySettingHour: 21, minute: 8, second: 0, of: now)
        let isDay = sunrise.map { now >= $0 } == true && sunset.map { now <= $0 } == true
        return WeatherData(
            weatherCode: "partlyCloudy",
            cloudCover: 0.34,
            precipitationIntensity: 0,
            isDay: isDay,
            sunrise: sunrise,
            sunset: sunset,
            date: now,
            locationName: "Local weather",
            windSpeed: 2.8
        )
    }
}

extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
