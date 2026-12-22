import UIKit

@MainActor
@objc(DeviceReplicaProviding)
protocol DeviceReplicaProviding: NSObjectProtocol {
    func prepare() async
    func stage(slots: [String: NSValue], size: CGSize) -> Any
    #if DEBUG
    func bake() async
    func still(of device: String, isWhite: Bool, yaw: Float) -> Any
    #endif
}
