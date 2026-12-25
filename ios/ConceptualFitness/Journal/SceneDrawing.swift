import SwiftUI

func sceneNoise(_ index: Int, _ salt: Double) -> Double {
    let value = sin(Double(index) * 12.9898 + salt * 78.233) * 43758.5453
    return value - value.rounded(.down)
}

extension Path {
    init(center: CGPoint, radius: CGFloat) {
        self.init(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
    }
}

extension GraphicsContext {
    func fillGlow(_ colors: [Color], center: CGPoint, radius: CGFloat) {
        fill(Path(center: center, radius: radius), with: .radialGradient(
            Gradient(colors: colors), center: center, startRadius: 0, endRadius: radius))
    }
}

extension LinearGradient {
    static func bottomFade(_ share: CGFloat) -> LinearGradient {
        LinearGradient(stops: [
            .init(color: .black, location: 0),
            .init(color: .black, location: 1 - share),
            .init(color: .clear, location: 1)
        ], startPoint: .top, endPoint: .bottom)
    }
}
