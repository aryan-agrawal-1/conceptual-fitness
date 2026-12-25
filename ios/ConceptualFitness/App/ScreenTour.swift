#if DEBUG
import UIKit

/// Shows each screen named after `-ShowScreens`, one page at a time in light and dark mode, and
/// waits for `scripts/verify.sh look` to photograph every page.
@MainActor
enum ScreenTour {
    static let screens = (LaunchArguments.value(after: "-ShowScreens") ?? "").split(separator: ",").map(String.init)
    static var isRunning: Bool { !screens.isEmpty }

    private static let folder = FileManager.default.temporaryDirectory
        .appending(path: LaunchArguments.value(after: "-ScreensFolder") ?? "screens")
    private static let pageLimit = 8
    private static var hasStarted = false

    static func run(show: (String) async -> Bool) async {
        guard isRunning, !hasStarted else { return }
        hasStarted = true
        UIView.setAnimationsEnabled(false)
        for screen in screens {
            guard await show(screen) else {
                await ask(for: "unknown \(screen)")
                continue
            }
            await waitUntilLoaded()
            for page in 1...pageLimit {
                for style in [UIUserInterfaceStyle.light, .dark] {
                    windows.forEach { $0.overrideUserInterfaceStyle = style }
                    await pause(300)
                    await ask(for: "photo \(screen)-\(page)-\(style == .dark ? "dark" : "light")")
                }
                guard scrollDown() else { break }
                await waitUntilLoaded()
            }
        }
        await ask(for: "done")
    }

    private static var windows: [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    }

    /// The script answers a request by deleting its file.
    private static func ask(for request: String) async {
        let file = folder.appending(path: "request")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data(request.utf8).write(to: file, options: .atomic)
        while FileManager.default.fileExists(atPath: file.path) { await pause(20) }
    }

    private static func waitUntilLoaded() async {
        var quietChecks = 0
        for _ in 0..<100 where quietChecks < 4 {
            await pause(100)
            quietChecks = await URLSession.shared.allTasks.isEmpty ? quietChecks + 1 : 0
        }
    }

    private static func scrollDown() -> Bool {
        guard let window = windows.first(where: \.isKeyWindow) else { return false }
        var view = window.hitTest(CGPoint(x: window.bounds.midX, y: window.bounds.midY), with: nil)
        while let current = view {
            if let list = current as? UIScrollView, list.contentSize.height > list.bounds.height { return scrollDown(list) }
            view = current.superview
        }
        return false
    }

    private static func scrollDown(_ list: UIScrollView) -> Bool {
        let insets = list.adjustedContentInset
        let end = list.contentSize.height + insets.bottom - list.bounds.height
        guard list.contentOffset.y < end - 1 else { return false }
        let page = list.bounds.height - insets.top - insets.bottom - 40
        list.setContentOffset(CGPoint(x: list.contentOffset.x, y: min(list.contentOffset.y + page, end)), animated: false)
        return true
    }

    private static func pause(_ milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }
}
#endif
