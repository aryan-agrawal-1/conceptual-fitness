import AVFoundation
import OSLog
import SwiftUI
import VisionKit

/// What happens after the camera sees a barcode or takes a picture of a label.
@MainActor
final class FoodScan: ObservableObject {
    enum Phase: Equatable {
        case looking, lookingUp, reading, unreadable
        /// The name is known when the product is listed without its amounts.
        case missing(name: String?)
        case failed(String)
    }

    private static let logger = Logger(subsystem: "ConceptualFitness", category: "FoodScan")
    @Published private(set) var phase = Phase.looking
    private let product: @MainActor (String) async throws -> FoundFood?
    private let read: @MainActor (UIImage) async throws -> NutritionLabel?
    private var barcode = ""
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

    func lookUp(_ code: String, open: @escaping (FoundFood) -> Void) {
        guard phase != .lookingUp, let code = Self.barcode(code) else { return }
        barcode = code
        phase = .lookingUp
        work = Task { [weak self, product] in
            let next: Phase
            do {
                let food = try await product(code)
                guard !Task.isCancelled else { return }
                if let food, !food.per100.isEmpty { return open(food) }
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
        guard phase != .reading else { return }
        phase = .reading
        work = Task { [weak self, read] in
            var label: NutritionLabel?
            do {
                label = try await read(photo())
            } catch {
                Self.logger.error("Label reading failed; reason=\(String(describing: type(of: error)), privacy: .public)")
            }
            guard !Task.isCancelled else { return }
            if let label { return check(label) }
            Self.logger.info("No nutrition table was found in the picture")
            self?.phase = .unreadable
        }
    }

    func reset() {
        work?.cancel()
        phase = .looking
    }

    private static func message(for error: any Error) -> String {
        if (error as? URLError)?.code == .notConnectedToInternet {
            return "You’re offline. Connect to look up barcodes, or scan the label instead."
        }
        if InsightsConnection.status(error) == 429 { return "That’s a lot of barcodes. Wait a minute, then try again." }
        return "That barcode couldn’t be looked up. Try again, or scan the label instead."
    }
}

@MainActor
final class FoodCamera: NSObject, ObservableObject, DataScannerViewControllerDelegate {
    enum Access {
        case asking, ready, denied, unavailable
    }

    @Published private(set) var access = Access.asking
    var onBarcode: (String) -> Void = { _ in }
    fileprivate lazy var scanner = {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.ean13, .ean8, .upce])], recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false, isGuidanceEnabled: false, isHighlightingEnabled: true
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
        report(addedItems)
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        report(updatedItems)
    }

    func dataScanner(
        _ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
    ) {
        access = .unavailable
    }

    private func report(_ items: [RecognizedItem]) {
        for case .barcode(let barcode) in items {
            if let code = barcode.payloadStringValue { return onBarcode(code) }
        }
    }
}

struct FoodCameraView: UIViewControllerRepresentable {
    let camera: FoodCamera
    /// Turning this off and on again reports a barcode that is still in view once more.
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
