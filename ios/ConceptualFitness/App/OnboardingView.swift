import CoreLocation
import SwiftUI
import UIKit

struct OnboardingView: View {
    @ObservedObject var authStore: AuthStore
    let session: AuthSession

    @StateObject private var locationProvider: LocationProvider
    @State private var step: OnboardingStep
    @State private var firstName: String
    @State private var lastName: String
    @State private var isLoadingProfile = true
    @State private var asksName: Bool
    @State private var isSaving = false
    @State private var errorMessage: String?

    @State private var selectedCountry = TimezoneCountry.defaultCountry
    @State private var selectedTimezone = TimezoneCountry.defaultCountry.timezones[0]
    @State private var dateOfBirth = Calendar.current.date(byAdding: .year, value: -30, to: Date()) ?? Date()
    @State private var sex: OnboardingSex?
    @State private var heightUnits: ProfileUnits = .regionDefault
    @State private var weightUnits: ProfileUnits = .regionDefault
    @State private var heightCm = 170
    @State private var heightFeet = 5
    @State private var heightInches = 7
    @State private var weightKg = 70
    @State private var weightTenths = 0
    @State private var weightPounds = 154
    @State private var device: DataSourceDevice?

    @MainActor
    init(authStore: AuthStore, session: AuthSession) {
        self.authStore = authStore
        self.session = session
        _locationProvider = StateObject(wrappedValue: LocationProvider())
        _firstName = State(initialValue: session.user.firstName ?? "")
        _lastName = State(initialValue: session.user.lastName ?? "")
        let knowsName = !(session.user.firstName ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        _step = State(initialValue: knowsName ? .location : .name)
        _asksName = State(initialValue: !knowsName)
        _device = State(initialValue: session.healthConnection.activeDevice)
    }

    var body: some View {
        ZStack {
            OnboardingSky(scene: step.scene, level: skyLevel)
                .animation(.easeInOut(duration: 0.6), value: step.scene)

            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        if isLoadingProfile {
                            ProgressView().tint(.white).frame(maxWidth: .infinity).padding(.top, 120)
                        } else {
                            OnboardingHeadline(title: step.title, subtitle: step.subtitle)
                                .padding(.top, step.headlineInset)
                            content
                                .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
                        }
                        if let errorMessage {
                            OnboardingErrorLabel(message: errorMessage)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                    .id(step)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .deviceStage()
                footer
            }
        }
        .environment(\.colorScheme, .dark)
        .animation(.snappy(duration: 0.35), value: step)
        .task {
            DeviceReplicas.load()
            await loadProfileIfNeeded()
        }
        .onChange(of: locationProvider.authorizationStatus) { _, status in
            handleLocationStatus(status)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button {
                errorMessage = nil
                step = step.previous
            } label: {
                Image(systemName: "chevron.left")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .onboardingGlass(cornerRadius: 20)
            }
            .opacity(step == firstStep ? 0 : 1)
            .disabled(step == firstStep || isSaving)
            .accessibilityLabel("Back")
            OnboardingProgressBar(position: progressPosition, total: progressSteps.count)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .name: nameStep
        case .location: locationStep
        case .manualTimezone: manualTimezoneStep
        case .birthday: birthdayStep
        case .sex: sexStep
        case .height: heightStep
        case .weight: weightStep
        case .device: deviceStep
        }
    }

    private var nameStep: some View {
        VStack(spacing: 12) {
            GlassTextField(title: "First name", text: $firstName, textContentType: .givenName, submitLabel: .next) {
                Task { await saveNameAndContinue() }
            }
            .onChange(of: firstName) { _, _ in errorMessage = nil }
            GlassTextField(title: "Last name", text: $lastName, textContentType: .familyName, submitLabel: .done)
        }
    }

    private var locationStep: some View {
        Color.clear.frame(height: 260)
    }

    private var manualTimezoneStep: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Country", selection: $selectedCountry) {
                ForEach(TimezoneCountry.all) { country in
                    Text(country.name).tag(country)
                }
            }
            .pickerStyle(.menu)
            .tint(.white)
            .onChange(of: selectedCountry) { _, country in
                selectedTimezone = country.timezones[0]
            }
            if selectedCountry.timezones.count > 1 {
                Divider().overlay(.white.opacity(0.2))
                Picker("Timezone", selection: $selectedTimezone) {
                    ForEach(selectedCountry.timezones) { timezone in
                        Text(timezone.name).tag(timezone)
                    }
                }
                .pickerStyle(.menu)
                .tint(.white)
            }
        }
        .padding(16)
        .onboardingGlass()
    }

    private var birthdayStep: some View {
        DatePicker("Date of birth", selection: $dateOfBirth, in: dateRange, displayedComponents: .date)
            .datePickerStyle(.wheel)
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .onboardingGlass(cornerRadius: 28)
    }

    private var sexStep: some View {
        VStack(spacing: 10) {
            ForEach(OnboardingSex.allCases) { option in
                let selected = sex == option
                Button {
                    sex = option
                    errorMessage = nil
                } label: {
                    HStack {
                        Text(option.title).font(.title3.weight(.semibold))
                        Spacer()
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(selected ? .white : .white.opacity(0.4))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .frame(minHeight: 64)
                    .background(.white.opacity(selected ? 0.18 : 0.07), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(selected ? 0.9 : 0.14), lineWidth: selected ? 2 : 1))
                    .contentShape(RoundedRectangle(cornerRadius: 20))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(.snappy, value: sex)
    }

    private var heightStep: some View {
        measurementStep(
            reading: heightUnits == .metric ? "\(heightCm)" : "\(heightFeet)′ \(heightInches)″",
            unit: heightUnits == .metric ? "cm" : nil,
            units: $heightUnits,
            unitTitles: (metric: "cm", imperial: "ft/in")
        ) {
            if heightUnits == .metric {
                wheel(selection: $heightCm, range: 120...230)
            } else {
                wheel(selection: $heightFeet, range: 3...8, suffix: " ft")
                wheel(selection: $heightInches, range: 0...11, suffix: " in")
            }
        }
        .onChange(of: heightUnits) { previous, _ in setHeight(centimeters(in: previous)) }
    }

    private var weightStep: some View {
        measurementStep(
            reading: weightUnits == .metric ? "\(weightKg).\(weightTenths)" : "\(weightPounds)",
            unit: weightUnits.massSymbol,
            units: $weightUnits,
            unitTitles: (metric: "kg", imperial: "lb")
        ) {
            if weightUnits == .metric {
                wheel(selection: $weightKg, range: 30...250)
                wheel(selection: $weightTenths, range: 0...9, prefix: ".")
            } else {
                wheel(selection: $weightPounds, range: 66...550)
            }
        }
        .onChange(of: weightUnits) { previous, _ in setWeight(kilograms(in: previous)) }
    }

    private func measurementStep(
        reading: String,
        unit: String?,
        units: Binding<ProfileUnits>,
        unitTitles: (metric: String, imperial: String),
        @ViewBuilder wheels: () -> some View
    ) -> some View {
        VStack(spacing: 18) {
            BigReading(value: reading, unit: unit)
            HStack(spacing: 0) { wheels() }
                .padding(.vertical, 4)
                .onboardingGlass(cornerRadius: 28)
            Picker("Unit", selection: units) {
                Text(unitTitles.metric).tag(ProfileUnits.metric)
                Text(unitTitles.imperial).tag(ProfileUnits.imperial)
            }
            .pickerStyle(.segmented)
        }
    }

    private var deviceStep: some View {
        let connected = session.healthConnection.connectedDevice
        let cards = ForEach(DataSourceDevice.allCases) { option in
            DeviceShowcaseCard(device: option, selected: device == option, connected: connected == option) {
                device = option
                errorMessage = nil
            }
        }
        return VStack(spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { cards }.fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 12) { cards }
            }
            Text("You can change this later in Profile.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.65))
        }
    }

    private func wheel(selection: Binding<Int>, range: ClosedRange<Int>, prefix: String = "", suffix: String = "") -> some View {
        Picker("", selection: selection) {
            ForEach(Array(range), id: \.self) { value in
                Text("\(prefix)\(value)\(suffix)").tag(value)
            }
        }
        .pickerStyle(.wheel)
        .labelsHidden()
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        VStack(spacing: 6) {
            Button {
                Task { await continueTapped() }
            } label: {
                if isSaving {
                    ProgressView().tint(OnboardingPalette.ink)
                } else {
                    Text(primaryActionTitle)
                }
            }
            .buttonStyle(OnboardingPrimaryButtonStyle())
            .disabled(isSaving || !canContinue || isLoadingProfile)

            if step == .device {
                Button("Not now") {
                    Task { await completeOnboarding() }
                }
                .buttonStyle(OnboardingQuietButtonStyle())
                .disabled(isSaving)
                .accessibilityHint("Finishes setup without a device. Scores stay empty until you connect one.")
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var canContinue: Bool {
        switch step {
        case .name:
            return !firstName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .sex:
            return sex != nil
        case .device:
            return device != nil
        case .location, .manualTimezone, .birthday, .height, .weight:
            return true
        }
    }

    private var firstStep: OnboardingStep {
        asksName ? .name : .location
    }

    private var progressSteps: [OnboardingStep] {
        (firstStep == .name ? [.name] : []) + [.location, .birthday, .sex, .height, .weight, .device]
    }

    private var progressPosition: Int {
        (progressSteps.firstIndex(of: step == .manualTimezone ? .location : step) ?? 0) + 1
    }

    private var primaryActionTitle: String {
        guard step == .device, let device else { return step.primaryActionTitle }
        return session.healthConnection.connectedDevice == device ? "Finish" : "Connect \(device.shortName)"
    }

    private var skyLevel: Double {
        switch step {
        case .sex: sex?.cardioCoefficient ?? 1.795
        case .height: centimeters(in: heightUnits)
        case .weight: weightUnits == .metric ? kilograms(in: .metric) : Double(weightPounds)
        default: 0
        }
    }

    private func centimeters(in units: ProfileUnits) -> Double {
        units == .metric ? Double(heightCm) : Double(heightFeet) * 30.48 + Double(heightInches) * 2.54
    }

    private func kilograms(in units: ProfileUnits) -> Double {
        units == .metric ? Double(weightKg) + Double(weightTenths) / 10 : Double(weightPounds) * 0.45359237
    }

    private var dateRange: ClosedRange<Date> {
        let calendar = Calendar.current
        let start = calendar.date(from: DateComponents(year: 1900, month: 1, day: 1)) ?? Date.distantPast
        return start...Date()
    }

    private func setHeight(_ centimetres: Double) {
        heightCm = min(230, max(120, Int(centimetres.rounded())))
        let totalInches = Int((centimetres / 2.54).rounded())
        heightFeet = min(8, max(3, totalInches / 12))
        heightInches = totalInches % 12
    }

    private func setWeight(_ kilograms: Double) {
        let tenths = Int((kilograms * 10).rounded())
        weightKg = min(250, max(30, tenths / 10))
        weightTenths = tenths % 10
        weightPounds = min(550, max(66, Int((kilograms / 0.45359237).rounded())))
    }

    @MainActor
    private func loadProfileIfNeeded() async {
        guard isLoadingProfile else { return }
        do {
            let loaded: AccountProfile = try await authStore.authenticatedRequest(path: "/profile")
            prefill(from: loaded)
        } catch {
            errorMessage = "Your profile couldn’t load. Check your connection and try again."
        }
        isLoadingProfile = false
    }

    @MainActor
    private func continueTapped() async {
        errorMessage = nil
        switch step {
        case .name: await saveNameAndContinue()
        case .location: requestLocation()
        case .manualTimezone: await saveManualTimezone()
        case .birthday: step = .sex
        case .sex: step = .height
        case .height: step = .weight
        case .weight: await saveBodyAndContinue()
        case .device: await connectDeviceAndFinish()
        }
    }

    @MainActor
    private func saveNameAndContinue() async {
        let cleanedFirst = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedLast = lastName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedFirst.isEmpty else {
            errorMessage = "Enter your first name to continue."
            return
        }
        await save(failureMessage: "Your name couldn’t save. Try again.") {
            try await authStore.updateName(firstName: cleanedFirst, lastName: cleanedLast.isEmpty ? nil : cleanedLast)
            step = .location
        }
    }

    @MainActor
    private func save(failureMessage: String, _ operation: () async throws -> Void) async {
        isSaving = true
        do {
            try await operation()
        } catch {
            errorMessage = failureMessage
        }
        isSaving = false
    }

    @MainActor
    private func requestLocation() {
        if locationProvider.authorizationStatus == .notDetermined {
            locationProvider.requestLocation()
        } else {
            handleLocationStatus(locationProvider.authorizationStatus)
        }
    }

    @MainActor
    private func handleLocationStatus(_ status: CLAuthorizationStatus) {
        guard step == .location else { return }
        switch status {
        case .authorizedAlways, .authorizedWhenInUse:
            Task { await saveAuthorizedLocation() }
        case .denied, .restricted:
            step = .manualTimezone
        case .notDetermined:
            break
        @unknown default:
            step = .manualTimezone
        }
    }

    @MainActor
    private func saveAuthorizedLocation() async {
        guard !isSaving else { return }
        await save(failureMessage: "Your location preference couldn’t save. Try again.") {
            try await updateProfile([
                "timezone": .text(TimeZone.current.identifier), "weather_enabled": .bool(true),
                "location_permission_status": .text("authorized"),
            ])
            locationProvider.requestLocation()
            step = .birthday
        }
    }

    @MainActor
    private func saveManualTimezone() async {
        await save(failureMessage: "Your timezone couldn’t save. Try again.") {
            try await updateProfile([
                "timezone": .text(selectedTimezone.identifier), "weather_enabled": .bool(false),
                "location_permission_status": .text("denied"),
            ])
            step = .birthday
        }
    }

    @MainActor
    private func saveBodyAndContinue() async {
        guard let sex else {
            step = .sex
            return
        }
        await save(failureMessage: "Your body details couldn’t save. Check your connection and try again.") {
            let _: EmptyResponse = try await authStore.authenticatedJSON(
                path: "/body-metrics",
                method: "POST",
                body: ["height_cm": centimeters(in: heightUnits), "weight_kg": kilograms(in: weightUnits)]
            )
            try await updateProfile([
                "date_of_birth": .text(ScoreDateFormatters.apiDate.string(from: dateOfBirth)),
                "sex": .text(sex.backendValue),
                "height_source_preference": .text("manual"),
                "weight_source_preference": .text("manual"),
            ])
            step = .device
        }
    }

    @MainActor
    private func connectDeviceAndFinish() async {
        guard let device else { return }
        isSaving = true
        if authStore.connectedSession?.healthConnection.connectedDevice != device {
            let message = await authStore.connect(device)
            guard message == nil, authStore.connectedSession?.healthConnection.connectedDevice == device else {
                errorMessage = message
                isSaving = false
                return
            }
        }
        isSaving = false
        await completeOnboarding()
    }

    @MainActor
    private func completeOnboarding() async {
        errorMessage = nil
        await save(failureMessage: "Setup couldn’t finish. Check your connection and try again.") {
            try await updateProfile(["onboarding_completed": .bool(true)])
            try await authStore.refreshSession()
        }
    }

    private func updateProfile(_ fields: [String: ProfileValue]) async throws {
        let _: AccountProfile = try await authStore.authenticatedJSON(path: "/profile", method: "PATCH", body: fields)
    }

    private func prefill(from profile: AccountProfile) {
        if let date = profile.dateOfBirth.flatMap(ScoreDateFormatters.apiDate.date) { dateOfBirth = date }
        if let value = profile.sex { sex = OnboardingSex(backendValue: value) }
        if let height = profile.heightCm { setHeight(height) }
        if let weight = profile.weightKg { setWeight(weight) }
    }
}

private struct BigReading: View {
    let value: String
    let unit: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(value)
                .font(.system(size: 64, weight: .bold, design: .rounded))
                .contentTransition(.numericText())
            if let unit {
                Text(unit).font(.title2.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .animation(.snappy, value: value)
        .accessibilityElement(children: .combine)
    }
}

private struct GlassTextField: View {
    let title: String
    @Binding var text: String
    let textContentType: UITextContentType
    let submitLabel: SubmitLabel
    var onSubmit: (() -> Void)?

    var body: some View {
        TextField(title, text: $text)
            .font(.title3.weight(.semibold))
            .foregroundStyle(.white)
            .textContentType(textContentType)
            .textInputAutocapitalization(.words)
            .submitLabel(submitLabel)
            .onSubmit { onSubmit?() }
            .padding(.horizontal, 20)
            .frame(minHeight: 64)
            .onboardingGlass(cornerRadius: 20)
    }
}

#Preview {
    OnboardingView(authStore: AuthStore(), session: .preview)
}
