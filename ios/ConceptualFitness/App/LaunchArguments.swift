#if DEBUG
import Foundation

enum LaunchArguments {
    static func contains(_ name: String) -> Bool {
        ProcessInfo.processInfo.arguments.contains(name)
    }

    static func value(after name: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}
#endif
