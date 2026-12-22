import Foundation

@MainActor
enum OnDemandFramework {
    static func provider(_ className: String, in framework: String) async -> NSObject? {
        guard await load(framework), let type = NSClassFromString(className) as? NSObject.Type else { return nil }
        return type.init()
    }

    private nonisolated static func load(_ framework: String) async -> Bool {
        Bundle.main.privateFrameworksURL
            .flatMap { Bundle(url: $0.appending(path: "\(framework).framework")) }?.load() ?? false
    }
}

@MainActor
enum SignInServices {
    private static var loading: Task<SignInServicesProviding?, Never>?

    @discardableResult
    static func load() -> Task<SignInServicesProviding?, Never> {
        if let loading { return loading }
        let task = Task {
            await OnDemandFramework.provider("SignInServicesProvider", in: "SignInServices") as? SignInServicesProviding
        }
        loading = task
        return task
    }
}
