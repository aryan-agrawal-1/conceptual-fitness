import SwiftUI

enum HealthMetricDomain {
    case readiness
    case sleep
    case strain
    case recovery
    case heart
    case activity
    case respiratory
    case temperature
    case energy
    case neutral
}

enum HealthStatusTone {
    case positive
    case stable
    case caution
    case risk
    case missing
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            UIColor(Color(hex: traits.userInterfaceStyle == .dark ? dark : light))
        })
    }

    // Chart colours are too pale for small text in light mode, so text darkens the same hue until it reads clearly on its own tinted pill.
    var forText: Color {
        Color(uiColor: UIColor { traits in
            let color = UIColor(self).resolvedColor(with: traits)
            return traits.userInterfaceStyle == .dark ? color : color.darkenedForText()
        })
    }
}

extension UIColor {
    static let minimumTextContrast = 4.5

    func darkenedForText() -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let pill = tintedPill()
        var shade: CGFloat = 1
        var text = self
        while text.contrast(with: pill) < Self.minimumTextContrast, shade > 0 {
            shade -= 0.02
            text = UIColor(red: red * shade, green: green * shade, blue: blue * shade, alpha: alpha)
        }
        return text
    }

    func tintedPill() -> UIColor {
        let page = UIColor(HealthTheme.page).resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        var tint = (red: CGFloat(0), green: CGFloat(0), blue: CGFloat(0), alpha: CGFloat(0))
        var base = tint
        getRed(&tint.red, green: &tint.green, blue: &tint.blue, alpha: &tint.alpha)
        page.getRed(&base.red, green: &base.green, blue: &base.blue, alpha: &base.alpha)
        func mix(_ over: CGFloat, _ under: CGFloat) -> CGFloat { 0.18 * over + 0.82 * under }
        return UIColor(
            red: mix(tint.red, base.red), green: mix(tint.green, base.green), blue: mix(tint.blue, base.blue), alpha: 1
        )
    }

    func contrast(with other: UIColor) -> Double {
        let lighter = max(luminance, other.luminance), darker = min(luminance, other.luminance)
        return (lighter + 0.05) / (darker + 0.05)
    }

    private var luminance: Double {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func linear(_ channel: CGFloat) -> Double {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }
}

enum HealthTheme {
    static let page = Color(light: 0xF5F3EE, dark: 0x0D0E11)
    static let card = Color(light: 0xFFFFFF, dark: 0x17191E)
    static let track = Color(light: 0xE9E6DF, dark: 0x24272E)
    static let raised = Color(light: 0xFFFFFF, dark: 0x3A3E47)
    static let ink = Color(light: 0x15171C, dark: 0xF2F3F5)
    static let secondaryInk = Color(light: 0x5B606B, dark: 0xA4A9B4)
    static let inverseInk = Color(light: 0xFFFFFF, dark: 0x0D0E11)
    static let whiteTextFill = Color(light: 0x1B72C0, dark: 0x2A78C4)
    static let hairline = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.08) : UIColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 0.08)
    })

    private static let green = Color(light: 0x299459, dark: 0x4CC98A)
    private static let indigo = Color(light: 0x4F5CC7, dark: 0x8E9BFF)
    private static let orange = Color(light: 0xD9661A, dark: 0xE07A2E)
    private static let teal = Color(light: 0x12878C, dark: 0x4FC8CC)
    private static let pink = Color(light: 0xD43852, dark: 0xFF6B81)
    private static let blue = Color(light: 0x1F7DD1, dark: 0x5AA9F0)
    private static let cyan = Color(light: 0x0D94C2, dark: 0x45BFE0)
    private static let copper = Color(light: 0xCC751F, dark: 0xE69A45)
    private static let ember = Color(light: 0xE06326, dark: 0xF08A4B)
    private static let slate = Color(light: 0x666E7A, dark: 0xA4A9B4)
    private static let amber = Color(light: 0xC27A12, dark: 0xF0A840)
    private static let red = Color(light: 0xC2392B, dark: 0xFF6B5E)

    static func color(for domain: HealthMetricDomain) -> Color {
        switch domain {
        case .readiness: green
        case .sleep: indigo
        case .strain: orange
        case .recovery: teal
        case .heart: pink
        case .activity: blue
        case .respiratory: cyan
        case .temperature: copper
        case .energy: ember
        case .neutral: slate
        }
    }

    static func color(for tone: HealthStatusTone) -> Color {
        switch tone {
        case .positive: green
        case .stable: teal
        case .caution: amber
        case .risk: red
        case .missing: secondaryInk
        }
    }
}
