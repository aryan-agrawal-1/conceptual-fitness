import SwiftUI

enum SharedChartGeometry {
    static func xPosition(index: Int, count: Int, in plot: CGRect) -> CGFloat {
        guard count > 1 else { return plot.midX }
        return plot.minX + CGFloat(index) / CGFloat(count - 1) * plot.width
    }

    static func yPosition(value: Double, bounds: ClosedRange<Double>, in plot: CGRect) -> CGFloat {
        let span = max(bounds.upperBound - bounds.lowerBound, 0.0001)
        return plot.maxY - CGFloat((value - bounds.lowerBound) / span) * plot.height
    }

    static func location(
        index: Int,
        count: Int,
        value: Double,
        bounds: ClosedRange<Double>,
        in plot: CGRect
    ) -> CGPoint {
        CGPoint(
            x: xPosition(index: index, count: count, in: plot),
            y: yPosition(value: value, bounds: bounds, in: plot)
        )
    }

    static func bucketCenter(index: Int, count: Int, in plot: CGRect) -> CGFloat {
        let step = plot.width / CGFloat(max(count, 1))
        return plot.minX + CGFloat(index) * step + step / 2
    }

    static func axisIndexes(count: Int, timeframe: ScoreTimeframe) -> [Int] {
        guard timeframe == .month, count > 5 else { return Array(0..<count) }
        return (0..<5).map { Int((Double($0 * (count - 1)) / 4).rounded()) }
    }

    static func nearestIndex(to x: CGFloat, width: CGFloat, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard count > 1 else { return 0 }
        guard width > 0 else { return 0 }
        let step = width / CGFloat(count - 1)
        let index = Int((x / step).rounded())
        return min(max(index, 0), count - 1)
    }

    static func nearestBucketIndex(to x: CGFloat, width: CGFloat, count: Int) -> Int? {
        guard count > 0 else { return nil }
        guard width > 0 else { return 0 }
        let step = width / CGFloat(count)
        let index = Int((x / step).rounded(.down))
        return min(max(index, 0), count - 1)
    }
}
