import SwiftUI

enum WeatherLabScene: String, CaseIterable, Identifiable {
    case clear
    case mostlySunny
    case partlyCloudy
    case cloudy
    case rain
    case heavyRain
    case snow
    case fog
    case storm

    var id: String { rawValue }

    struct Preset {
        let title: String
        let symbol: String
        let code: String
        let cloudCover: Double
        let precipitation: Double
        let wind: Double
    }

    var preset: Preset {
        switch self {
        case .clear:
            Preset(title: "Clear", symbol: "sun.max.fill", code: "clear", cloudCover: 0.02, precipitation: 0, wind: 3.5)
        case .mostlySunny:
            Preset(title: "Mostly sunny", symbol: "sun.min.fill", code: "mostlyClear", cloudCover: 0.22, precipitation: 0, wind: 3.5)
        case .partlyCloudy:
            Preset(title: "Partly cloudy", symbol: "cloud.sun.fill", code: "partlyCloudy", cloudCover: 0.45, precipitation: 0, wind: 3.5)
        case .cloudy:
            Preset(title: "Cloudy", symbol: "cloud.fill", code: "cloudy", cloudCover: 0.92, precipitation: 0, wind: 5)
        case .rain:
            Preset(title: "Rain", symbol: "cloud.rain.fill", code: "rain", cloudCover: 0.85, precipitation: 1.2, wind: 5)
        case .heavyRain:
            Preset(title: "Heavy rain", symbol: "cloud.heavyrain.fill", code: "heavyRain", cloudCover: 0.95, precipitation: 4.2, wind: 9)
        case .snow:
            Preset(title: "Snow", symbol: "cloud.snow.fill", code: "snow", cloudCover: 0.8, precipitation: 2.2, wind: 3.5)
        case .fog:
            Preset(title: "Fog", symbol: "cloud.fog.fill", code: "foggy", cloudCover: 0.7, precipitation: 0, wind: 2)
        case .storm:
            Preset(title: "Storm", symbol: "cloud.bolt.rain.fill", code: "thunderstorms", cloudCover: 0.95, precipitation: 3.4, wind: 9)
        }
    }
}

enum WeatherLabTime: String, CaseIterable, Identifiable {
    case sunrise
    case morning
    case midday
    case sunset
    case night

    var id: String { rawValue }

    var title: String { rawValue.capitalized }

    var hour: Double {
        switch self {
        case .sunrise: 6.2
        case .morning: 9.5
        case .midday: 13
        case .sunset: 19.75
        case .night: 23.5
        }
    }
}

struct WeatherBackgroundDebugControlsView: View {
    @State private var scene: WeatherLabScene
    @State private var time: WeatherLabTime
    @State private var heroCrop: Bool
    @State private var showsTuning = false
    @State private var cloudCover: Double
    @State private var precipitation: Double
    @State private var wind: Double
    @State private var speed = 1.8

    init() {
        let defaults = UserDefaults.standard
        let scene = defaults.string(forKey: "WeatherLabScene").flatMap(WeatherLabScene.init) ?? .partlyCloudy
        _scene = State(initialValue: scene)
        _time = State(initialValue: defaults.string(forKey: "WeatherLabTime").flatMap(WeatherLabTime.init) ?? .midday)
        _heroCrop = State(initialValue: defaults.string(forKey: "WeatherLabCrop") != "full")
        _cloudCover = State(initialValue: scene.preset.cloudCover)
        _precipitation = State(initialValue: scene.preset.precipitation)
        _wind = State(initialValue: scene.preset.wind)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            preview
                .gesture(swipe)

            controls
        }
        .background(HealthTheme.page)
        .ignoresSafeArea(edges: .top)
    }

    private var preview: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                WeatherBackgroundView(weather: weather, debugOptions: WeatherDebugOptions(animationSpeedMultiplier: speed, useWeatherDateForTime: true))
                    .frame(height: heroCrop ? 360 : proxy.size.height)
                    .clipped()
                Spacer(minLength: 0)
            }
        }
        .contentShape(Rectangle())
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 30)
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                let all = WeatherLabScene.allCases
                let index = all.firstIndex(of: scene) ?? 0
                let next = value.translation.width < 0 ? index + 1 : index - 1
                select(all[(next + all.count) % all.count])
            }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(WeatherLabScene.allCases) { item in
                            Button {
                                select(item)
                            } label: {
                                Label(item.preset.title, systemImage: item.preset.symbol)
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(item == scene ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.10), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .id(item)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .onChange(of: scene) { _, value in
                    withAnimation(.snappy) { reader.scrollTo(value, anchor: .center) }
                }
            }

            Picker("Time", selection: $time) {
                ForEach(WeatherLabTime.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)

            HStack {
                Picker("Crop", selection: $heroCrop) {
                    Text("Hero").tag(true)
                    Text("Full").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 140)
                Spacer()
                Button(showsTuning ? "Hide tuning" : "Tune") {
                    withAnimation(.snappy) { showsTuning.toggle() }
                }
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)

            if showsTuning {
                VStack(spacing: 10) {
                    slider("Cloud cover", value: $cloudCover, range: 0...1)
                    slider("Precipitation", value: $precipitation, range: 0...5)
                    slider("Wind", value: $wind, range: 0...18)
                    slider("Speed", value: $speed, range: 0...6)
                    Button("Reset to scene defaults") { select(scene) }
                        .font(.subheadline)
                }
                .padding(.horizontal, 16)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding(.horizontal, 8)
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title)
                .frame(width: 100, alignment: .leading)
            Slider(value: value, in: range)
            Text(value.wrappedValue.formatted(.number.precision(.fractionLength(1))))
                .monospacedDigit()
                .frame(width: 34, alignment: .trailing)
        }
        .font(.caption)
    }

    private func select(_ item: WeatherLabScene) {
        scene = item
        cloudCover = item.preset.cloudCover
        precipitation = item.preset.precipitation
        wind = item.preset.wind
        speed = 1.8
    }

    private var weather: WeatherData {
        scene.weather(at: time, cloudCover: cloudCover, precipitation: precipitation, wind: wind)
    }
}

extension WeatherLabScene {
    func weather(at time: WeatherLabTime, cloudCover: Double? = nil, precipitation: Double? = nil, wind: Double? = nil) -> WeatherData {
        let today = Calendar.current.startOfDay(for: Date())
        let sunrise = today.addingTimeInterval(6 * 3600)
        let sunset = today.addingTimeInterval(20 * 3600)
        let date = today.addingTimeInterval(time.hour * 3600)
        return WeatherData(
            weatherCode: preset.code,
            cloudCover: cloudCover ?? preset.cloudCover,
            precipitationIntensity: precipitation ?? preset.precipitation,
            isDay: date >= sunrise && date <= sunset,
            sunrise: sunrise,
            sunset: sunset,
            date: date,
            locationName: "Weather Lab",
            windSpeed: wind ?? preset.wind
        )
    }
}

extension WeatherData {
    static var labOverride: WeatherData? {
        #if DEBUG
        let defaults = UserDefaults.standard
        guard let scene = defaults.string(forKey: "WeatherLabScene").flatMap(WeatherLabScene.init) else { return nil }
        let time = defaults.string(forKey: "WeatherLabTime").flatMap(WeatherLabTime.init) ?? .midday
        return scene.weather(at: time)
        #else
        return nil
        #endif
    }
}

#Preview("Weather Lab") {
    WeatherBackgroundDebugControlsView()
}
