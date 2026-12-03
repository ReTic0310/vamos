import AppKit
import UniformTypeIdentifiers

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 状態と保存の担い手。テストでは直接入れる
    var session: AppSession?
    private var store: StateStore?
    private var browser: Browser?
    private var runtime: TabRuntime?
    private var favicons: FaviconStore?
    private var history: HistoryStore?
    private var windowController: MainWindowController?
    private var settings: SettingsWindowController?
    private var archiveTask: Task<Void, Never>?
    /// 外部リンクの振り分けの中身（oEmbed・カレンダー）を取りに行くもの
    private var routingContent: RoutingContentFetcher?
    /// Web エンジンの更新の見張り（11.2）
    private var webKitWatcher: WebKitUpdateWatcher?
    /// 保存場所の鍵。終了まで持つ
    private var instanceLock: InstanceLock?
    /// 起動の途中で届いた、ほかのアプリからの URL（F-19）
    private var pendingURLs: [URL] = []
    private var pendingSource: String?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    /// ほかのアプリからの「URL を開く」は、送り元のアプリが分かるよう自分で受ける（9.15）。
    /// AppKit の受け口（`application(_:open:)`）では送り元を確かに読めないため
    func applicationWillFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleGetURL(_:withReplyEvent:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        receive(LinkSource.urls(of: event), source: LinkSource.bundleID(of: event))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 単体テストの実行中は、テストの宿主として起動するだけにする
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return }

        NSApp.mainMenu = MainMenu.make()

        // 同じ保存場所を使う Vamos がほかに動いていたら（開発版と配布版など）、書き合って変更を失わないよう、こちらは開かない
        let directory = StateStore.defaultDirectory()
        guard let lock = InstanceLock(directory: directory) else {
            let alert = NSAlert()
            alert.messageText = "Vamos はすでに起動しています"
            alert.informativeText = "同じデータを 2 つの Vamos で同時に開くと、片方の変更が失われます。先に起動した Vamos を使ってください。"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        instanceLock = lock

        let session = AppSession(directory: directory)
        // passwords.json を失っても、キーチェーンの項目から記録を戻す（13 章）。UI テストでは利用者の項目を読まない
        if !StateStore.isUITest {
            session.runtime.passwords.store.recoverFromKeychain(fallbackProfileID: session.browser.state.profiles[0].id)
        }
        let store = session.store, browser = session.browser, runtime = session.runtime, history = session.history
        let favicons = FaviconStore(directory: store.directory)
        let windowController = MainWindowController(browser: browser, runtime: runtime, favicons: favicons, history: history)
        runtime.onPageFinish = { [weak favicons] in favicons?.pageDidFinish($0) }
        runtime.onFullscreenChange = { [weak windowController] in windowController?.pageFullscreenChanged($0, $1) }
        runtime.onNavigationStateChange = { [weak windowController] in windowController?.navigationStateChanged($0) }
        runtime.onAudioChange = { [weak windowController] _ in windowController?.render() }
        // 通知を押したら、窓を前に出してそのタブを表示する（9.8）
        runtime.notifications.onActivateTab = { [weak browser, weak windowController] id in
            NSApp.activate()
            windowController?.showWindow(nil)
            browser?.selectTab(id)
        }
        // 外部リンクの振り分け（9.15）：動画の題名・チャンネルと会議の予定を手がかりにし、決めかねたら Apple Intelligence に聞く。何も知らせない
        let router = session.routing.router
        let fetcher = RoutingContentFetcher(calendarEnabled: { [weak router] in router?.calendarEnabled ?? false })
        session.routing.contentSource = { [weak fetcher] url, date in await fetcher?.content(for: url, at: date) }
        routingContent = fetcher
        if AppleIntelligenceAdvisor.isAvailable { session.routing.advisor = AppleIntelligenceAdvisor() }
        // パスワードの候補の「パスワードを管理…」（9.7）
        runtime.passwords.onManage = { [weak self] in self?.showPasswords(nil) }
        favicons.onUpdate = { [weak windowController] in windowController?.render() }
        session.onChanged = { [weak self, weak windowController] in
            windowController?.render()
            self?.settings?.model.refresh()
        }
        // 広告ブロック（F-18）：一式が変わったときだけコンパイルする。WebKit が裏で行うので、起動は待たせない。
        // リストの取り直しは起動の少しあとに裏で始め、1 日に 1 回まで（9.10）
        Task {
            await runtime.blocker.load()
            if !StateStore.isUITest { runtime.blocker.startAutoUpdate() }
        }
        // タブの自動アンロード（F-11）：メモリ逼迫と、読み込み済みが 12 を超えたとき
        runtime.startAutoUnload()

        self.session = session
        self.store = store
        self.browser = browser
        self.runtime = runtime
        self.favicons = favicons
        self.history = history
        self.windowController = windowController
        // ピン留めとお気に入りで、まだアイコンのないものを先に取っておく
        prefetchIcons()
        // 自動アーカイブの判定は、起動時と 10 分ごと（9.5）
        archiveTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.archiveStaleTabs()
                try? await Task.sleep(for: .seconds(600), tolerance: .seconds(60))
            }
        }
        windowController.showWindow(nil)
        NSApp.activate()
        // 初めての起動なら、はじめの案内を重ねる（UI テストでは出さない）
        if !browser.state.settings.welcomed, !StateStore.isUITest { windowController.showWelcome() }
        // 起動のきっかけになった URL を開く（F-19）
        if !pendingURLs.isEmpty {
            openExternal(pendingURLs, source: pendingSource)
            pendingURLs = []
            pendingSource = nil
        }

        if let notice = session.notice, let window = windowController.window {
            let alert = NSAlert()
            alert.messageText = notice
            alert.beginSheetModal(for: window)
        }

        observeSleep()
        // UI テストでは見張らない（確認の画面が操作を邪魔する）
        if !StateStore.isUITest {
            let watcher = WebKitUpdateWatcher()
            watcher.onUpdate = { [weak self] _ in self?.askRestartForWebKitUpdate() }
            watcher.start()
            webKitWatcher = watcher
        }
    }

    /// Web エンジンのセキュリティ更新が入った：再起動すると効く。開いていたタブは元に戻る
    private func askRestartForWebKitUpdate() {
        let alert = NSAlert()
        alert.messageText = "Web エンジンの更新が入りました"
        alert.informativeText = "macOS のアップデートで、ページを表示するエンジン（WebKit）が新しくなりました。セキュリティの修正を効かせるため、Vamos を再起動してください。開いているタブは元に戻ります。"
        alert.addButton(withTitle: "今すぐ再起動")
        alert.addButton(withTitle: "あとで")
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.relaunch()
        }
        if let window = windowController?.window, window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: handle)
        } else {
            handle(alert.runModal())
        }
    }

    /// 書き切ってから新しく起動し直す
    private func relaunch() {
        session?.saveEverything()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            Task { @MainActor in
                // 新しい方が立ち上がれなかったら、今のまま使い続ける
                guard error == nil else { return }
                NSApp.terminate(nil)
            }
        }
    }

    /// スリープ前に同期で書き切る（13 章）
    func observeSleep(center: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.session?.saveEverything() }
        }
    }

    /// 終了時に同期で書き切る（13 章）
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        session?.saveEverything()
        return .terminateNow
    }

    /// ⌘, とコマンドバーの「設定…」（10.4）
    @objc func showSettings(_ sender: Any?) {
        guard let browser, let runtime, let store else { return }
        if settings == nil {
            settings = SettingsWindowController(model: SettingsModel(browser: browser, runtime: runtime, history: history, dataDirectory: store.directory, router: session?.routing.router))
        }
        settings?.model.refresh()
        settings?.showWindow(nil)
    }

    /// 「パスワードを管理…」（9.7）。設定のパスワードのタブを、今のタブのプロファイルで開く
    @objc func showPasswords(_ sender: Any?) {
        showSettings(sender)
        guard let model = settings?.model else { return }
        if let id = browser?.selectedTabID, let profileID = browser?.state.profileID(ofTab: id) { model.selectedProfileID = profileID }
        model.tab = .passwords
    }

    /// 「Arc から取り込む…」（F-06、9.12）。ファイルを選ばせ、件数を見せて確かめてから追加する。
    /// 読んだファイルは控えとしてデータの置き場へ写す
    /// 「はじめの案内を表示」（メニューと設定から）
    @objc func showWelcome(_ sender: Any?) {
        windowController?.showWindow(nil)
        NSApp.activate()
        windowController?.showWelcome()
    }

    @objc func importFromArc(_ sender: Any?) {
        guard let browser, let store else { return }
        let panel = NSOpenPanel()
        panel.message = "Arc の StorableSidebar.json を選んでください"
        panel.prompt = "選ぶ"
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        // サンドボックスの中でも、利用者の本当のホームから Arc の置き場を開く
        if let home = getpwuid(getuid())?.pointee.pw_dir {
            let arc = URL(fileURLWithPath: String(cString: home)).appending(path: "Library/Application Support/Arc", directoryHint: .isDirectory)
            panel.directoryURL = arc
        }
        let window = windowController?.window
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.confirmArcImport(url, browser: browser, directory: store.directory)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    private func confirmArcImport(_ url: URL, browser: Browser, directory: URL) {
        let alert = NSAlert()
        let result: ArcImport.Result
        do {
            result = try ArcImport.parse(Data(contentsOf: url))
        } catch {
            alert.alertStyle = .warning
            alert.messageText = "取り込めませんでした"
            alert.informativeText = (error as? ArcImport.Failure) == .notSidebar
                ? "Space の一覧が見つかりません。Arc の StorableSidebar.json を選んでください。"
                : "ファイルを JSON として読めません。"
            present(alert) { _ in }
            return
        }
        alert.messageText = "Arc から取り込みますか？"
        var lines = ["Space \(result.spaces.count) 個、ピン留め \(result.pinnedCount) 件、お気に入り \(result.favoriteCount) 件"]
        if !result.customProfiles.isEmpty { lines.append("プロファイル：" + result.customProfiles.joined(separator: "、")) }
        lines.append("")
        lines.append("いまの Space と項目は残したまま、後ろに追加します。ピン留めしていないタブは取り込みません。")
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "取り込む")
        alert.addButton(withTitle: "キャンセル")
        present(alert) { response in
            guard response == .alertFirstButtonReturn else { return }
            Self.backup(url, into: directory)
            browser.importArc(result)
            self.prefetchIcons()
        }
    }

    private func archiveStaleTabs() async {
        guard let browser, let runtime else { return }
        let busy = await runtime.busyTabIDs()
        browser.archiveStaleTabs(busy: busy)
    }

    private func prefetchIcons() {
        guard let browser, let favicons else { return }
        func urls(_ nodes: [Node]) -> [URL] {
            nodes.flatMap { node -> [URL] in
                switch node {
                case .tab(let tab): [tab.savedURL ?? tab.url]
                case .folder(let folder): urls(folder.children)
                }
            }
        }
        favicons.prefetch(browser.state.profiles.flatMap { $0.favorites.map { $0.savedURL ?? $0.url } } + browser.state.spaces.flatMap { urls($0.pinned) })
    }

    private static func backup(_ url: URL, into directory: URL) {
        let folder = directory.appending(path: "Imports", directoryHint: .isDirectory)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? FileManager.default.copyItem(at: url, to: folder.appending(path: "Arc-\(stamp).json"))
    }

    private func present(_ alert: NSAlert, _ handler: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = windowController?.window, window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(alert.runModal())
        }
    }

    /// ほかのアプリが開いた `http`・`https` の URL（F-19）。そのサイトを使っている Space の新しいタブで開く（9.15）
    func application(_ application: NSApplication, open urls: [URL]) {
        // 送り元のアプリ（Slack など）。Apple Event を処理している間にしか読めない
        receive(urls, source: LinkSource.currentSender())
    }

    private func receive(_ urls: [URL], source: String?) {
        let web = urls.filter { ["http", "https"].contains($0.scheme?.lowercased() ?? "") }
        guard !web.isEmpty else { return }
        if browser == nil {
            pendingURLs += web
            pendingSource = source
        } else {
            openExternal(web, source: source)
        }
    }

    private func openExternal(_ urls: [URL], source: String? = nil) {
        guard let session else { return }
        Task { [weak self] in
            await session.routing.open(urls, source: source)
            self?.windowController?.showWindow(nil)
            NSApp.activate()
        }
    }

    /// Dock のアイコンで、隠したウィンドウを再び出す（10.1）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windowController?.showWindow(nil) }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
