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
    /// 開いているウィンドウ（9.16、9.17）
    private(set) var windows: WindowManager?
    private var settings: SettingsWindowController?
    private var extensionsManager: ExtensionsManagerWindowController?
    private var archiveTask: Task<Void, Never>?
    /// 起動のあとの、通知を許可したタブの先読み（9.4）
    private var notificationPreload: Task<Void, Never>?
    /// 外部リンクの振り分けの中身（oEmbed・カレンダー）を取りに行くもの
    private var routingContent: RoutingContentFetcher?
    /// Web エンジンの更新の見張り（11.2）
    private var webKitWatcher: WebKitUpdateWatcher?
    /// Web エンジンの更新の確認を、ウィンドウが前に出るまで待っているときの見張り
    private var webKitPromptObserver: NSObjectProtocol?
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

        // 起動したときの言語の選び方を覚える（設定で変えたら「今すぐ再起動」を出す）
        _ = L10n.choiceAtLaunch
        NSApp.mainMenu = MainMenu.make()

        // 同じ保存場所を使う Vamos がほかに動いていたら（開発版と配布版など）、書き合って変更を失わないよう、こちらは開かない
        let directory = StateStore.defaultDirectory()
        let wait = Self.lockWait(arguments: ProcessInfo.processInfo.arguments)
        if wait == .zero {
            start(lock: InstanceLock(directory: directory), directory: directory)
        } else {
            // Web エンジンの更新で自分が起動し直した（`-VamosRelaunch`）：前の Vamos が書き切って終わり、鍵が外れるのを待つ。
            // 前の Vamos は、こちらの起動が済んだと知ってから終わるので、待つ間もメインスレッドを止めない（止めると起動が済まず、互いに待つ）
            Task {
                let lock = await InstanceLock.acquireWaiting(directory: directory, waiting: wait)
                start(lock: lock, directory: directory)
            }
        }
    }

    /// 起動し直した新しい Vamos が、前の Vamos の鍵が外れるのを待つ長さ。ふつうの起動では待たない
    static func lockWait(arguments: [String]) -> Duration {
        // 前の Vamos は書き切ってから終わる。多くのタブや遅いディスクでも諦めないよう、長めに待つ（待つ間は何も読まない・書かない）
        arguments.contains(relaunchArgument) ? .seconds(120) : .zero
    }

    private func start(lock: InstanceLock?, directory: URL) {
        guard let lock else {
            let alert = NSAlert()
            alert.messageText = String(localized: "Vamos はすでに起動しています")
            alert.informativeText = String(localized: "同じデータを 2 つの Vamos で同時に開くと、片方の変更が失われます。先に起動した Vamos を使ってください。")
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        instanceLock = lock

        // 新しい版の Vamos が書いた状態：読まず、何も書かずに知らせて終わる（13 章）。空の状態で始めると、
        // タブの記録やパスキーの持ち主を書き換えてしまう
        if StateStore.newerVersion(in: directory) != nil {
            let alert = NSAlert()
            alert.messageText = String(localized: "新しい版の Vamos のデータです")
            alert.informativeText = StateStore.newerNotice
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        let session = AppSession(directory: directory)
        // passwords.json を失っても、キーチェーンの項目から記録を戻す（13 章）。UI テストでは利用者の項目を読まない。
        // 戻した記録の持ち主が今のどのプロファイルにも当たらなければ、この起動のうちに先頭のプロファイルで見えるよう付け替え直す
        if !StateStore.isUITest {
            let passwords = session.runtime.passwords.store
            if passwords.recoverFromKeychain(fallbackProfileID: session.browser.state.profiles[0].id) > 0 {
                passwords.adoptOrphans(profiles: session.browser.state.profiles.map(\.id))
            }
        }
        let store = session.store, browser = session.browser, runtime = session.runtime, history = session.history
        let favicons = FaviconStore(directory: store.directory)
        session.favicons = favicons
        // 60 日開いていないサイトのアイコンを消す（サイドバー・アーカイブに出ているものは残す。7.4）
        if session.newerVersion == nil { favicons.pruneUnused(keeping: browser.state.iconFileNames) }
        let windows = WindowManager(session: session, favicons: favicons)
        windows.onChanged = { [weak self] in
            self?.settings?.model.refresh()
            self?.refreshExtensionsManager()
        }
        windows.onExtensionsChanged = { [weak self] in self?.refreshExtensionsManager() }
        // 拡張機能（F-27）：入れたものを読み、プロファイルごとに動かす。UI テストでは読まない
        session.extensions.promptWindow = { [weak windows] in NSApp.keyWindow ?? windows?.frontNormalController?.window }
        if !StateStore.isUITest { Task { await session.extensions.start() } }
        // 外部リンクの振り分け（9.15）：動画の題名・チャンネルと会議の予定を手がかりにし、決めかねたら Apple Intelligence に聞く。何も知らせない
        let router = session.routing.router
        let fetcher = RoutingContentFetcher(calendarEnabled: { [weak router] in router?.calendarEnabled ?? false })
        session.routing.contentSource = { [weak fetcher] url, date in await fetcher?.content(for: url, at: date) }
        routingContent = fetcher
        if AppleIntelligenceAdvisor.isAvailable { session.routing.advisor = AppleIntelligenceAdvisor() }
        // パスワードの候補の「パスワードを管理…」（9.7）
        runtime.passwords.onManage = { [weak self] in self?.showPasswords(nil) }
        // 広告ブロック（F-18）：一式が変わったときだけコンパイルする。WebKit が裏で行うので、起動は待たせない。
        // リストの取り直しは起動の少しあとに裏で始め、1 日に 1 回まで（9.10）
        runtime.blocker.isEnabled = session.browser.state.settings.contentBlocker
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
        self.windows = windows
        // ピン留めとお気に入りで、まだアイコンのないものを先に取っておく
        prefetchIcons()
        // 自動アーカイブの判定は、起動時と 10 分ごと（9.5）
        archiveTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.archiveStaleTabs()
                try? await Task.sleep(for: .seconds(600), tolerance: .seconds(60))
            }
        }
        // 前回のウィンドウを、それぞれの Space・選択・位置で戻す（9.16）
        // 初めての起動なら、はじめの案内を重ねる（UI テストでは出さない）。窓は透明にして出し、
        // 案内の一つ目の画面を描き終えてから見せる（空の枠が先に出て、あとから案内がかぶさるのを避ける）
        let welcomes = StateStore.isUITest ? ProcessInfo.processInfo.arguments.contains("-VamosShowWelcome") : !browser.state.settings.welcomed
        windows.restoreWindows(transparent: welcomes)
        if welcomes {
            if let controller = windows.frontNormalController {
                controller.showWelcome(atOnce: true) { [weak windows] in windows?.reveal() }
            } else {
                windows.reveal()
            }
        }
        NSApp.activate()
        // 通知を許可したサイトのお気に入りとピン留めを、表示中のタブのあとに 1 つずつ裏で読み込む（9.4、9.8）
        notificationPreload = Task { await runtime.preloadNotifyingTabs() }
        // 起動のきっかけになった URL を開く（F-19）
        if !pendingURLs.isEmpty {
            openExternal(pendingURLs, source: pendingSource)
            pendingURLs = []
            pendingSource = nil
        }

        if let notice = session.notice, let window = windows.frontNormalController?.window {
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

    /// Web エンジンのセキュリティ更新が入った：再起動すると効く。開いていたタブは元に戻る。
    /// 見えているウィンドウがなければ（スリープ明け・タイマーで見つけたとき、ウィンドウをすべて閉じているとき）、アプリ全体を止める
    /// `runModal` は使わず、ウィンドウが前に出たときにそのシートとして出す
    private func askRestartForWebKitUpdate() {
        guard let window = windows?.frontController?.window, window.isVisible else {
            guard webKitPromptObserver == nil else { return }
            webKitPromptObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil,
                                                                          queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let window = self.windows?.frontController?.window, window.isVisible else { return }
                    if let observer = self.webKitPromptObserver { NotificationCenter.default.removeObserver(observer) }
                    self.webKitPromptObserver = nil
                    self.askRestartForWebKitUpdate()
                }
            }
            return
        }
        let alert = NSAlert()
        alert.messageText = String(localized: "Web エンジンの更新が入りました")
        alert.informativeText = String(localized: "macOS のアップデートで、ページを表示するエンジン（WebKit）が新しくなりました。セキュリティの修正を効かせるため、Vamos を再起動してください。開いているタブは元に戻りますが、プライベートウィンドウは閉じて元に戻りません。")
        alert.addButton(withTitle: String(localized: "今すぐ再起動"))
        alert.addButton(withTitle: String(localized: "あとで"))
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.relaunch()
        }
        alert.beginSheetModal(for: window, completionHandler: handle)
    }

    /// 起動し直した新しい Vamos に渡す印（保存場所の鍵が外れるのを待たせる）
    static let relaunchArgument = "-VamosRelaunch"

    /// 書き切ってから新しく起動し直す。新しい方は起動を済ませてから、こちらが終わって鍵が外れるまで（120 秒まで）待つ。
    /// こちらは新しい方の起動が済んだら終わる（鍵はプロセスが終わったときに外れ、それまで新しい方は状態を読まない）
    func relaunch() {
        session?.saveEverything()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [Self.relaunchArgument]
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
            MainActor.assumeIsolated {
                self?.windows?.recordFrames()
                self?.session?.saveEverything()
            }
        }
    }

    /// 終了時に同期で書き切る（13 章）
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 終わる途中でウィンドウが閉じても、一覧から外さない（次の起動で戻す）
        windows?.recordFrames()
        windows?.isTerminating = true
        session?.saveEverything()
        return .terminateNow
    }

    /// ⌘, とコマンドバーの「設定…」（10.4）
    @objc func showSettings(_ sender: Any?) {
        guard let browser, let runtime, let store else { return }
        if settings == nil {
            let model = SettingsModel(browser: browser, runtime: runtime, history: history, dataDirectory: store.directory, router: session?.routing.router)
            // 言語を変えたときの「今すぐ再起動」は、Web エンジンの更新と同じ道で起動し直す
            model.relaunch = { [weak self] in self?.relaunch() }
            settings = SettingsWindowController(model: model)
        }
        settings?.model.refresh()
        settings?.showWindow(nil)
    }

    /// 管理の画面を出しているときだけ描き直す（閉じているときに毎回アイコンを作らない）
    private func refreshExtensionsManager() {
        guard let manager = extensionsManager, manager.window?.isVisible == true else { return }
        manager.model.refresh()
    }

    /// 「拡張機能を管理…」（拡張機能の設計書 3.3）。今のタブのプロファイルで開く
    @objc func showExtensions(_ sender: Any?) {
        guard let session, let browser else { return }
        let profileID = windows?.frontNormalController?.extensionProfileID ?? browser.state.profiles[0].id
        if extensionsManager == nil {
            extensionsManager = ExtensionsManagerWindowController(model: ExtensionsManagerModel(service: session.extensions, browser: browser, profileID: profileID))
        } else if extensionsManager?.window?.isVisible != true {
            extensionsManager?.model.profileID = profileID
        }
        extensionsManager?.model.refresh()
        extensionsManager?.showWindow(nil)
        NSApp.activate()
    }

    /// 「パスワードを管理…」（9.7）。設定のパスワードのタブを、今のタブのプロファイルで開く
    @objc func showPasswords(_ sender: Any?) {
        showSettings(sender)
        guard let model = settings?.model else { return }
        if let id = windows?.frontNormalController?.model.selectedTabID, let profileID = browser?.state.profileID(ofTab: id) {
            model.selectedProfileID = profileID
        }
        model.tab = .passwords
    }

    /// 「はじめの案内を表示」（メニューと設定から）
    @objc func showWelcome(_ sender: Any?) {
        guard let controller = windows?.frontNormalController ?? windows?.newWindow() else { return }
        controller.showWindow(nil)
        NSApp.activate()
        controller.showWelcome()
    }

    /// ⌘N（9.16）
    @objc func newWindow(_ sender: Any?) {
        windows?.newWindow()
        NSApp.activate()
    }

    /// ⌘⇧N（9.17）
    @objc func newPrivateWindow(_ sender: Any?) {
        windows?.newPrivateWindow()
        NSApp.activate()
    }

    @objc func importFromArc(_ sender: Any?) {
        locateArc { [weak self] source in
            guard let self, let source else { return }
            Task { await self.confirmArcImport(source) }
        }
    }

    /// Arc の置き場。読み取り専用の権限で読めれば、フォルダを選ばせない。読めなければ選んでもらう（キャンセルなら nil）
    func locateArc(_ completion: @escaping @MainActor (ArcSource?) -> Void) {
        if let arc = Self.arcDirectory, FileManager.default.isReadableFile(atPath: arc.appending(path: "StorableSidebar.json").path(percentEncoded: false)) {
            return completion(ArcSource(arc))
        }
        let panel = NSOpenPanel()
        panel.message = String(localized: "Arc のフォルダ（Arc）を選んでください。プロファイルの名前と履歴も読めます")
        panel.prompt = String(localized: "選ぶ")
        // フォルダを選ぶと、中の StorableSidebar.json・Local State・履歴を読める。ファイルだけでも取り込める
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.folder, .json]
        panel.allowsMultipleSelection = false
        // サンドボックスの中でも、利用者の本当のホームから Arc の置き場を開く
        if let home = getpwuid(getuid())?.pointee.pw_dir {
            let support = URL(fileURLWithPath: String(cString: home)).appending(path: "Library/Application Support", directoryHint: .isDirectory)
            panel.directoryURL = support
            panel.nameFieldStringValue = "Arc"
        }
        let window = windows?.frontNormalController?.window
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            completion(response == .OK ? panel.url.map(ArcSource.init) : nil)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// 利用者の本当のホームの `Library/Application Support/Arc`（サンドボックスの中でもコンテナではなく本物のホームを指す）
    nonisolated static var arcDirectory: URL? {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return nil }
        return URL(fileURLWithPath: String(cString: home)).appending(path: "Library/Application Support/Arc", directoryHint: .isDirectory)
    }

    /// 選んだ場所から読むファイル。フォルダなら中の 3 種類、JSON ならそれだけ
    struct ArcSource: Sendable {
        var sidebar: URL
        /// `User Data`（Local State と各プロファイルの History）。JSON だけを選んだときは nil
        var userData: URL?

        init(_ url: URL) {
            if url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                sidebar = url.appending(path: "StorableSidebar.json")
                userData = url.appending(path: "User Data", directoryHint: .isDirectory)
            } else {
                sidebar = url
                userData = nil
            }
        }

        func history(_ directory: String) -> URL? { userData?.appending(path: directory).appending(path: "History") }
    }

    /// メニュー・設定からの取り込み：何を取り込むかを選んで確かめ、終わったら取り込んだものを知らせる
    private func confirmArcImport(_ source: ArcSource) async {
        guard let browser, let store else { return }
        let alert = NSAlert()
        let plan: ArcImportFlow.Plan
        switch await ArcImportFlow.load(source) {
        case .failure(let failure):
            alert.alertStyle = .warning
            alert.messageText = String(localized: "取り込めませんでした")
            alert.informativeText = failure.message
            present(alert) { _ in }
            return
        case .success(let loaded): plan = loaded
        }
        var choice = ArcImportFlow.defaultChoice(plan, browser: browser)
        let result = plan.result
        let skipped = result.spaces.count - choice.spaces.count
        alert.messageText = String(localized: "Arc から取り込みますか？")
        var lines = [String(localized: "Space \(result.spaces.count - skipped) 個、ピン留め \(result.pinnedCount) 件（フォルダ \(result.folderCount) 個）")]
        if !result.customProfiles.isEmpty {
            lines.append(String(localized: "プロファイル：\(L10n.list(result.customProfiles.map(result.displayName)))"))
        }
        if skipped > 0 { lines.append(String(localized: "前に取り込んだ Space \(skipped) 個は飛ばします。")) }
        lines.append("")
        lines.append(String(localized: "いまの Space と項目は残したまま、後ろに追加します。"))
        alert.informativeText = lines.joined(separator: "\n")
        // いっしょに取り込むもの
        let today = NSButton(checkboxWithTitle: String(localized: "今日のタブ（\(result.todayCount) 件）"), target: nil, action: nil)
        today.state = choice.today ? .on : .off
        today.isEnabled = result.todayCount > 0
        let favorites = NSButton(checkboxWithTitle: String(localized: "お気に入り（\(result.favoriteCount) 件）"), target: nil, action: nil)
        favorites.state = choice.favorites ? .on : .off
        favorites.isEnabled = result.favoriteCount > 0
        let historyBox = NSButton(checkboxWithTitle: plan.hasHistory ? String(localized: "履歴（\(plan.historyCount) 件）")
                                  : String(localized: "履歴（ファイルだけを選んだため読めません）"), target: nil, action: nil)
        historyBox.state = choice.history ? .on : .off
        historyBox.isEnabled = plan.hasHistory && plan.historyCount > 0
        let stack = NSStackView(views: [today, favorites, historyBox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: stack.fittingSize.height)
        alert.accessoryView = stack
        alert.addButton(withTitle: String(localized: "取り込む"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        present(alert) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            choice.today = today.state == .on
            choice.favorites = favorites.state == .on
            choice.history = historyBox.state == .on
            ArcImportFlow.apply(plan, choice, browser: browser, history: self.history, directory: store.directory)
            self.prefetchIcons()
        }
    }

    // MARK: はじめの案内からの取り込み（10.5）

    /// 案内で読んだもの（選んで「取り込む」を押すまで持っておく）
    private var welcomeArcPlan: ArcImportFlow.Plan?

    /// 案内の「Arc から取り込む…」：読んで、選ぶ画面に渡す
    func welcomeArcPreview(_ view: WelcomeView) {
        guard let browser else { return }
        locateArc { [weak self, weak view] source in
            guard let source else { view?.showArcError(nil); return }
            Task {
                switch await ArcImportFlow.load(source) {
                case .failure(let failure): view?.showArcError(failure.message)
                case .success(let plan):
                    self?.welcomeArcPlan = plan
                    view?.showArcPreview(plan, choice: ArcImportFlow.defaultChoice(plan, browser: browser), browser: browser)
                }
            }
        }
    }

    /// 案内で選んだものを取り込み、次の画面へ進める
    func welcomeArcImport(_ choice: ArcImportFlow.Choice, view: WelcomeView) {
        guard let browser, let store, let plan = welcomeArcPlan else { return }
        ArcImportFlow.apply(plan, choice, browser: browser, history: history, directory: store.directory)
        welcomeArcPlan = nil
        prefetchIcons()
        view.showArcDone()
    }

    // MARK: Chrome からの取り込み（9.12）

    /// 利用者の本当のホームの `Library/Application Support/Google/Chrome`
    nonisolated static var chromeDirectory: URL? {
        arcDirectory?.deletingLastPathComponent().appending(path: "Google/Chrome", directoryHint: .isDirectory)
    }

    @objc func importFromChrome(_ sender: Any?) {
        guard let browser else { return }
        // Chrome の置き場は読み取り専用の権限で読める。読めればフォルダを選ばせず、すぐ確認を出す
        if let chrome = Self.chromeDirectory, FileManager.default.isReadableFile(atPath: chrome.appending(path: "Local State").path(percentEncoded: false)) {
            Task { await confirmChromeImport(chrome, browser: browser) }
            return
        }
        let panel = NSOpenPanel()
        panel.message = String(localized: "Chrome のフォルダ（Google の中の Chrome）を選んでください")
        panel.prompt = String(localized: "選ぶ")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = Self.chromeDirectory?.deletingLastPathComponent()
        let window = windows?.frontNormalController?.window
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { await self?.confirmChromeImport(url, browser: browser) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Chrome のフォルダから、プロファイルごとの `Bookmarks`・`Preferences` と履歴を読む（裏で）
    nonisolated static func readChrome(_ folder: URL, since: Date) -> (ChromeImport.Result, [String: [HistoryEntry]]) {
        let localState = ChromeImport.read(folder.appending(path: "Local State"))
        var directories = Set(ArcImport.profileNames(localState ?? Data()).keys)
        directories.insert("Default")
        var files: [String: (bookmarks: Data?, preferences: Data?)] = [:]
        for directory in directories where !directory.contains("/") && !directory.hasPrefix(".") {
            let base = folder.appending(path: directory, directoryHint: .isDirectory)
            let bookmarks = ChromeImport.read(base.appending(path: "Bookmarks"))
            let preferences = ChromeImport.read(base.appending(path: "Preferences"))
            if bookmarks != nil || preferences != nil { files[directory] = (bookmarks, preferences) }
        }
        let result = ChromeImport.parse(localState: localState, files: files)
        var histories: [String: [HistoryEntry]] = [:]
        for profile in result.profiles {
            let file = folder.appending(path: profile.directory).appending(path: "History")
            if FileManager.default.fileExists(atPath: file.path(percentEncoded: false)) { histories[profile.directory] = ArcHistory.read(file, since: since) }
        }
        return (result, histories)
    }

    private func confirmChromeImport(_ folder: URL, browser: Browser) async {
        let since = Date().addingTimeInterval(-HistoryStore.retention)
        let (result, histories) = await Task.detached { Self.readChrome(folder, since: since) }.value
        let alert = NSAlert()
        let fresh = result.profiles.filter { !browser.alreadyImported($0) }
        guard !fresh.isEmpty else {
            alert.alertStyle = .warning
            alert.messageText = String(localized: "取り込めるものがありません")
            alert.informativeText = result.profiles.isEmpty
                ? String(localized: "Chrome のプロファイルが見つかりません。Chrome のフォルダを選んでください。")
                : String(localized: "Chrome のプロファイルは、すべて前に取り込んであります。")
            present(alert) { _ in }
            return
        }
        let subset = ChromeImport.Result(profiles: fresh)
        let historyCount = fresh.reduce(0) { $0 + (histories[$1.directory]?.count ?? 0) }
        alert.messageText = String(localized: "Chrome から取り込みますか？")
        alert.informativeText = [
            String(localized: "プロファイル：\(L10n.list(fresh.map(\.name)))（それぞれ Space を 1 つ作り、テーマカラーを移します）"),
            String(localized: "ブックマーク \(subset.bookmarkCount) 件（フォルダ \(subset.folderCount) 個）、サイトの拡大率 \(subset.zoomCount) 件、履歴 \(historyCount) 件"),
            "",
            String(localized: "ブックマークバーの先頭 \(ChromeImport.pinnedLimit) 件をピン留めにし、残りはフォルダ「ブックマークバー」に入れます。パスワード・サイトの許可・ログインの状態・拡張機能は移しません。"),
        ].joined(separator: "\n")
        alert.addButton(withTitle: String(localized: "取り込む"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        present(alert) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            // 確認を出している間に別の取り込みが済んだプロファイルは、履歴も足さない（2 重にしない）
            let still = fresh.filter { !browser.alreadyImported($0) }
            guard !still.isEmpty else { return }
            browser.importChrome(ChromeImport.Result(profiles: still))
            for profile in still {
                guard let entries = histories[profile.directory] else { continue }
                self.history?.merge(profileID: browser.chromeProfileID(profile), entries: entries)
            }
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

    private func present(_ alert: NSAlert, _ handler: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = windows?.frontController?.window, window.isVisible {
            alert.beginSheetModal(for: window, completionHandler: handler)
        } else {
            handler(alert.runModal())
        }
    }

    /// ほかのアプリが開いた `http`・`https` の URL（F-19）。そのサイトを使っている Space の新しいタブで開く（9.15）。
    /// ふだんは起動前に入れる GetURL の受け口（handleGetURL）が先に受けるので、ここは呼ばれない。受け口を入れる前に届いたときの予備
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

    /// 開く先のウィンドウは WindowManager.windowForExternalLinks の 1 か所で決める（プライベートには開かない）。
    /// Space は外部リンクの振り分け（9.15）が決める
    private func openExternal(_ urls: [URL], source: String? = nil) {
        guard let windows else { return }
        Task {
            await windows.openExternal(urls, source: source)
            NSApp.activate()
        }
    }

    /// Dock のアイコン：隠したウィンドウを再び出す。ウィンドウを閉じて 1 つもなければ開く（10.1、9.16）
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windows?.reopen() }
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
}
