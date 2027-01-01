import AVFoundation
import OSLog
import SwiftUI
import VisionKit

/// What happens after the camera sees a barcode or takes a picture of a label.
@MainActor
final class FoodScan: ObservableObject {
    enum Phase: Equatable {
        case looking, lookingUp, reading, unreadable
        case found(FoundFood)
        /// The name is known when the product is listed without its amounts.
        case missing(name: String?)
        case failed(String)
    }

    private static let logger = Logger(subsystem: "ConceptualFitness", category: "FoodScan")
    @Published private(set) var phase = Phase.looking
    /// Stays true once a nutrition table was in view, so that the button for it does not flicker.
    @Published private(set) var seesLabel = false
    /// The last product's name, for a label that is read in its place.
    private(set) var name = ""
    private let product: @MainActor (String) async throws -> FoundFood?
    private let read: @MainActor (UIImage) async throws -> NutritionLabel?
    private var barcode = ""
    /// Barcodes that were already looked up. They are often next to the label someone is aiming at.
    private var handled: Set<String> = []
    private var work: Task<Void, Never>?

    init(product: @escaping @MainActor (String) async throws -> FoundFood?,
         read: @escaping @MainActor (UIImage) async throws -> NutritionLabel? = LabelReader.read) {
        self.product = product
        self.read = read
    }

    deinit { work?.cancel() }

    /// The digits of a barcode, or nil when there are too few or too many.
    static func barcode(_ text: String) -> String? {
        let digits = text.filter { $0.isASCII && $0.isNumber }
        return (8...14).contains(digits.count) ? digits : nil
    }

    /// Nutrition tables name protein or carbs next to energy. Ingredient lists and front-of-pack summaries do not.
    static func isLabel(_ texts: [String]) -> Bool {
        let text = texts.joined(separator: " ").lowercased()
        return text.contains(/protein|carbohydrate/) && text.contains(/\d ?k(j|cal)\b|energy|calories/)
    }

    /// Takes everything in view. A new barcode is looked up at once, and a nutrition table waits to be asked for.
    func see(barcodes: [String], texts: [String], open: @escaping (FoundFood) -> Void) {
        if !seesLabel, Self.isLabel(texts) { seesLabel = true }
        if let new = barcodes.first(where: { Self.barcode($0).map { !handled.contains($0) } ?? false }) { lookUp(new, open: open) }
    }

    func lookUp(_ code: String, open: @escaping (FoundFood) -> Void) {
        guard phase != .lookingUp, phase != .reading, let code = Self.barcode(code) else { return }
        barcode = code
        handled.insert(code)
        name = ""
        phase = .lookingUp
        work = Task { [weak self, product] in
            let next: Phase
            do {
                let food = try await product(code)
                guard !Task.isCancelled else { return }
                self?.name = food?.loggedName ?? ""
                if let food, !food.per100.isEmpty {
                    self?.phase = .found(food)
                    return open(food)
                }
                next = .missing(name: food?.loggedName)
            } catch {
                guard !Task.isCancelled else { return }
                next = .failed(Self.message(for: error))
            }
            self?.phase = next
        }
    }

    func retry(open: @escaping (FoundFood) -> Void) { lookUp(barcode, open: open) }

    func readLabel(from photo: @escaping @MainActor () async throws -> UIImage, check: @escaping (NutritionLabel) -> Void) {
        guard phase != .lookingUp, phase != .reading else { return }
        phase = .reading
        work = Task { [weak self, read] in
            var label: NutritionLabel?
            do {
                label = try await read(photo())
            } catch {
                Self.logger.error("Label reading failed; reason=\(String(describing: type(of: error)), privacy: .public)")
            }
            guard !Task.isCancelled else { return }
            if let label {
                self?.phase = .looking
                return check(label)
            }
            Self.logger.info("No nutrition table was found in the picture")
            self?.phase = .unreadable
        }
    }

    /// Stops unfinished work when the camera is left. What was already found stays for when someone comes back.
    func pause() {
        guard phase == .lookingUp || phase == .reading else { return }
        work?.cancel()
        if phase == .lookingUp { handled.remove(barcode) }
        phase = .looking
    }

    private static func message(for error: any Error) -> String {
        if (error as? URLError)?.code == .notConnectedToInternet {
            return "You’re offline. Connect to look up barcodes, or read the label instead."
        }
        if InsightsConnection.status(error) == 429 { return "That’s a lot of barcodes. Wait a minute, then try again." }
        return "That barcode couldn’t be looked up. Try again, or read the label instead."
    }
}

@MainActor
final class FoodCamera: NSObject, ObservableObject, DataScannerViewControllerDelegate {
    enum Access {
        case asking, ready, denied, unavailable
    }

    @Published private(set) var access = Access.asking
    /// Takes the barcodes and the lines of text in view.
    var onChange: ([String], [String]) -> Void = { _, _ in }
    fileprivate lazy var scanner = {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.ean13, .ean8, .upce]), .text(languages: ["en-GB"])],
            recognizesMultipleItems: true, isHighFrameRateTrackingEnabled: false, isGuidanceEnabled: false
        )
        scanner.delegate = self
        return scanner
    }()

    func prepare() async {
        guard DataScannerViewController.isSupported else { return access = .unavailable }
        guard await AVCaptureDevice.requestAccess(for: .video) else { return access = .denied }
        access = DataScannerViewController.isAvailable ? .ready : .unavailable
    }

    func photo() async throws -> UIImage { try await scanner.capturePhoto() }

    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        report(allItems)
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        report(allItems)
    }

    func dataScanner(
        _ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
    ) {
        access = .unavailable
    }

    private func report(_ items: [RecognizedItem]) {
        var barcodes: [String] = [], texts: [String] = []
        for item in items {
            switch item {
            case .barcode(let barcode): barcode.payloadStringValue.map { barcodes.append($0) }
            case .text(let text): texts.append(text.transcript)
            @unknown default: break
            }
        }
        onChange(barcodes, texts)
    }
}

struct FoodCameraView: UIViewControllerRepresentable {
    let camera: FoodCamera
    let isScanning: Bool

    func makeUIViewController(context: Context) -> DataScannerViewController { camera.scanner }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        if !isScanning {
            scanner.stopScanning()
        } else if !scanner.isScanning {
            try? scanner.startScanning()
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Void) {
        scanner.stopScanning()
    }
}
