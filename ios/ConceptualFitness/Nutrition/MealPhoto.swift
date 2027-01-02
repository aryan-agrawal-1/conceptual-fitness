import ImageIO
import SwiftUI
import UIKit
import Vision

/// A picture of a meal, kept in memory only until it has been read.
struct MealPhoto: Sendable {
    /// Big enough to tell foods apart. Larger pictures take longer and leave less room for the answer.
    static let longestSide: CGFloat = 1024
    let image: CGImage

    /// Nil when the data is not a picture.
    init?(data: Data) {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Self.longestSide, kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        self.image = image
    }

    /// Turns the picture upright as well, because the camera saves it sideways.
    init?(_ photo: UIImage) {
        let longest = max(photo.size.width, photo.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, Self.longestSide / longest)
        let size = CGSize(width: (photo.size.width * scale).rounded(), height: (photo.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in photo.draw(in: CGRect(origin: .zero, size: size)) }
        guard let image = small.cgImage else { return nil }
        self.image = image
    }
}

/// The system camera for one picture, which is never saved to Photos.
struct MealCamera: UIViewControllerRepresentable {
    static var isAvailable: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }
    /// Takes the picture, or nil when the camera was closed without one.
    let done: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.delegate = context.coordinator
        return camera
    }

    func updateUIViewController(_ camera: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let done: (UIImage?) -> Void

        init(done: @escaping (UIImage?) -> Void) { self.done = done }

        func imagePickerController(
            _ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            done(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { done(nil) }
    }
}

struct PhotoTextSummary: Equatable, Sendable {
    let lines: [String]

    private static let pricePattern = /(?:£|\$|€)\s*\d|\b\d{1,3}p\b|\/(?:100g|kg|litre|l)\b|\b(?:clubcard|nectar|rollback|offer|save|each)\b|\b\d\s+for\s+(?:£|\$|€)?\d/

    var isShopShelf: Bool {
        let lower = lines.map { $0.lowercased() }
        let priceHits = lower.count { $0.contains(Self.pricePattern) }
        if priceHits >= 2 { return true }
        return priceHits >= 1 && lines.count >= 10
    }

    var packagingHint: String? {
        guard !isShopShelf else { return nil }
        let useful = lines.filter { line in
            let letters = line.count(where: \.isLetter)
            return letters >= 3 && line.count <= 60 && !line.lowercased().contains(Self.pricePattern)
        }
        guard !useful.isEmpty else { return nil }
        let joined = useful.prefix(8).joined(separator: ", ")
        return String(joined.prefix(160))
    }
}

enum PhotoTextReader {
    @concurrent static func read(_ image: CGImage) async -> PhotoTextSummary {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = [Locale.Language(identifier: "en-GB"), Locale.Language(identifier: "en-US")]
        request.usesLanguageCorrection = true
        guard let observations = try? await request.perform(on: image) else {
            return PhotoTextSummary(lines: [])
        }
        var seen: Set<String> = []
        var lines: [String] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.4 else { continue }
            let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                lines.append(trimmed)
                if lines.count >= 25 { break }
            }
        }
        return PhotoTextSummary(lines: lines)
    }
}
