import AppKit

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var browser: Browser?
    private var windowController: MainWindowController?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 単体テストの実行中は、テストの宿主として起動するだけにする
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }

        NSApp.mainMenu = MainMenu.make()
        // TODO: StateStore（13 章）ができたら state.json から読む
        let browser = Browser(state: .initial())
        let windowController = MainWindowController(browser: browser)
        self.browser = browser
        self.windowController = windowController
        windowController.showWindow(nil)
        NSApp.activate()
    }

    /// Dock のアイコンで、隠したウィンドウを再び出す（10.1）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windowController?.showWindow(nil) }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
