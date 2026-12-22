import SwiftUI

@objc(DeviceReplicaProvider)
final class DeviceReplicaProvider: NSObject, DeviceReplicaProviding {
    func prepare() async {
        _ = await DeviceModels.prepare().value
    }

    func stage(slots: [String: NSValue], size: CGSize) -> Any {
        let frames = slots.compactMap { name, frame in
            DataSourceDevice(rawValue: name).map { ($0, frame.cgRectValue) }
        }
        return AnyView(DeviceStageView(slots: Dictionary(uniqueKeysWithValues: frames), size: size))
    }

    #if DEBUG
    func bake() async {
        await DeviceModels.bake()
    }

    func still(of device: String, isWhite: Bool, yaw: Float) -> Any {
        AnyView(DataSourceDevice(rawValue: device).map { DeviceStillView(device: $0, isWhite: isWhite, yaw: yaw) })
    }
    #endif
}
