import UIKit
import Vision

/// Reads a photo of a nutrition table on this device. The photo is never kept or sent anywhere.
enum LabelReader {
    static func read(_ photo: UIImage) async throws -> NutritionLabel? {
        guard let image = photo.cgImage else { return nil }
        return NutritionLabel(try await words(in: image, orientation: CGImagePropertyOrientation(photo.imageOrientation)))
    }

    @concurrent static func words(in image: CGImage, orientation: CGImagePropertyOrientation) async throws -> [LabelWord] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [Locale.Language(identifier: "en-GB")]
        // Correction is for sentences, and changes numbers and units.
        request.usesLanguageCorrection = false
        let isSideways = [.left, .right, .leftMirrored, .rightMirrored].contains(orientation)
        let size = CGSize(width: isSideways ? image.height : image.width, height: isSideways ? image.width : image.height)
        let words = try await request.perform(on: image, orientation: orientation).flatMap { line -> [PhotoWord] in
            guard let text = line.topCandidates(1).first else { return [] }
            return text.string.split(separator: " ").compactMap { word in
                text.boundingBox(for: word.startIndex..<word.endIndex).map { PhotoWord(String(word), $0, in: size) }
            }
        }
        let tilt = PhotoWord.tilt(of: words)
        return words.map { $0.levelled(by: tilt) }
    }

    private struct PhotoWord {
        let text: String
        let center: CGPoint
        let size: CGSize
        let angle: CGFloat

        init(_ text: String, _ box: RectangleObservation, in photo: CGSize) {
            func point(_ corner: NormalizedPoint) -> CGPoint { corner.toImageCoordinates(photo, origin: .upperLeft) }
            let topLeft = point(box.topLeft), topRight = point(box.topRight)
            let bottomLeft = point(box.bottomLeft), bottomRight = point(box.bottomRight)
            self.text = text
            center = CGPoint(
                x: (topLeft.x + topRight.x + bottomLeft.x + bottomRight.x) / 4,
                y: (topLeft.y + topRight.y + bottomLeft.y + bottomRight.y) / 4
            )
            size = CGSize(
                width: hypot(topRight.x - topLeft.x, topRight.y - topLeft.y),
                height: hypot(bottomLeft.x - topLeft.x, bottomLeft.y - topLeft.y)
            )
            angle = atan2(topRight.y - topLeft.y, topRight.x - topLeft.x)
        }

        /// The angle of a typical word. Short ones say little about it.
        static func tilt(of words: [PhotoWord]) -> CGFloat {
            let angles = words.filter { $0.text.count > 3 }.map(\.angle).sorted()
            return angles.isEmpty ? 0 : angles[angles.count / 2]
        }

        func levelled(by tilt: CGFloat) -> LabelWord {
            let level = center.applying(CGAffineTransform(rotationAngle: -tilt))
            return LabelWord(text: text, box: CGRect(
                x: level.x - size.width / 2, y: level.y - size.height / 2, width: size.width, height: size.height
            ))
        }
    }
}

private extension CGImagePropertyOrientation {
    init(_ orientation: UIImage.Orientation) {
        self = switch orientation {
        case .up: .up
        case .down: .down
        case .left: .left
        case .right: .right
        case .upMirrored: .upMirrored
        case .downMirrored: .downMirrored
        case .leftMirrored: .leftMirrored
        case .rightMirrored: .rightMirrored
        @unknown default: .up
        }
    }
}
