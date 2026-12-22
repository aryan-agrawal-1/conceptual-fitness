import SwiftUI

struct AnatomeMuscleMapView: View {
    let primary: [String]
    let secondary: [String]
    @State private var sides = BodyMap.sides

    private static let primaryFill = Color(hex: 0xDB6D37)
    private static let secondaryFill = Color(hex: 0x4D8DC7)
    private static let restingFill = Color(hex: 0xDFE3E8)
    private static let outline = Color(red: 90 / 255, green: 100 / 255, blue: 115 / 255).opacity(0.28)
    private static let outlineStyle = StrokeStyle(lineWidth: 1.2, miterLimit: 4)
    private static let sideGap: CGFloat = 2

    var body: some View {
        Canvas { context, size in
            let primarySlugs = Set(primary.map(Self.normalizedMuscle))
            let secondarySlugs = Set(secondary.map(Self.normalizedMuscle))
            for (index, regions) in (sides ?? []).enumerated() {
                let transform = Self.transform(side: index, in: size)
                for region in regions {
                    let fill = primarySlugs.contains(region.slug) ? Self.primaryFill
                        : secondarySlugs.contains(region.slug) ? Self.secondaryFill : Self.restingFill
                    for outline in region.outlines {
                        let path = outline.applying(transform)
                        context.fill(path, with: .color(fill))
                        context.stroke(path, with: .color(Self.outline), style: Self.outlineStyle)
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .task {
            await BodyMap.load()
            sides = BodyMap.sides
        }
    }

    private static func transform(side: Int, in size: CGSize) -> CGAffineTransform {
        let sideWidth = size.width * 0.49
        let scale = min(sideWidth / BodyMap.sideSize.width, size.height / BodyMap.sideSize.height)
        let firstSide = (size.width - sideWidth * 2 - sideGap) / 2
        let sideOrigin = firstSide + CGFloat(side) * (sideWidth + sideGap)
        let inset = (sideWidth - BodyMap.sideSize.width * scale) / 2
        return CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: sideOrigin + inset - CGFloat(side) * BodyMap.sideSize.width * scale,
            ty: (size.height - BodyMap.sideSize.height * scale) / 2
        )
    }

    private static func normalizedMuscle(_ value: String) -> String {
        let normalized = value.lowercased().replacingOccurrences(of: "_", with: " ")
        return [
            "abdominals": "abs",
            "shoulders": "deltoids",
            "glutes": "gluteal",
            "hamstrings": "hamstring",
            "lats": "upper-back",
            "middle back": "upper-back",
            "lower back": "lower-back",
            "traps": "trapezius",
            "quads": "quadriceps",
        ][normalized] ?? normalized.replacingOccurrences(of: " ", with: "-")
    }
}

struct BodyMapRegion: Sendable {
    let slug: String
    let outlines: [Path]
}

@MainActor
enum BodyMap {
    nonisolated static let sideSize = CGSize(width: 724, height: 1024)
    private(set) static var sides: [[BodyMapRegion]]?

    static func load() async {
        guard sides == nil else { return }
        sides = await Task.detached(priority: .userInitiated) { readSides() }.value
    }

    private nonisolated static func readSides() -> [[BodyMapRegion]]? {
        guard let url = Bundle.main.url(forResource: "bodyPaths", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let figures = try? JSONDecoder().decode(BodyFigures.self, from: data)
        else { return nil }
        return [figures.male.front, figures.male.back].map { regions in
            regions.map { region in
                let outlines = (region.path ?? [:]).sorted { $0.key < $1.key }.flatMap(\.value)
                return BodyMapRegion(slug: region.slug, outlines: outlines.map { SVGPathParser.path(from: $0) })
            }
        }
    }
}

private struct BodyFigures: Decodable {
    struct Figure: Decodable {
        let front: [Region]
        let back: [Region]
    }

    struct Region: Decodable {
        let slug: String
        let path: [String: [String]]?
    }

    let male: Figure
}

struct SVGPathParser {
    private let characters: [UInt8]
    private var index = 0
    private var path = Path()
    private var current = CGPoint.zero
    private var subpathStart = CGPoint.zero

    static func path(from description: String) -> Path {
        var parser = SVGPathParser(characters: Array(description.utf8))
        parser.parse()
        return parser.path
    }

    private init(characters: [UInt8]) {
        self.characters = characters
    }

    private mutating func parse() {
        var command: UInt8 = 0
        while skipSeparators() {
            if Self.isLetter(characters[index]) {
                command = characters[index]
                index += 1
            }
            let isRelative = command >= UInt8(ascii: "a")
            switch command | 0x20 {
            case UInt8(ascii: "m"):
                current = point(isRelative)
                subpathStart = current
                path.move(to: current)
                command = isRelative ? UInt8(ascii: "l") : UInt8(ascii: "L")
            case UInt8(ascii: "l"):
                current = point(isRelative)
                path.addLine(to: current)
            case UInt8(ascii: "c"):
                let control1 = point(isRelative)
                let control2 = point(isRelative)
                current = point(isRelative)
                path.addCurve(to: current, control1: control1, control2: control2)
            case UInt8(ascii: "q"):
                let control = point(isRelative)
                current = point(isRelative)
                path.addQuadCurve(to: current, control: control)
            case UInt8(ascii: "a"):
                addArc(isRelative)
            case UInt8(ascii: "z"):
                path.closeSubpath()
                current = subpathStart
            default:
                return
            }
        }
    }

    private mutating func addArc(_ isRelative: Bool) {
        var radiusX = abs(number())
        var radiusY = abs(number())
        let rotation = number() * .pi / 180
        let isLarge = flag()
        let isClockwise = flag()
        let start = current
        let end = point(isRelative)
        current = end
        guard radiusX > 0, radiusY > 0, start != end else {
            path.addLine(to: end)
            return
        }
        let halfX = (start.x - end.x) / 2
        let halfY = (start.y - end.y) / 2
        let x = cos(rotation) * halfX + sin(rotation) * halfY
        let y = cos(rotation) * halfY - sin(rotation) * halfX
        let stretch = (x * x) / (radiusX * radiusX) + (y * y) / (radiusY * radiusY)
        if stretch > 1 {
            radiusX *= stretch.squareRoot()
            radiusY *= stretch.squareRoot()
        }
        let spread = radiusX * radiusX * y * y + radiusY * radiusY * x * x
        let factor = max(0, radiusX * radiusX * radiusY * radiusY / spread - 1).squareRoot()
            * (isLarge == isClockwise ? -1 : 1)
        let centerX = factor * radiusX * y / radiusY
        let centerY = -factor * radiusY * x / radiusX
        let startAngle = atan2((y - centerY) / radiusY, (x - centerX) / radiusX)
        var sweep = atan2((-y - centerY) / radiusY, (-x - centerX) / radiusX) - startAngle
        if isClockwise, sweep < 0 { sweep += 2 * .pi }
        if !isClockwise, sweep > 0 { sweep -= 2 * .pi }

        let toPath = CGAffineTransform(translationX: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
            .rotated(by: rotation)
            .translatedBy(x: centerX, y: centerY)
            .scaledBy(x: radiusX, y: radiusY)
        let count = max(1, Int((abs(sweep) / (.pi / 2)).rounded(.up)))
        let step = sweep / CGFloat(count)
        let handle = 4 / 3 * tan(step / 4)
        for segment in 0..<count {
            let from = startAngle + CGFloat(segment) * step
            let to = from + step
            path.addCurve(
                to: segment == count - 1 ? end : CGPoint(x: cos(to), y: sin(to)).applying(toPath),
                control1: CGPoint(x: cos(from) - handle * sin(from), y: sin(from) + handle * cos(from)).applying(toPath),
                control2: CGPoint(x: cos(to) + handle * sin(to), y: sin(to) - handle * cos(to)).applying(toPath)
            )
        }
    }

    private mutating func point(_ isRelative: Bool) -> CGPoint {
        let x = number()
        let y = number()
        return isRelative ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
    }

    private mutating func flag() -> Bool {
        guard skipSeparators() else { return false }
        defer { index += 1 }
        return characters[index] == UInt8(ascii: "1")
    }

    private mutating func number() -> CGFloat {
        guard skipSeparators() else { return 0 }
        let start = index
        var hasPoint = false
        while index < characters.count {
            let character = characters[index]
            if character == UInt8(ascii: "-") {
                guard index == start else { break }
            } else if character == UInt8(ascii: ".") {
                guard !hasPoint else { break }
                hasPoint = true
            } else if !Self.isDigit(character) {
                break
            }
            index += 1
        }
        guard index > start else {
            index = characters.count
            return 0
        }
        return CGFloat(Double(String(decoding: characters[start..<index], as: UTF8.self)) ?? 0)
    }

    private mutating func skipSeparators() -> Bool {
        while index < characters.count, characters[index] == UInt8(ascii: " ") || characters[index] == UInt8(ascii: ",") {
            index += 1
        }
        return index < characters.count
    }

    private static func isLetter(_ character: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(character | 0x20)
    }

    private static func isDigit(_ character: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(character)
    }
}
