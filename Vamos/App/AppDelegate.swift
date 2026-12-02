import AppKit

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: StateStore?
    private var browser: Browser?
    private var runtime: TabRuntime?
    private var favicons: FaviconStore?
    private var windowController: MainWindowController?
    private var settings: SettingsWindowController?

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

        // 状態ファイルからウィンドウとサイドバーを描いてから、選択中のタブの WebView を作る（11.1）
        let store = StateStore(directory: StateStore.defaultDirectory())
        let loaded = store.load()
        let browser = Browser(state: loaded.state)
        let runtime = TabRuntime(browser: browser, directory: store.directory)
        let favicons = FaviconStore(directory: store.directory)
        let windowController = MainWindowController(browser: browser, runtime: runtime, favicons: favicons)
        runtime.onPageFinish = { [weak favicons] in favicons?.pageDidFinish($0) }
        runtime.onFullscreenChange = { [weak windowController] in windowController?.pageFullscreenChanged($0, $1) }
        runtime.onNavigationStateChange = { [weak windowController] in windowController?.navigationStateChanged($0) }
        favicons.onUpdate = { [weak windowController] in windowController?.render() }

        browser.persist = { [weak store] in store?.scheduleSave($0) }
        browser.onEvent = { [weak self, weak runtime, weak windowController] event in
            switch event {
            case .changed:
                windowController?.render()
                self?.settings?.model.refresh()
            case .preload(let id): runtime?.preload(id)
            case .load(let id, let url): runtime?.load(url, in: id)
            case .discard(let ids, let remove): runtime?.discard(ids, removeSavedState: remove)
            case .removeDataStore(let id): runtime?.removeDataStore(id)
            }
        }
        // 前回消せなかったデータストアを、起動直後にやり直す（9.2）
        browser.state.pendingStoreRemovals.forEach(runtime.removeDataStore)

        self.store = store
        self.browser = browser
        self.runtime = runtime
        self.favicons = favicons
        self.windowController = windowController
        windowController.showWindow(nil)
        NSApp.activate()

        if let notice = loaded.notice, let window = windowController.window {
            let alert = NSAlert()
            alert.messageText = notice
            alert.beginSheetModal(for: window)
        }

        // スリープ前に同期で書き切る（13 章）
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveEverything() }
        }
    }

    /// 終了時に同期で書き切る（13 章）
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        saveEverything()
        return .terminateNow
    }

    private func saveEverything() {
        runtime?.saveAllInteractionStates()
        if let browser { store?.saveNow(browser.state) }
    }

    /// ⌘, とコマンドバーの「設定…」（10.4）
    @objc func showSettings(_ sender: Any?) {
        guard let browser, let runtime, let store else { return }
        if settings == nil {
            settings = SettingsWindowController(model: SettingsModel(browser: browser, runtime: runtime, dataDirectory: store.directory))
        }
        settings?.model.refresh()
        settings?.showWindow(nil)
    }

    /// Dock のアイコンで、隠したウィンドウを再び出す（10.1）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windowController?.showWindow(nil) }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
