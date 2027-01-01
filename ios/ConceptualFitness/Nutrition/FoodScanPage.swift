import SwiftUI

/// A camera that looks up any barcode it sees, and offers to read a nutrition label when one is in view.
struct FoodScanPage: View {
    let open: (FoundFood) -> Void
    /// Takes what was read from a label, and the food's name when it is known.
    let check: (NutritionLabel, String) -> Void
    let search: () -> Void
    let create: (String) -> Void
    @StateObject private var scan: FoodScan
    @StateObject private var camera = FoodCamera()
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

    private var hasCamera: Bool { camera.access == .ready }
    private var offersLabel: Bool { hasCamera && (scan.seesLabel || scan.phase != .looking) }
    private var isBusy: Bool { scan.phase == .lookingUp || scan.phase == .reading }

    var body: some View {
        content
            .navigationTitle("Scan food")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                camera.onChange = { scan.see(barcodes: $0, texts: $1, open: open) }
                await camera.prepare()
            }
            .onAppear { isVisible = true }
            .onDisappear {
                isVisible = false
                scan.pause()
            }
            .onChange(of: scan.phase) { if let status { AccessibilityNotification.Announcement(status).post() } }
            .onChange(of: scan.seesLabel) { AccessibilityNotification.Announcement("Nutrition label in view").post() }
            .sensoryFeedback(.success, trigger: scan.phase) { _, phase in phase == .lookingUp }
            .sensoryFeedback(.selection, trigger: scan.seesLabel)
            .alert("Barcode number", isPresented: $isTypingNumber) {
                TextField("Number", text: $number).keyboardType(.numberPad)
                Button("Look up") { scan.lookUp(number, open: open) }
                    .disabled(FoodScan.barcode(number) == nil)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Type the digits under the barcode.")
            }
    }

    @ViewBuilder private var content: some View {
        switch camera.access {
        case .asking, .ready:
            ZStack(alignment: .bottom) {
                Color.black.ignoresSafeArea()
                if hasCamera {
                    FoodCameraView(camera: camera, isScanning: isVisible && scenePhase == .active)
                        .ignoresSafeArea()
                        .accessibilityLabel("Camera, looking for a barcode or nutrition label")
                    card
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .padding(16)
                        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                        .shadow(color: .black.opacity(0.15), radius: 20, y: 10)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 8)
                        .animation(.smooth(duration: 0.25), value: scan.phase)
                        .animation(.smooth(duration: 0.25), value: scan.seesLabel)
                }
            }
            .ignoresSafeArea(.keyboard)
            .overlay(alignment: .top) {
                LinearGradient(colors: [.black.opacity(0.75), .black.opacity(0.6), .black.opacity(0.2), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        case .denied, .unavailable:
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if camera.access == .denied {
                        message("Camera access is off. Turn it on in iOS Settings to scan.")
                        secondary("Open iOS Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    } else {
                        message("The camera can’t scan right now.")
                    }
                    card
                }
                .padding(16)
            }
            .background { AppBackground() }
        }
    }

    // MARK: Card

    private var status: String? {
        switch scan.phase {
        case .looking: nil
        case .lookingUp: "Looking it up"
        case .reading: "Reading the label"
        case .found(let food): food.loggedName
        case .missing(let name?): "\(name) is listed, but without its amounts."
        case .missing: "That barcode isn’t listed yet."
        case .unreadable: "The amounts couldn’t be read. Move closer, keep the packet flat and avoid glare."
        case .failed(let message): message
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isBusy {
                HStack(spacing: 10) {
                    ProgressView()
                    message(status ?? "")
                }
                .frame(minHeight: 44)
                .accessibilityElement(children: .combine)
            } else {
                if let status {
                    message(status)
                } else if hasCamera {
                    message(scan.seesLabel ? "Fit the whole table in view, flat and well lit." : "Point at a barcode or nutrition label.")
                }
                actions
                if hasCamera { others } else { listedOthers }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var actions: some View {
        switch scan.phase {
        case .found(let food): primary("Open again") { open(food) }
        case .failed: primary("Try again") { scan.retry(open: open) }
        default: EmptyView()
        }
        if offersLabel {
            switch scan.phase {
            case .found, .failed: secondary("Read its label instead", action: readLabel)
            default: primary("Read nutrition label", action: readLabel)
            }
        }
    }

    /// Everything else is one tap away, so that the camera keeps the screen.
    private var others: some View {
        Menu {
            Button("Type the number", systemImage: "number", action: typeNumber)
            if !offersLabel { Button("Read a label", systemImage: "text.viewfinder", action: readLabel) }
            Button("Search foods", systemImage: "magnifyingglass", action: search)
            Button("Add it yourself", systemImage: "square.and.pencil") { create(scan.name) }
        } label: {
            secondaryLabel("Other ways to add")
        }
        .accessibilityIdentifier("scan.others")
    }

    @ViewBuilder private var listedOthers: some View {
        secondary("Type the barcode number", action: typeNumber).accessibilityIdentifier("scan.type")
        secondary("Search foods", action: search)
        secondary("Add it yourself") { create(scan.name) }
    }

    private func typeNumber() {
        number = ""
        isTypingNumber = true
    }

    private func readLabel() {
        let name = scan.name
        scan.readLabel(from: camera.photo) { check($0, name) }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.body.weight(.semibold))
            .foregroundStyle(HealthTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { PrimaryActionLabel(title: title) }.buttonStyle(.pressScale)
    }

    private func secondary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { secondaryLabel(title) }.buttonStyle(.pressScale)
    }

    private func secondaryLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(HealthTheme.ink)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .panelSurface(cornerRadius: 16)
    }
}
