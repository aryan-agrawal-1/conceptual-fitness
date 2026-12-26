import SwiftUI
import XCTest
@testable import ConceptualFitness

final class HealthThemeTests: XCTestCase {
    private let light = UITraitCollection(userInterfaceStyle: .light)
    private let dark = UITraitCollection(userInterfaceStyle: .dark)

    private let domains: [HealthMetricDomain] = [
        .readiness, .sleep, .strain, .recovery, .heart, .activity, .respiratory, .temperature, .energy, .neutral
    ]
    private let tones: [HealthStatusTone] = [.positive, .stable, .caution, .risk, .missing]
    private let systemColors: [Color] = [
        .green, .mint, .cyan, .teal, .blue, .indigo, .purple, .pink, .red, .orange
    ]

    private var textColors: [Color] {
        domains.map { HealthTheme.color(for: $0) } + tones.map { HealthTheme.color(for: $0) } + systemColors
    }

    func testColouredTextIsReadableOnItsPillInLightMode() {
        for color in textColors {
            let pill = UIColor(color).resolvedColor(with: light).tintedPill()
            let text = UIColor(color.forText).resolvedColor(with: light)
            XCTAssertGreaterThanOrEqual(text.contrast(with: pill), 4.5, "\(color)")
            XCTAssertGreaterThanOrEqual(text.contrast(with: .white), 4.5, "\(color)")
        }
    }

    func testColouredTextKeepsItsColourInDarkMode() {
        for color in textColors {
            XCTAssertEqual(
                UIColor(color.forText).resolvedColor(with: dark).contrast(with: .black),
                UIColor(color).resolvedColor(with: dark).contrast(with: .black),
                accuracy: 0.01
            )
        }
    }

    func testWhiteTextIsReadableOnFilledButtons() {
        for traits in [light, dark] {
            let fill = UIColor(HealthTheme.whiteTextFill).resolvedColor(with: traits)
            XCTAssertGreaterThanOrEqual(fill.contrast(with: .white), 4.5)
        }
    }
}
