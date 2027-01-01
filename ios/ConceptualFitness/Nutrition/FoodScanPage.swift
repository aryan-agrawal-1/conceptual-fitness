import SwiftUI

struct FoodScanPage: View {
    private enum Mode: String, CaseIterable {
        case barcode = "Barcode"
        case label = "Nutrition label"
    }

    let open: (FoundFood) -> Void
    /// Takes what was read from a label, and the food's name when it is known.
    let check: (NutritionLabel, String) -> Void
    let search: () -> Void
    let create: (String) -> Void
    @StateObject private var scan: FoodScan
    @StateObject private var camera = FoodCamera()
    @State private var mode = Mode.barcode
    @State private var name = ""
    @State private var isVisible = false
    @State private var isTypingNumber = false
    @State private var number = ""
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    init(catalogue: FoodCatalogue, open: @escaping (FoundFood) -> Void, check: @escaping (NutritionLabel, String) -> Void,
         search: @escaping () -> Void, create: @escaping (String) -> Void) {
        self.open = open
        self.check = check
        self.search = search
        self.create = create
        _scan = StateObject(wrappedValue: FoodScan { try await catalogue.product(barcode: $0) })
    }

    private var isScanning: Bool {
        guard isVisible, scenePhase == .active else { return false }
        return mode == .label || scan.phase == .looking
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Scan", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .accessibilityIdentifier("scan.mode")
            viewfinder
            ScrollView {
                panel
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .scrollBounceBehavior(.basedOnSize)
            .fixedSize(horizontal: false, vertical: camera.access == .ready)
        }
        .background { AppBackground() }
        .navigationTitle("Scan food")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            camera.onBarcode = { if mode == .barcode, scan.phase == .looking { scan.lookUp($0, open: open) } }
            await camera.prepare()
        }
        .onAppear {
            scan.reset()
            isVisible = true
        }
        .onDisappear {
            isVisible = false
            scan.reset()
        }
        .onChange(of: mode) { scan.reset() }
        .onChange(of: scan.phase) { announce() }
        .sensoryFeedback(.success, trigger: scan.phase) { _, phase in phase == .lookingUp }
        .alert("Barcode number", isPresented: $isTypingNumber) {
            TextField("Number", text: $number).keyboardType(.numberPad)
            Button("Look up") { scan.lookUp(number, open: open) }
                .disabled(FoodScan.barcode(number) == nil)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Type the digits under the barcode.")
        }
    }

    // MARK: Camera

    @ViewBuilder private var viewfinder: some View {
        switch camera.access {
        case .ready:
            FoodCameraView(camera: camera, isScanning: isScanning)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.horizontal, 16)
                .accessibilityLabel(mode == .barcode ? "Camera, looking for a barcode" : "Camera, for a picture of the label")
        case .asking:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Starting the camera")
        case .denied:
            VStack(alignment: .leading, spacing: 10) {
                Text("Camera access is off. Turn it on in iOS Settings to scan.").secondaryInk(.subheadline)
                secondary("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
            .paddedPanel(16, cornerRadius: 22)
            .padding(.horizontal, 16)
        case .unavailable:
            Text("The camera can’t scan right now.")
                .secondaryInk(.subheadline)
                .paddedPanel(16, cornerRadius: 22)
                .padding(.horizontal, 16)
        }
    }

    // MARK: Panel

    @ViewBuilder private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch scan.phase {
            case .looking where mode == .label:
                if camera.access == .ready {
                    message("Fit the whole table in the picture, flat and well lit.")
                    primary("Read label", action: readLabel)
                } else {
                    secondary("Add it yourself") { create(name) }
                }
            case .looking:
                if camera.access == .ready { message("Point the camera at the barcode.") }
                typeNumber
            case .lookingUp: progress("Looking it up")
            case .reading: progress("Reading the label")
            case .unreadable:
                message("The amounts couldn’t be read. Move closer, keep the packet flat and avoid glare.")
                primary("Try again", action: readLabel)
                secondary("Add it yourself") { create(name) }
            case .missing(let name):
                message(name.map { "\($0) is listed, but without its amounts." } ?? "That barcode isn’t listed yet.")
                primary("Scan the nutrition label") { scanLabel(name) }
                secondary("Add it yourself") { create(name ?? "") }
                AdaptiveStack(spacing: 8) {
                    secondary("Search", action: search)
                    secondary("Scan again", action: scan.reset)
                }
            case .failed(let text):
                message(text)
                primary("Try again") { scan.retry(open: open) }
                AdaptiveStack(spacing: 8) {
                    secondary("Scan the label") { scanLabel(nil) }
                    secondary("Scan again", action: scan.reset)
                }
            }
        }
    }

    private var typeNumber: some View {
        secondary("Type the number") {
            number = ""
            isTypingNumber = true
        }
        .accessibilityIdentifier("scan.type")
    }

    private func scanLabel(_ name: String?) {
        self.name = name ?? ""
        mode = .label
    }

    private func readLabel() {
        scan.readLabel(from: camera.photo) { check($0, name) }
    }

    private func announce() {
        let text: String? = switch scan.phase {
        case .looking: nil
        case .lookingUp: "Looking it up"
        case .reading: "Reading the label"
        case .unreadable: "The amounts couldn’t be read."
        case .missing(let name): name.map { "\($0) is listed, but without its amounts." } ?? "That barcode isn’t listed yet."
        case .failed(let message): message
        }
        if let text { AccessibilityNotification.Announcement(text).post() }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.body).foregroundStyle(HealthTheme.ink).padding(.horizontal, 4)
    }

    private func progress(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView()
            message(text)
        }
        .frame(minHeight: 54)
        .accessibilityElement(children: .combine)
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { PrimaryActionLabel(title: title) }.buttonStyle(.pressScale)
    }

    private func secondary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(HealthTheme.ink)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .panelSurface(cornerRadius: 16)
        }
        .buttonStyle(.pressScale)
    }
}
