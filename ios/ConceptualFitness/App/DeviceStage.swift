import SwiftUI

@MainActor
enum DeviceReplicas {
    private static var loading: Task<DeviceReplicaProviding?, Never>?

    @discardableResult
    static func load() -> Task<DeviceReplicaProviding?, Never> {
        if let loading { return loading }
        let task = Task {
            guard let provider = await OnDemandFramework.provider("DeviceReplicaProvider", in: "DeviceReplicas")
                    as? DeviceReplicaProviding else { return nil as DeviceReplicaProviding? }
            await provider.prepare()
            return provider
        }
        loading = task
        return task
    }
}

struct DeviceSlotKey: PreferenceKey {
    static let defaultValue: [DataSourceDevice: Anchor<CGRect>] = [:]

    static func reduce(value: inout [DataSourceDevice: Anchor<CGRect>], nextValue: () -> [DataSourceDevice: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct DeviceSlot: View {
    let device: DataSourceDevice

    var body: some View {
        Color.clear.anchorPreference(key: DeviceSlotKey.self, value: .bounds) { [device: $0] }
    }
}

extension View {
    func deviceStage() -> some View {
        overlayPreferenceValue(DeviceSlotKey.self) { anchors in
            GeometryReader { proxy in
                DeviceStageView(slots: anchors.mapValues { proxy[$0] }, size: proxy.size)
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct DeviceStageView: View {
    let slots: [DataSourceDevice: CGRect]
    let size: CGSize
    @State private var replicas: DeviceReplicaProviding?

    var body: some View {
        ZStack {
            if let stage = replicas?.stage(slots: replicaSlots, size: size) as? AnyView {
                stage
            } else {
                ForEach(Array(slots.keys)) { device in
                    if let slot = slots[device] {
                        DeviceStill(device: device, slot: slot)
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .task { replicas = await DeviceReplicas.load().value }
    }

    private var replicaSlots: [String: NSValue] {
        Dictionary(uniqueKeysWithValues: slots.map { ($0.key.rawValue, NSValue(cgRect: $0.value)) })
    }
}

private struct DeviceStill: View {
    let device: DataSourceDevice
    let slot: CGRect
    private static let heightRatio: CGFloat = 0.83

    var body: some View {
        if let still = UIImage(named: "DeviceStill-\(device.rawValue)") {
            Image(uiImage: still)
                .resizable()
                .scaledToFit()
                .frame(height: min(slot.width, slot.height) * Self.heightRatio)
                .position(x: slot.midX, y: slot.midY)
        }
    }
}

#if DEBUG
struct DeviceStillPreview: View {
    let device: DataSourceDevice
    let isWhite: Bool
    let yaw: Float
    @State private var replicas: DeviceReplicaProviding?

    static var current: DeviceStillPreview? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-DeviceStill"), arguments.indices.contains(index + 1),
              let device = DataSourceDevice(rawValue: arguments[index + 1]) else { return nil }
        let yaw = arguments.firstIndex(of: "-DeviceStillYaw").flatMap { arguments.indices.contains($0 + 1) ? Float(arguments[$0 + 1]) : nil }
        return DeviceStillPreview(device: device, isWhite: arguments.contains("-DeviceStillWhite"), yaw: yaw ?? -0.55)
    }

    var body: some View {
        ZStack {
            if let still = replicas?.still(of: device.rawValue, isWhite: isWhite, yaw: yaw) as? AnyView {
                still
            }
        }
        .task { replicas = await DeviceReplicas.load().value }
    }
}
#endif
