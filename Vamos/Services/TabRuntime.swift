import AppKit
import WebKit
import os

/// タブ ID ごとの WKWebView を生成・保持・破棄する（6.4、9.4）。
/// ページからの知らせは Browser へ渡す。ほかのサービスは直接呼ばない。
@MainActor
final class TabRuntime: NSObject {
    private let browser: Browser
    private let stateDirectory: URL
    private var views: [UUID: TabView] = [:]
    private var observations: [UUID: [NSKeyValueObservation]] = [:]
    /// 音が鳴り始めた・止まったの知らせ（PageAudio。非公開のキーなので、使えるときだけ付ける）
    private var audioObservers: [UUID: KeyObserver] = [:]
    private var dataStores: [UUID: WKWebsiteDataStore] = [:]
    private let dataStoreAccess: DataStoreAccess
    /// ページのプロセスが落ちた時刻（5 分の窓の中のもの）。窓の中で 2 回目に落ちたら自動では読み込み直さない（9.4、CrashPolicy）
    private var crashes: [UUID: [Date]] = [:]
    /// テストで時刻を進めるため
    var now: () -> Date = Date.init
    private let logger = Logger(subsystem: "Vamos", category: "TabRuntime")
    /// ダウンロード（9.11）。プライベートウィンドウは自分の一覧を持つ（ふだんのウィンドウの一覧に出さない。保存先は同じ「ダウンロード」フォルダで、
    /// 保存したファイルは残す。9.17）
    let downloads: DownloadManager
    /// プライベートウィンドウのタブ（9.17）。メモリだけのデータストアを使い、タブの状態・履歴などをディスクに書かない
    let isPrivate: Bool
    /// パスキー（9.6）
    let passkeys: PasskeyService
    /// パスワードの保存と自動入力（9.7）
    let passwords: PasswordService
    let notifications: NotificationService
    /// ⌃Tab の一覧に出す縮小画像（9.18）。メモリだけ。プライベートのウィンドウは自分の実行環境に別に持つ
    let thumbnails = TabThumbnails()
    /// 翻訳（F-21）
    let translator = PageTranslator()
    /// 広告ブロック（F-18）。`load()` と自動更新は起動時に AppDelegate が始める。リストは保存場所の Blocker/ に置く
    let blocker: ContentBlocker
    private var memoryPressure: DispatchSourceMemoryPressure?
    /// 読み込み済みが上限を超えている間だけ動かす（超えていなければ起こさない）
    private var unloadTimer: Timer?
    private var autoUnload = false
    private var isUnloading = false
    /// 上限の確認の間隔
    static let limitCheckInterval: TimeInterval = 60
    /// 上限の確認のタイマーが動いているか（テスト用）
    var isLimitCheckScheduled: Bool { unloadTimer != nil }
    /// リンクの行き先の札（10.2）。WebKit が強く持つので 1 つを使い回す
    private lazy var linkHover = LinkHoverHandler { [weak self] webView, href in
        self?.tabView(of: webView)?.showLink(href)
    }
    /// 拡張機能（拡張機能の設計書）。ふだんの実行環境だけ（プライベートは nil のまま。6.6）
    weak var extensions: ExtensionService?
    /// 一番上の枠でページが確定した（履歴に記録する。重みは 9.3）
    var onCommit: ((UUID, URL, Double) -> Void)?
    /// ページの題名が変わった（履歴の題名を更新する）
    var onTitleChange: ((UUID, URL, String) -> Void)?
    /// 次に確定するページの重み。コマンドバーから開いたときは先に「入力」の重みを置く
    private var pendingWeight: [UUID: Double] = [:]
    /// 一番上の枠で読み込み中の移動先のオリジン（確定前の Basic 認証が、その移動のものかを確かめる）
    private var pendingMainOrigin: [UUID: String] = [:]
    /// 枠の中や、一番上と別のオリジンから始まったダウンロードを、このセッションで許したサイト（一番上のページのオリジン。9.11）
    private var allowedDownloadSites: Set<String> = []
    /// ページが開いた窓で、まだ一度も確定していないもの（URL バーに要求先を出さない。M1）
    private var uncommittedPopups: Set<UUID> = []
    /// ブラウザが自分で始める一番上の枠の移動の印（コマンドバー・URL バーからの読み込み、サイドバー・お気に入りから開いた・復元した）。
    /// ⌘ クリックで開いたタブ・ページが開いた窓には付けない。印を付けた時刻。次の一番上の枠の移動の判定の最初に必ず使い切る（9.11）
    private var browserNavigation: [UUID: Date] = [:]
    /// 印を使い切って `.allow` にした一番上の枠の移動の印の時刻（didStartProvisionalNavigation でその移動に結ぶ）
    private var nextBrowserNavigation: [UUID: Date] = [:]
    /// ブラウザが始めた一番上の枠の移動（読み込み中のもの）と、印を付けた時刻。印から `browserNavigationTrust` 秒までは、
    /// その移動の応答のダウンロードを裏のタブでも確認なしに始める（サーバーが時間をかけて作る書き出し）。確定・失敗で外す（9.11）
    private var browserStartedNavigation: [UUID: (key: ObjectIdentifier, marked: Date)] = [:]
    /// ブラウザが始めた移動の印を信じる長さ。これより後に来た応答のダウンロードは預かる（サーバーが応答を引き延ばしても、何時間も後に黙って保存しない）
    static let browserNavigationTrust: TimeInterval = 10 * 60
    /// 枠の中の移動を始めた枠のオリジン（移る先の URL ごと）。枠の応答のダウンロードを、応答の URL ではなく枠のオリジンで比べるのに使う（9.11）
    private var frameNavigationOrigins: [UUID: [(url: URL, origin: String?)]] = [:]
    /// 1 つのタブで覚える枠の移動の数
    private static let maxFrameNavigationOrigins = 64
    /// 裏のタブで、利用者の操作なしに始まったダウンロード。捨てずに預かり、タブを表示したときに確認を出す。許可したら保存を始める（9.11）
    private var heldDownloads: [UUID: [HeldDownload]] = [:]
    /// 預かると決めて、まだ WKDownload になっていないもの（didBecome で結ぶ URL と、1 回の操作の 2 件目以降か）
    private var pendingHolds: [UUID: [(url: URL, repeated: Bool)]] = [:]
    /// 外のアプリを開く確認を出しているタブ（1 タブ 1 件まで。重ねて来た依頼は黙って捨てる。N-07）
    private var pendingExternal: Set<UUID> = []
    /// フォームの送り直しを尋ねているタブ（1 つのタブで 1 度に 1 つ）
    private var pendingResubmission: Set<UUID> = []
    /// 埋め込まれた部分からのダウンロードを、今の確認で利用者が許したタブ（次の操作の数の判定で 1 度だけ使う）
    private var confirmedFrameDownloads: Set<UUID> = []
    /// 1 つのタブで預かるダウンロードの数の上限。超えた分は断る（裏のタブが大量に始めても、確認を積み上げない）
    static let maxHeldDownloads = 3
    /// ページの `window.print()` で印刷の画面を出した時刻（続けて出させない）
    private var lastPagePrint: [UUID: Date] = [:]
    /// 本物の操作なしの window.print() を 1 度使ったタブ。2 度目からはクリック・キーの直後に限る。
    /// タブごと（閉じるまで）で、移動・確定では戻さない（ページが自分を読み込み直して、何度でも出せるようにしない）
    private var unpromptedPrintUsed: Set<UUID> = []
    /// ページが開いた窓（`createWebViewWith` で作ったもの）で、今読み込み済みのもの。開いた元を自動アンロードから守る（9.4）
    private var livePopups: Set<UUID> = []
    /// 最後に記録した URL（同じ文書の中の移動で、同じものを重ねて記録しない）
    private var lastRecorded: [UUID: String] = [:]
    /// 一番上の枠で POST を送る移動を許した（確定したら、その戻る・進むの項目を POST の項目として覚える）
    private var pendingPost: Set<UUID> = []
    /// POST の結果の、戻る・進むの項目（タブごと）。WebKit の `interactionState` は各項目の POST の本文（パスワードを含む）を
    /// そのまま持つので、これが戻る・進むの一覧に残っているあいだは、タブの状態をディスクに書かない（9.4）
    private var postItems: [UUID: [WKBackForwardListItem]] = [:]
    /// 中の枠（iframe）で POST を送ったタブ。WebKit の状態は枠ごとの POST の本文も持ち（テストで確かめた）、どの項目に入ったかは
    /// アプリから分からないので、WebView を閉じるまでタブの状態を書かない（9.4）
    private var subframePost: Set<UUID> = []
    /// POST のためにタブの状態を書かずにアンロードしたタブ。選び直したら、今の URL を GET で開き直す（フォームを送り直さない）
    private var restoreByURL: Set<UUID> = []
    /// 保存した状態（tabs/<ID>.state）から戻して、まだ一番上の枠の移動を判定していないタブ。前の版が書いた状態は POST の本文を
    /// 持つことがあり、戻すと WebKit は種類 other の POST で黙って送り直す。その POST は止めて、同じ URL を GET で開く
    private var restoredFromState: Set<UUID> = []
    /// テストだけ：Web のページとして扱う追加のスキームと、その受け口（通信せずにフォームの送信などを確かめる）。ふだんは空
    var testSchemeHandlers: [String: any WKURLSchemeHandler] = [:]
    /// 一番上の枠の読み込みが終わった（ファビコンの取得に使う）
    var onPageFinish: ((WKWebView) -> Void)?
    /// ページが全画面に入った・出た
    var onFullscreenChange: ((UUID, Bool) -> Void)?
    /// 戻る・進むができるか、読み込み中かが変わった（サイドバーの上のボタンを描き直す）
    var onNavigationStateChange: ((UUID) -> Void)?
    /// 音が鳴り始めた・止まった・消した（サイドバーの印を描き直す）
    var onAudioChange: ((UUID) -> Void)?
    /// タブの拡大率が変わった（URL バーの表示を描き直す）。`byUser` は ⌘+ などで変えたとき（一時的な表示を出す）
    var onZoomChange: ((UUID, _ byUser: Bool) -> Void)?

    /// プロファイルのデータストアの作り方と消し方（テストではメモリだけのものにする）
    struct DataStoreAccess {
        var make: @MainActor (UUID) -> WKWebsiteDataStore
        var remove: @MainActor (UUID) async throws -> Void

        static var live: DataStoreAccess {
            DataStoreAccess(
                // UI テストでは、利用者のコンテナにデータストアを増やさない（プロファイルごとに別の、メモリだけのもの）
                make: { StateStore.isUITest ? .nonPersistent() : WKWebsiteDataStore(forIdentifier: $0) },
                remove: { try await WKWebsiteDataStore.remove(forIdentifier: $0) }
            )
        }

        /// メモリだけ（単体テスト）。利用者のコンテナにデータストアを増やさない
        static var memory: DataStoreAccess {
            DataStoreAccess(make: { _ in .nonPersistent() }, remove: { _ in })
        }
    }

    /// ほかのアプリへの受け渡し（N-07）。渡す先のアプリを探す・開く（テストで差し替える）
    var appForExternalURL: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    var openExternalURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// - Parameters:
    ///   - directory: 保存場所。`tabs/<タブ ID>.state` をこの下に置く
    ///   - passwordService: パスワードを置くキーチェーンのサービス名（テストでは別の名前にする）
    ///   - removesOrphanedStates: 今の状態にないタブの記録を消すか（控えや空の状態から始めたときは消さない）
    ///   - downloadsDirectory: ダウンロードの保存先（テストでは一時フォルダにする）
    init(browser: Browser, directory: URL, dataStores: DataStoreAccess = .live, passwordService: String = PasswordStore.keychainService,
         removesOrphanedStates: Bool = true, downloadsDirectory: URL = .downloadsDirectory) {
        self.browser = browser
        self.dataStoreAccess = dataStores
        self.isPrivate = false
        self.stateDirectory = directory.appending(path: "tabs", directoryHint: .isDirectory)
        self.downloads = DownloadManager(directory: downloadsDirectory)
        self.blocker = ContentBlocker(directory: directory.appending(path: "Blocker", directoryHint: .isDirectory))
        self.passkeys = PasskeyService(browser: browser, store: PasskeyStore(file: directory.appending(path: "passkeys.json")))
        self.passwords = PasswordService(store: PasswordStore(file: directory.appending(path: "passwords.json"), service: passwordService))
        self.notifications = NotificationService(browser: browser)
        super.init()
        passwords.context = { [weak self] webView in
            guard let self, let id = self.tabID(of: webView), let profileID = self.browser.state.profileID(ofTab: id) else { return nil }
            return PasswordService.PageContext(tabID: id, profileID: profileID, displayed: self.isDisplayed(id))
        }
        connectServices()
        // 初回の起動でコンパイルを待つあいだに開いたタブにも、終わったら当てる（次の読み込みから効く）
        blocker.onReady = { [weak self] in self?.refreshBlocker(reload: false) }
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        if removesOrphanedStates { removeOrphanedStates() }
        observeScrollerStyle()
    }

    /// プライベートウィンドウのタブ（9.17）。データストアはメモリだけのものを 1 つ作り、ウィンドウを閉じたら捨てる。
    /// 広告ブロックはふだんのものを使う。ダウンロードの一覧は自分のもの（保存先は同じ）。パスワードはふだんのプロファイル（`passwordProfileID`）の保管庫から、
    /// 選んで本人確認を通したときだけ入れる（保存は尋ねない）。パスキーと通知の受け口は入れない
    init(privateFor main: TabRuntime, browser: Browser, passwordProfileID: @escaping @MainActor () -> UUID?) {
        self.browser = browser
        self.isPrivate = true
        let store = WKWebsiteDataStore.nonPersistent()
        self.dataStoreAccess = DataStoreAccess(make: { _ in store }, remove: { _ in })
        // 書かない（書く処理は isPrivate で止める）。指す先は使わない一時の場所
        self.stateDirectory = FileManager.default.temporaryDirectory.appending(path: "VamosPrivate-unused", directoryHint: .isDirectory)
        self.downloads = DownloadManager(directory: main.downloads.directory, sharing: main.downloads)
        self.blocker = main.blocker
        self.passkeys = PasskeyService(browser: browser, store: main.passkeys.store)
        self.passwords = PasswordService(store: main.passwords.store)
        // プライベートでは通知を出さない。macOS の通知センターの受け手（アプリにひとつ）もふだんのものから奪わない
        self.notifications = NotificationService(browser: browser, center: nil)
        super.init()
        passwords.isPrivate = true
        // プライベートでは 5 分の猶予を使わず、入れるたびに本人確認をする
        passwords.authenticate = { [authenticator = passwords.authenticator] reason, _ in
            await authenticator.authenticate(reason: reason, scope: nil)
        }
        passwords.context = { [weak self] webView in
            guard let self, let id = self.tabID(of: webView), let profileID = passwordProfileID() else { return nil }
            return PasswordService.PageContext(tabID: id, profileID: profileID, displayed: self.isDisplayed(id))
        }
        connectServices()
        observeScrollerStyle()
    }

    private func connectServices() {
        // 広告ブロックの設定の入・切（ふだんとプライベートで共有。9.10）。表示中のタブは読み込み直す
        blockerSwitchObserver = NotificationCenter.default.addObserver(forName: ContentBlocker.enabledChanged, object: blocker, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshBlocker() }
        }
        passwords.promptHost = { [weak self] id in self?.views[id] }
        passkeys.promptHost = { [weak self] id in self?.views[id] }
        notifications.promptHost = { [weak self] id in self?.views[id] }
        notifications.webViewForTab = { [weak self] id in self?.views[id]?.webView }
        translator.promptHost = { [weak self] id in self?.views[id] }
        translator.webViewForTab = { [weak self] id in self?.views[id]?.webView }
    }

    /// スクロールバーの型の見張り（プライベートの実行環境は、ウィンドウを閉じたら外す）
    private var scrollerObserver: NSObjectProtocol?
    private var blockerSwitchObserver: NSObjectProtocol?

    isolated deinit {
        if let scrollerObserver { NotificationCenter.default.removeObserver(scrollerObserver) }
        if let blockerSwitchObserver { NotificationCenter.default.removeObserver(blockerSwitchObserver) }
    }

    private func observeScrollerStyle() {
        // マウスをつなぐ・外すなどでスクロールバーの型が変わったら、開いているページにも当てる（10.3）
        scrollerObserver = NotificationCenter.default.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let script = WebViewSettings.scrollbarToggleScript()
                for view in self.views.values { view.webView.evaluateJavaScript(script, completionHandler: nil) }
            }
        }
    }

    // MARK: - 取得と生成

    /// タブのスクリプトの置き場（ふだんのタブと、ページが開いた窓で同じもの）
    private func contentController() -> WKUserContentController {
        WebViewSettings.userContentController(passkeys: isPrivate ? nil : passkeys, passwords: passwords,
                                              notifications: isPrivate ? nil : notifications, linkHover: linkHover, translator: translator)
    }

    /// 読み込み済みならその表示。なければ作って、保存した状態か URL から読み込む
    func view(for id: UUID) -> TabView? {
        if let view = views[id] { return view }
        guard let tab = browser.state.tab(id), let profileID = browser.state.profileID(ofTab: id) else { return nil }
        let configuration = WebViewSettings.configuration(dataStore: dataStore(for: profileID), passkeys: isPrivate ? nil : passkeys, passwords: passwords,
                                                          notifications: isPrivate ? nil : notifications, linkHover: linkHover, translator: translator)
        for (scheme, handler) in testSchemeHandlers { configuration.setURLSchemeHandler(handler, forURLScheme: scheme) }
        // 拡張機能：そのプロファイルのコントローラを付ける（プライベートは付けない。拡張機能の設計書 6.6）
        if !isPrivate, let controller = extensions?.controller(for: profileID) { configuration.webExtensionController = controller }
        let view = register(VamosWebView(tabID: id, configuration: configuration))
        extensions?.tabOpened(id)
        let webView = view.webView
        applyBlocker(to: webView, url: tab.url)
        // 読み込む前に当てる（描いてから大きさが変わらないように）
        webView.pageZoom = browser.zoom(profileID: profileID, url: tab.url)
        webView.isInspectable = browser.state.settings.webInspector
        // 復元・サイドバーやお気に入りから開いた・コマンドバーで開いた新しいタブの最初の読み込みは、ブラウザが始めた移動（9.11）。
        // ページが開いたタブ（⌘ クリック・窓）は、開いたところで利用者の操作を確かめてから印を付ける
        if !browser.isOpenedByPage(id) { markBrowserNavigation(id) }
        let saved = stateURL(id)
        if !isPrivate, let data = try? Data(contentsOf: saved) {
            // 戻る・進むの履歴が復元され、今のページが読み込み直される
            restoredFromState.insert(id)
            webView.interactionState = data
            // 戻したら消す。残すと、このあと異常終了したときに古い履歴へ戻ってしまう（9.4 の「異常終了のあと」）
            try? FileManager.default.removeItem(at: saved)
        }
        // POST の結果のページで、状態を書かずにアンロードした：今の URL を GET で開き直す（Chrome が捨てたタブを開き直すのと同じ）
        if restoreByURL.remove(id) != nil, webView.backForwardList.currentItem == nil {
            webView.load(URLRequest(url: URLSchemePolicy.isLoadable(tab.url) ? tab.url : URLSchemePolicy.blank))
        } else if webView.backForwardList.currentItem == nil {
            // 状態ファイルがない、または壊れていて何も戻らなかった
            // 未読み込みのお気に入りとピン留めは、登録した URL を開く（9.1）
            let place = browser.state.place(of: id)
            // 登録した URL（取り込みから来る）は http・https・空のページだけ、今の URL は `javascript:` などでないものだけ（URLSchemePolicy）。
            // ほかは空のページにする
            let saved = place?.isSaved == true ? tab.savedURL.flatMap { URLSchemePolicy.isRestorable($0) ? $0 : nil } : nil
            let url = saved ?? (URLSchemePolicy.isLoadable(tab.url) ? tab.url : URLSchemePolicy.blank)
            webView.load(URLRequest(url: url))
        }
        return view
    }

    // MARK: - 広告ブロック（9.10）

    /// 一番上のページのサイトが例外なら外し、そうでなければ付ける
    private func applyBlocker(to webView: WKWebView, url: URL?) {
        guard let scheme = url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let enabled = blocker.isEnabled && !ContentBlocker.isException(url?.host(), in: browser.state.blockerExceptions)
        blocker.apply(to: webView.configuration.userContentController, enabled: enabled, host: url?.host())
    }

    /// 例外が変わった・コンパイルが終わったとき。変わった表示中のタブは読み込み直す（9.10）
    func refreshBlocker(reload: Bool = true) {
        for (id, view) in views {
            let controller = view.webView.configuration.userContentController
            let before = blocker.isApplied(to: controller)
            applyBlocker(to: view.webView, url: view.webView.url)
            if reload, before != blocker.isApplied(to: controller), isDisplayed(id) {
                view.webView.reload()
            }
        }
    }

    /// 設定の「Web インスペクタを使う」を、開いているタブにも当てる
    func applyInspectable() {
        let on = browser.state.settings.webInspector
        for view in views.values where view.webView.isInspectable != on { view.webView.isInspectable = on }
    }

    // MARK: - 音（Arc と同じく、鳴っているタブに印を出し、押すと消す）

    /// 読み込んでいないタブは鳴らないので `.silent`
    func audioState(of id: UUID) -> PageAudio.State {
        views[id].map { PageAudio.state(of: $0.webView) } ?? .silent
    }

    /// そのタブの音を消す・戻す。消すのはそのタブの WebView だけで、ほかのタブや macOS の音量は変えない
    func toggleMute(_ id: UUID) {
        guard let webView = views[id]?.webView else { return }
        PageAudio.setMuted(PageAudio.state(of: webView) != .muted, webView)
        onAudioChange?(id)
    }

    func webView(for id: UUID) -> VamosWebView? {
        views[id]?.webView
    }

    // MARK: - 自動アンロード（F-11、9.4）

    /// メモリ逼迫の通知と、上限の確認を始める（起動時に AppDelegate が呼ぶ）。
    /// 上限の確認は、読み込み済みが上限を超えている間だけ 1 分ごとに行う
    func startAutoUnload() {
        autoUnload = true
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self, let event = source?.data else { return }
                Task { await self.unloadForMemoryPressure(critical: event.contains(.critical)) }
            }
        }
        source.resume()
        memoryPressure = source
        updateLimitCheck()
    }

    /// 自動アンロードを始めたか（プライベートウィンドウも、ふだんのタブと同じに始める）
    var isAutoUnloadEnabled: Bool { autoUnload }

    /// 上限を超えていればタイマーを動かし、収まっていれば止める
    private func updateLimitCheck() {
        let needed = autoUnload && views.count - residentTabIDs.count > UnloadPolicy.loadedLimit
        if !needed {
            unloadTimer?.invalidate()
            unloadTimer = nil
        } else if unloadTimer == nil {
            let timer = Timer(timeInterval: Self.limitCheckInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.enforceLoadedLimit() }
                }
            }
            timer.tolerance = 10
            RunLoop.main.add(timer, forMode: .common)
            unloadTimer = timer
        }
    }

    /// 読み込み済みが上限を超えていたら、最も長く使っていないものからアンロードする
    func enforceLoadedLimit() async {
        guard views.count - residentTabIDs.count > UnloadPolicy.loadedLimit, !isUnloading else { return }
        isUnloading = true
        defer { isUnloading = false }
        let protected = await protectedTabs(critical: false)
        let ids = UnloadPolicy.overLimit(loadedTabs, protected: protected, resident: residentTabIDs)
        guard !ids.isEmpty else { return }
        logger.notice("上限を超えたのでアンロード：\(ids.count) 個（読み込み済み \(self.views.count)）")
        unload(ids)
    }

    /// メモリ逼迫の知らせが続けて来ても、調べるのは 1 つずつにする。調べている間に来た分は、終わってから 1 回だけやり直す（critical を優先）
    private var memoryPressureRunning = false
    private var memoryPressurePending: Bool?

    func unloadForMemoryPressure(critical: Bool) async {
        guard !memoryPressureRunning else {
            memoryPressurePending = (memoryPressurePending ?? false) || critical
            return
        }
        memoryPressureRunning = true
        defer { memoryPressureRunning = false }
        var critical = critical
        while true {
            let protected = await protectedTabs(critical: critical)
            let tabs = loadedTabs
            let ids = critical ? UnloadPolicy.onCritical(tabs, protected: protected) : UnloadPolicy.onWarning(tabs, protected: protected)
            logger.notice("メモリ逼迫（\(critical ? "critical" : "warning", privacy: .public)）でアンロード：\(ids.count) 個")
            unload(ids)
            guard let pending = memoryPressurePending else { return }
            memoryPressurePending = nil
            critical = pending
        }
    }

    /// 自動アンロード。守るかを調べている間（再生の状態を待つ間）に表示へ切り替わったタブは外さない
    func unload(_ ids: [UUID]) {
        discard(ids.filter { !isDisplayed($0) }, removeSavedState: false)
    }

    private var loadedTabs: [UnloadPolicy.Tab] {
        views.map { UnloadPolicy.Tab(id: $0.key, lastUsed: $0.value.lastUsed) }
    }

    /// アンロードしないタブ（9.4）。critical のときは、表示中・カメラ・マイクの使用中・送っていない入力・読み込み済みの窓の開いた元だけ
    func protectedTabs(critical: Bool) async -> Set<UUID> {
        var keep = Set<UUID>()
        var askPlayback: [UUID: WKWebView] = [:]
        let now = now()
        let downloading = Set(downloads.running.compactMap { $0.download.webView.map(ObjectIdentifier.init) })
        let popupOpeners = livePopupOpeners
        for (id, view) in views {
            let webView = view.webView
            let signals = UnloadPolicy.Signals(
                displayed: isDisplayed(id),
                capturing: webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none,
                loading: webView.isLoading,
                fullscreen: webView.fullscreenState != .notInFullscreen,
                // 預かったダウンロード（保存先を決めていない）は数えない。アンロードすると捨てる（discard）だけで、壊れるものはない
                downloading: downloading.contains(ObjectIdentifier(webView)),
                notifies: notifies(id, url: webView.url),
                unsavedInput: webView.hasUnsavedInput,
                openerOfLivePopup: popupOpeners.contains(id),
                idle: now.timeIntervalSince(view.lastUsed)
            )
            switch UnloadPolicy.protection(signals, critical: critical) {
            case .keep: keep.insert(id)
            case .unload: break
            case .keepIfPlaying: askPlayback[id] = webView
            }
        }
        return await keep.union(playingOrUnresponsive(askPlayback))
    }

    /// 表示中の、ページが開いた窓の、開いた元のタブ（Browser が開いた元として覚えているもの）。
    /// アンロードすると窓の `window.opener` が切れ、ログインの窓などが結果を返せなくなる（9.4）。
    /// 守るのは表示中の窓の開いた元だけ（ウィンドウごとに数枚まで）。裏の窓や、開いた元として守られているだけの窓は数えない
    /// （`_blank` のリンクをたどった鎖で何枚も守らない）
    var livePopupOpeners: Set<UUID> {
        Set(livePopups.compactMap { views[$0] == nil || !isDisplayed($0) ? nil : browser.opener(of: $0) })
    }

    /// 開いた元をたどって、最初の http(s) のページの URL（窓が about:blank のまま書かれているときの広告ブロックの合わせ先）
    private func nearestWebURL(from id: UUID) -> URL? {
        var current: UUID? = id
        var seen: Set<UUID> = []
        while let tab = current, seen.insert(tab).inserted {
            if let url = views[tab]?.webView.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") { return url }
            current = browser.opener(of: tab)
        }
        return nil
    }

    /// 再生中かを尋ねる間の上限。ページのスクリプトが回り続けると答えが来ないので、ここで打ち切る（自動アーカイブとアンロードを止めない）
    static let playbackQueryTimeout: Duration = .milliseconds(1500)

    /// 音や動画を再生中のタブと、時間内に答えなかったタブ（守る側に倒す）。まとめて尋ね、待つのは全体で `playbackQueryTimeout` まで
    private func playingOrUnresponsive(_ webViews: [UUID: WKWebView]) async -> Set<UUID> {
        guard !webViews.isEmpty else { return [] }
        let query = PlaybackQuery(pending: Set(webViews.keys))
        return await withCheckedContinuation { continuation in
            query.continuation = continuation
            for (id, webView) in webViews {
                webView.requestMediaPlaybackState { [query] state in query.answer(id, playing: state == .playing) }
            }
            Task { @MainActor [query] in
                try? await Task.sleep(for: Self.playbackQueryTimeout)
                query.finish()
            }
        }
    }

    /// 通知を許可したサイトのお気に入りとピン留め（通知は読み込み済みのあいだだけ届くので、アンロードしない。9.8）
    private func notifies(_ id: UUID, url: URL?) -> Bool {
        guard browser.state.place(of: id)?.isSaved == true, let profileID = browser.state.profileID(ofTab: id) else { return false }
        return allowsNotifications(profileID: profileID, url: url)
    }

    /// そのプロファイルで、URL のサイトに通知を許可しているか。オリジンは NotificationService が保存するのと同じ形にする
    /// （https か localhost、既定のポートは付けない）
    private func allowsNotifications(profileID: UUID, url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host(percentEncoded: true) else { return false }
        let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
        let port = url.port.flatMap { $0 == defaultPort ? nil : $0 } ?? 0
        guard let origin = NotificationService.originText(scheme: scheme, host: host, port: port) else { return false }
        return browser.permission(profileID: profileID, origin: origin, kinds: [.notifications]) == .allow
    }

    /// 読み込み済みのうち、上限に数えないもの：通知を許可したお気に入りとピン留め（いつも読み込んでおく。9.4）
    var residentTabIDs: Set<UUID> {
        Set(views.compactMap { notifies($0.key, url: $0.value.webView.url) ? $0.key : nil })
    }

    // MARK: - 通知を許可したタブの先読み（9.4、9.8）

    /// 起動のあとに裏で読み込む数の上限（多くても、ここまでにする）
    static let notificationPreloadLimit = UnloadPolicy.loadedLimit
    /// 1 つずつ読み込む間隔（起動の直後にまとめて読み込まない）
    static let notificationPreloadStagger: Duration = .seconds(2)
    /// 表示中のタブの読み込みを待つ上限
    static let notificationPreloadSettle: Duration = .seconds(15)

    /// 通知を許可したサイトのお気に入りとピン留めで、まだ読み込んでいないもの（お気に入り、ピン留めの順）。
    /// プライベートウィンドウでは空（通知の受け口を入れない。9.17）
    func notificationPreloadCandidates() -> [UUID] {
        guard !isPrivate else { return [] }
        var seen = Set<UUID>()
        var result: [UUID] = []
        func consider(_ tab: Tab, profileID: UUID) {
            guard views[tab.id] == nil, seen.insert(tab.id).inserted, allowsNotifications(profileID: profileID, url: tab.url) else { return }
            result.append(tab.id)
        }
        for profile in browser.state.profiles {
            profile.favorites.forEach { consider($0, profileID: profile.id) }
        }
        for space in browser.state.spaces {
            space.pinned.flatMap(\.allTabs).forEach { consider($0, profileID: space.profileID) }
        }
        return Array(result.prefix(Self.notificationPreloadLimit))
    }

    /// 起動のあと、表示中のタブの読み込みが済んでから（長くても `settle` まで待って）、通知を許可したサイトのお気に入りと
    /// ピン留めを `stagger` ごとに 1 つずつ裏で読み込む（9.4）。通知はタブが読み込み済みのあいだだけ届く（Gmail・Slack など）
    func preloadNotifyingTabs(settle: Duration = notificationPreloadSettle, stagger: Duration = notificationPreloadStagger) async {
        guard !isPrivate else { return }
        let clock = ContinuousClock()
        let deadline = clock.now + settle
        while clock.now < deadline, views.contains(where: { isDisplayed($0.key) && $0.value.webView.isLoading }) {
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return }
        }
        for id in notificationPreloadCandidates() {
            try? await Task.sleep(for: stagger)
            if Task.isCancelled { return }
            // 待つあいだに閉じた・開いた・許可を取り消したものは飛ばす
            guard notificationPreloadCandidates().contains(id) else { continue }
            // 利用者が開いたのではない読み込みなので「ブラウザが始めた移動」の印を付けない（裏で始まるダウンロードは預かる。9.11）
            let created = views[id] == nil
            preload(id)
            if created { browserNavigation[id] = nil }
        }
    }

    /// 自動アーカイブで移さないタブ：音や動画の再生中、カメラ・マイクの使用中（9.5）。応答しないページは移さない（長くても `playbackQueryTimeout` で返る）
    func busyTabIDs() async -> Set<UUID> {
        var busy = Set<UUID>()
        var askPlayback: [UUID: WKWebView] = [:]
        for (id, view) in views {
            let webView = view.webView
            let signals = UnloadPolicy.Signals(capturing: webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none)
            switch UnloadPolicy.archiveProtection(signals) {
            case .keep: busy.insert(id)
            case .unload: break
            case .keepIfPlaying: askPlayback[id] = webView
            }
        }
        return await busy.union(playingOrUnresponsive(askPlayback))
    }

    func isFullscreen(_ id: UUID?) -> Bool {
        id.flatMap { views[$0]?.webView.fullscreenState } == .inFullscreen
    }

    // MARK: - サイトごとの拡大率（9.0）

    enum ZoomChange { case zoomIn, zoomOut, reset }

    /// 今の拡大率（読み込んでいなければ 1）
    func zoom(of id: UUID) -> Double {
        views[id].map { Double($0.webView.pageZoom) } ?? 1
    }

    /// ⌘+ / ⌘- / ⌘0。http・https のページなら、そのサイトの拡大率として覚え、同じプロファイルで同じサイトのタブにも当てる。
    /// それ以外（about:blank など）は、そのタブだけを変える
    func changeZoom(_ id: UUID, _ change: ZoomChange) {
        guard let webView = views[id]?.webView else { return }
        let current = Double(webView.pageZoom)
        let value: Double
        switch change {
        case .zoomIn: value = SiteZoom.zoomedIn(from: current)
        case .zoomOut: value = SiteZoom.zoomedOut(from: current)
        case .reset: value = 1
        }
        if let host = SiteZoom.key(for: webView.url), let profileID = browser.state.profileID(ofTab: id) {
            // プライベートでは覚えない（9.17）
            browser.setZoom(value, profileID: profileID, host: host, persist: !isPrivate)
        }
        // 覚えないページと、変わらなかった（最大・最小）ときも、このタブには当てて知らせる
        setPageZoom(value, on: webView, id: id)
        views[id]?.showZoom(value)
        onZoomChange?(id, true)
    }

    /// そのプロファイルで、そのホストを開いているタブに、覚えた拡大率を当て直す
    func applyZoom(profileID: UUID, host: String) {
        for (id, view) in views where SiteZoom.key(for: view.webView.url) == host && browser.state.profileID(ofTab: id) == profileID {
            applyStoredZoom(id, webView: view.webView)
        }
    }

    private func applyStoredZoom(_ id: UUID, webView: WKWebView) {
        guard let profileID = browser.state.profileID(ofTab: id) else { return }
        setPageZoom(browser.zoom(profileID: profileID, url: webView.url), on: webView, id: id)
    }

    private func setPageZoom(_ value: Double, on webView: WKWebView, id: UUID) {
        guard abs(Double(webView.pageZoom) - value) > 0.0001 else { return }
        webView.pageZoom = CGFloat(value)
        onZoomChange?(id, false)
    }

    func preload(_ id: UUID) {
        _ = view(for: id)
    }

    /// コマンドバーから開いた（次に確定するページに、入力の重みを付ける）
    func markTyped(_ id: UUID) {
        pendingWeight[id] = HistoryWeight.typed
    }

    /// URL を読み込む（コマンドバー・「登録したページに戻る」など）。すべての `load` はここを通る。
    /// `javascript:` などは読み込まない（API から渡すと移動の判定を通らず、表示中のページのオリジンで動く。URLSchemePolicy）
    func load(_ url: URL, in id: UUID) {
        guard URLSchemePolicy.isLoadable(url) else {
            logger.notice("読み込まないスキーム：\(url.scheme ?? "", privacy: .public)")
            return
        }
        guard let view = view(for: id) else { return }
        view.hideError()
        noteUserActivation(id)
        view.webView.load(URLRequest(url: url))
    }

    /// そのプロファイルの Cookie（外部リンクの振り分けで、ログインしているかの手がかりに使う。9.15）
    func cookies(profileID: UUID) async -> [HTTPCookie] {
        await dataStore(for: profileID).httpCookieStore.allCookies()
    }

    /// 拡張機能のコントローラの既定のデータストア（そのプロファイルのもの）
    func dataStoreForExtensions(_ profileID: UUID) -> WKWebsiteDataStore { dataStore(for: profileID) }

    private func dataStore(for profileID: UUID) -> WKWebsiteDataStore {
        if let store = dataStores[profileID] { return store }
        let identifier = browser.state.profile(profileID)?.dataStoreID ?? profileID
        let store = dataStoreAccess.make(identifier)
        dataStores[profileID] = store
        return store
    }

    private func register(_ webView: VamosWebView) -> TabView {
        let id = webView.tabID
        webView.navigationDelegate = self
        webView.uiDelegate = self
        let view = TabView(webView: webView)
        views[id] = view
        updateLimitCheck()
        if PageAudio.isAvailable {
            audioObservers[id] = KeyObserver(webView, key: PageAudio.observedKey) { [weak self] in self?.onAudioChange?(id) }
        }
        observations[id] = [
            webView.observe(\.title, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    guard let self, let title = webView.title else { return }
                    self.browser.pageTitleChanged(id, title: title)
                    self.extensions?.tabChanged(id, .title)
                    if let url = webView.url { self.onTitleChange?(id, url, title) }
                }
            },
            // 同じ文書の中の移動（pushState など）は didCommit が来ないので、読み込み中でないときの URL の変化で拾う
            webView.observe(\.url, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.extensions?.tabChanged(id, .URL)
                    guard !webView.isLoading, let url = webView.url, !self.uncommittedPopups.contains(id) else { return }
                    self.browser.pageCommitted(id, url: url)
                    self.recordVisit(id, url, weight: HistoryWeight.link)
                }
            },
            webView.observe(\.fullscreenState, options: [.new]) { [weak self] webView, _ in
                MainActor.assumeIsolated {
                    self?.onFullscreenChange?(id, webView.fullscreenState == .inFullscreen)
                }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.onNavigationStateChange?(id) }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.onNavigationStateChange?(id) }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.onNavigationStateChange?(id)
                    self?.extensions?.tabChanged(id, .loading)
                }
            },
            webView.observe(\.themeColor, options: [.new]) { webView, _ in
                MainActor.assumeIsolated {
                    webView.underPageBackgroundColor = webView.themeColor
                }
            },
        ]
        return view
    }

    // MARK: - 破棄と保存

    /// WebView を破棄する。`removeSavedState` でなければ、先に `interactionState` を保存する（9.4 の手順）
    func discard(_ ids: [UUID], removeSavedState: Bool) {
        // 閉じたタブの縮小画像は捨てる（アンロードだけなら、一覧で使えるよう残す）
        if removeSavedState { thumbnails.remove(ids) }
        if removeSavedState { unpromptedPrintUsed.subtract(ids) }
        if removeSavedState { restoreByURL.subtract(ids) }
        for id in ids {
            if removeSavedState { extensions?.tabClosed(id) }
            if isPrivate {
                // 何も書かない・消すものもない
            } else if removeSavedState {
                try? FileManager.default.removeItem(at: stateURL(id))
            } else {
                saveInteractionState(id)
            }
            guard let view = views.removeValue(forKey: id) else { continue }
            updateLimitCheck()
            observations[id] = nil
            uncommittedPopups.remove(id)
            livePopups.remove(id)
            pendingMainOrigin[id] = nil
            browserNavigation[id] = nil
            frameNavigationOrigins[id] = nil
            nextBrowserNavigation[id] = nil
            browserStartedNavigation[id] = nil
            discardHeldDownloads(id)
            audioObservers[id] = nil
            translator.tabClosed(id)
            passwords.webViewClosed(view.webView)
            crashes[id] = nil
            pendingWeight[id] = nil
            lastRecorded[id] = nil
            pendingPost.remove(id)
            postItems[id] = nil
            subframePost.remove(id)
            confirmedFrameDownloads.remove(id)
            restoredFromState.remove(id)
            view.dismissPrompts()
            view.removeFromSuperview()
            Self.shutDown(view.webView)
        }
    }

    /// 手放す WebView を止める。どこかに参照が残っても（WebKit の遅れた手放し・見落とした持ち主）、ページが動き続けたり、
    /// 移動の知らせでほかの（同じタブ ID の新しい）WebView の URL・履歴を書き換えたりしないようにする（9.4）。
    /// 委譲先を外し、読み込みを止め、ページを閉じる（`_close` は Safari もタブを閉じるときに呼ぶ非公開の受け口。
    /// ないときは空のページへ移して、スクリプト・タイマー・音を止める）
    static func shutDown(_ webView: WKWebView) {
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.stopLoading()
        let close = NSSelectorFromString("_close")
        if webView.responds(to: close) {
            webView.perform(close)
        } else {
            webView.loadHTMLString("", baseURL: nil)
        }
    }

    /// プロファイルのデータストアを消す。そのプロファイルの WebView は先に破棄してある。
    /// 「使用中」で失敗したら削除待ちのまま残り、次回の起動直後にやり直す（9.2）
    func removeDataStore(_ dataStoreID: UUID) {
        dataStores = dataStores.filter { $0.value.identifier != dataStoreID }
        let remove = dataStoreAccess.remove
        Task {
            do {
                try await remove(dataStoreID)
                browser.dataStoreRemoved(dataStoreID)
            } catch {
                logger.error("データストアを消せない（次回の起動でやり直す）：\(String(describing: error), privacy: .public)")
            }
        }
    }

    /// プロファイルのサイトのデータ（Cookie・ストレージ・キャッシュ）をすべて消す（10.4）
    func removeAllWebsiteData(profileID: UUID) async {
        await dataStore(for: profileID).removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    /// 終了時：読み込み済みのすべてのタブの状態を保存する
    func saveAllInteractionStates() {
        views.keys.forEach(saveInteractionState)
    }

    private func saveInteractionState(_ id: UUID) {
        guard !isPrivate, let webView = views[id]?.webView else { return }
        // POST の結果の項目が戻る・進むの一覧にあれば、POST の本文（パスワードを含む）ごと書くことになるので書かない。
        // 前の記録も消し、選び直したら今の URL を GET で開く（戻る・進むの一覧は失う）
        if hasPostItem(id, in: webView) {
            try? FileManager.default.removeItem(at: stateURL(id))
            restoreByURL.insert(id)
            logger.notice("POST の結果を含むタブの状態は保存しない（URL だけを残す）")
            return
        }
        guard let state = webView.interactionState as? Data else { return }
        guard let data = Self.interactionStateToSave(state) else {
            // 大きすぎる：書かず、前に書いたものも消す（次は URL だけから開く。戻る・進むの履歴はなくなる）
            try? FileManager.default.removeItem(at: stateURL(id))
            restoreByURL.insert(id)
            logger.notice("タブの状態が大きすぎるので保存しない（URL だけを残す）")
            return
        }
        do {
            try data.write(to: stateURL(id), options: .atomic)
        } catch {
            logger.error("タブの状態を保存できない：\(String(describing: error), privacy: .public)")
        }
    }

    /// 1 つのタブの状態（interactionState）として書く大きさの上限（9.4）。ページは pushState の状態のオブジェクトで、
    /// これを何十 MB にもできる（終了時はメインで同期に書き、次の起動で読む）
    nonisolated static let maxInteractionStateBytes = 8 << 20

    /// 書いてよい状態。上限を超えたら nil（書かない）
    nonisolated static func interactionStateToSave(_ data: Data) -> Data? {
        data.count <= maxInteractionStateBytes ? data : nil
    }

    /// 戻る・進むの一覧（今の項目を含む）に、POST の結果の項目があるか。一覧から外れた項目は忘れる
    private func hasPostItem(_ id: UUID, in webView: WKWebView) -> Bool {
        if subframePost.contains(id) { return true }
        guard let items = postItems[id], !items.isEmpty else { return false }
        let list = webView.backForwardList
        let present = list.backList + list.forwardList + [list.currentItem].compactMap { $0 }
        let kept = items.filter { item in present.contains { $0 === item } }
        postItems[id] = kept.isEmpty ? nil : kept
        return !kept.isEmpty
    }

    /// POST の結果の項目を覚えているか（テスト用）
    func hasPostResult(_ id: UUID) -> Bool {
        guard let webView = views[id]?.webView else { return false }
        return hasPostItem(id, in: webView)
    }

    /// 状態にないタブの `tabs/<ID>.state` を消す。タブを閉じる前に落ちたときなどに残る
    private func removeOrphanedStates() {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: stateDirectory.path) else { return }
        let state = browser.state
        for name in names where name.hasSuffix(".state") {
            guard let id = UUID(uuidString: String(name.dropLast(".state".count))), state.tab(id) == nil else { continue }
            try? fm.removeItem(at: stateDirectory.appending(path: name))
        }
    }

    private func stateURL(_ id: UUID) -> URL {
        stateDirectory.appending(path: "\(id.uuidString).state")
    }

    // MARK: - 部品

    /// 同じ URL（# より後だけの違いを含む）は続けて記録しない
    private func recordVisit(_ id: UUID, _ url: URL, weight: Double) {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        let key = components?.string ?? url.absoluteString
        guard lastRecorded[id] != key else { return }
        lastRecorded[id] = key
        onCommit?(id, url, weight)
    }

    /// 利用者がこのタブをブラウザから開いた（コマンドバー・URL バー）。
    /// 続けてブラウザが始める一番上の枠の移動に印を付ける（`markBrowserNavigation`）
    func noteUserActivation(_ id: UUID) {
        markBrowserNavigation(id)
    }

    /// 次の一番上の枠の移動に「ブラウザが始めた移動」の印があるか（テスト用）
    func hasBrowserNavigationMark(_ id: UUID) -> Bool { browserNavigation[id] != nil }

    /// 次の一番上の枠の移動をブラウザが始める（9.11）。印は次の一番上の枠の移動の判定の最初に使い切る
    private func markBrowserNavigation(_ id: UUID) {
        browserNavigation[id] = now()
    }

    /// ブラウザが始めた一番上の枠の移動が読み込み中で、印から `browserNavigationTrust` 秒を過ぎていないか
    private func isTrustedBrowserNavigation(_ id: UUID) -> Bool {
        guard let navigation = browserStartedNavigation[id] else { return false }
        return now().timeIntervalSince(navigation.marked) <= Self.browserNavigationTrust
    }

    /// 枠の中の移動を覚える（応答のダウンロードを、移動を始めた枠のオリジンで比べるため）。数を超えたら、
    /// 一番上のページと別のオリジンの記録から消す（別のオリジンの枠が移動を繰り返しても、自分のサイトの枠の記録を押し出さない）
    private func noteFrameNavigation(_ id: UUID, url: URL, origin: String?, top: String?) {
        let key = Self.withoutFragment(url)
        var list = frameNavigationOrigins[id] ?? []
        // 同じ URL へ別のオリジンの枠も移るなら、どちらの応答か分からないので、オリジンは分からないもの（nil）にする
        let previous = list.last { $0.url == key }
        list.removeAll { $0.url == key }
        list.append((key, previous == nil || previous?.origin == origin ? origin : nil))
        while list.count > Self.maxFrameNavigationOrigins {
            list.remove(at: list.firstIndex { $0.origin == nil || $0.origin != top } ?? 0)
        }
        frameNavigationOrigins[id] = list
    }

    /// 枠の応答の URL へ移った移動を始めた枠のオリジン。覚えていなければ nil（分からない。裏のタブでは預かる）
    private func frameNavigationOrigin(_ id: UUID, url: URL?) -> String? {
        guard let url else { return nil }
        let key = Self.withoutFragment(url)
        return frameNavigationOrigins[id]?.last { $0.url == key }?.origin
    }

    private static func withoutFragment(_ url: URL) -> URL {
        guard url.fragment != nil, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.fragment = nil
        return components.url ?? url
    }

    /// 枠の中のダウンロード・移動を始めた枠のオリジン（9.11）。始めた枠（sourceFrame）と移る枠（targetFrame。オリジンがあるとき）の
    /// どちらかが一番上のページと違えば、違う方を返す（別のオリジンの枠が、一番上と同じオリジンの URL へ移っても、同じオリジンにしない）
    private func frameOrigin(_ action: WKNavigationAction, in webView: WKWebView) -> String? {
        let top = Self.originKey(webView.url)
        var origins: [String?] = []
        // 始めた枠のない移動（nil）は、移る枠と一番上のページで比べる
        if let source = Self.sourceFrame(of: action) { origins.append(Self.originKey(source.securityOrigin)) }
        if let target = action.targetFrame, !target.securityOrigin.host.isEmpty { origins.append(Self.originKey(target.securityOrigin)) }
        return origins.first { $0 != top } ?? origins.first ?? top
    }

    /// 移動を始めた枠。Swift では nil にならない型だが、WebKit の実装（WKNavigationAction.mm の `sourceFrame`）は
    /// 始めた枠のない移動で nil を返す。nil を nil でない型のまま触ると落ちるので、Objective-C の側で読んで nil を確かめる
    static func sourceFrame(of action: WKNavigationAction) -> WKFrameInfo? {
        action.value(forKey: "sourceFrame") as? WKFrameInfo
    }


    // MARK: - 預かったダウンロード（9.11）

    /// 預かっているダウンロードの数（テスト用）
    func heldDownloadCount(_ id: UUID) -> Int {
        (heldDownloads[id]?.count ?? 0) + (pendingHolds[id]?.count ?? 0)
    }

    /// 預かると決めたダウンロードを WKDownload に結ぶ。預かるものでなければ false
    private func holdIfPending(_ download: WKDownload, url: URL?, in webView: WKWebView) -> Bool {
        guard let id = tabID(of: webView), let url, let index = pendingHolds[id]?.firstIndex(where: { $0.url == url }) else { return false }
        let pending = pendingHolds[id]?.remove(at: index)
        let site = Self.originKey(webView.url) ?? Self.originKey(url) ?? url.host() ?? ""
        let hold = HeldDownload(download: download, tabID: id, site: site)
        hold.isRepeated = pending?.repeated ?? false
        hold.confirm = { [weak self] hold, filename in await self?.confirmHeldDownload(hold, filename: filename) ?? false }
        hold.approved = { [weak self] download in
            guard let self else { return nil }
            // 危ない種類なら、預かりの確認でそれも示して聞いた
            self.downloads.add(download, isPrivate: self.isPrivate)
            return self.downloads
        }
        hold.ended = { [weak self] hold in self?.heldDownloads[hold.tabID]?.removeAll { $0 === hold } }
        download.delegate = hold
        heldDownloads[id, default: []].append(hold)
        logger.notice("裏のタブが利用者の操作なしに始めたダウンロードを預かった（表示したときに確認する）")
        return true
    }

    /// タブに確認を出す（裏のタブなら、表示したときに見える）。許可したら true
    private func confirmHeldDownload(_ hold: HeldDownload, filename: String) async -> Bool {
        guard heldDownloads[hold.tabID]?.contains(where: { $0 === hold }) == true, let view = views[hold.tabID] else { return false }
        let name = DownloadManager.sanitize(filename)
        let host = URL(string: hold.site)?.host() ?? hold.site
        var message = hold.isRepeated
            ? String(localized: "\(host) が複数のファイルをダウンロードしようとしています。\n次のファイル：「\(name)」")
            : String(localized: "\(host) がファイル「\(name)」をダウンロードしようとしています。")
        if DownloadManager.isDangerous(name) { message += "\n" + Self.dangerousWarning(name) }
        let answer = await view.ask(.init(
            origin: hold.site,
            message: message,
            buttons: [String(localized: "許可しない"), String(localized: "許可")],
            cancelIndex: 0
        ))
        // 答えを待つあいだに、ページを移った・タブを閉じた
        guard heldDownloads[hold.tabID]?.contains(where: { $0 === hold }) == true else { return false }
        return answer.button == 1
    }

    /// ページを移った・タブを閉じた：預かったダウンロードを捨てる（確認は dismissPrompts が取り下げる）
    private func discardHeldDownloads(_ id: UUID) {
        pendingHolds[id] = nil
        guard let held = heldDownloads.removeValue(forKey: id) else { return }
        for hold in held { hold.discard() }
    }

    /// どれかのウィンドウで表示中か（選んでいるタブと、分割で並べているもう一方。9.13、9.16）
    private func isDisplayed(_ id: UUID) -> Bool {
        browser.isDisplayed(id)
    }

    /// プライベートウィンドウを閉じた：すべてのタブを捨て、データストアを手放す（9.17）。途中のダウンロードは止める
    /// （一覧はこのウィンドウのものなので、閉じたら受け手がなくなる。Chrome のシークレットと同じ）
    func close() {
        discard(Array(views.keys), removeSavedState: true)
        if isPrivate { downloads.cancelRunning() }
        dataStores = [:]
        autoUnload = false
        memoryPressure?.cancel()
        memoryPressure = nil
        unloadTimer?.invalidate()
        unloadTimer = nil
        if let scrollerObserver { NotificationCenter.default.removeObserver(scrollerObserver) }
        scrollerObserver = nil
    }

    /// 読み込み済みのタブ（テスト用）
    var loadedTabIDs: Set<UUID> { Set(views.keys) }

    /// 一番上の枠で読み込み中の移動先のオリジン（テスト用）
    func pendingMainOrigin(of id: UUID) -> String? { pendingMainOrigin[id] }

    /// 作ったデータストア（テスト用）
    var createdDataStores: [WKWebsiteDataStore] { Array(dataStores.values) }

    /// その WebView が名乗るタブ ID。今そのタブの WebView として持っているものだけ（手放した古い WebView の知らせで、
    /// 同じタブの新しい WebView の URL・履歴・確認を動かさない）
    fileprivate func tabID(of webView: WKWebView) -> UUID? {
        guard let id = (webView as? VamosWebView)?.tabID, views[id]?.webView === webView else { return nil }
        return id
    }

    fileprivate func tabView(of webView: WKWebView) -> TabView? {
        tabID(of: webView).flatMap { views[$0] }
    }

    /// ⌘ クリックか中ボタンのクリック。WebKit の `buttonNumber` はボタンのビットで、中ボタンは 4
    static func opensInNewTab(_ action: WKNavigationAction) -> Bool {
        action.modifierFlags.contains(.command) || action.buttonNumber == 4
    }

    /// 確認の先頭に出す要求元。一番上のページと別のオリジンの枠なら、枠のオリジンと、別の行に「<枠のサイト> の埋め込みページ」を出す
    /// （1 行にまとめると、長い枠のホストで本当のサイトが省かれる。オリジンの行は先頭から省き、登録可能なドメインを残す。9.0、N-04）
    fileprivate func requester(_ frame: WKFrameInfo, in webView: WKWebView) -> (origin: String, note: String?) {
        let origin = Self.text(frame.securityOrigin)
        guard !frame.isMainFrame, let top = webView.url, let topOrigin = Self.text(top), topOrigin != origin else { return (origin, nil) }
        return (origin, Self.embeddedNote(host: frame.securityOrigin.host))
    }

    /// 「<枠のサイト（登録可能なドメイン）> の埋め込みページ」
    static func embeddedNote(host: String) -> String {
        let site = PublicSuffixList.shared.registrableDomain(of: host) ?? host
        return String(localized: "\(site) の埋め込みページ")
    }

    private static func text(_ origin: WKSecurityOrigin) -> String {
        let port = origin.port == 0 ? "" : ":\(origin.port)"
        return "\(origin.protocol)://\(origin.host)\(port)"
    }

    private static func text(_ url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host(percentEncoded: true) else { return nil }
        return "\(scheme)://\(host)\(url.port.map { ":\($0)" } ?? "")"
    }

    /// 比べるためのオリジン（小文字、既定のポートは書かない）
    nonisolated static func originKey(scheme: String?, host: String?, port: Int?) -> String? {
        guard let scheme = scheme?.lowercased(), let host = host?.lowercased(), !host.isEmpty else { return nil }
        let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
        let shown = port.flatMap { $0 == 0 || $0 == defaultPort ? nil : $0 }
        return "\(scheme)://\(host)\(shown.map { ":\($0)" } ?? "")"
    }

    static func originKey(_ origin: WKSecurityOrigin) -> String? {
        originKey(scheme: origin.protocol, host: origin.host, port: origin.port)
    }

    nonisolated static func originKey(_ url: URL?) -> String? {
        guard let url else { return nil }
        return originKey(scheme: url.scheme, host: url.host(percentEncoded: true), port: url.port)
    }
}

// MARK: - WKNavigationDelegate

extension TabRuntime: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let id = tabID(of: webView) else { return .cancel }
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        // ブラウザが始めた移動の印は、一番上の枠の移動の判定の最初に必ず使い切る（どこで返っても、あとのページのスクリプトの移動に残さない。9.11）。
        // 印から 10 分以内で、この判定が `.allow` になったときだけ、この移動をブラウザが始めたものにする
        var marked: Date?
        var firstAfterRestore = false
        // 利用者が始めた戻る・進む・再読み込みの印も、一番上の枠の判定のたびに使い切る（GET のページへ戻ったあとに残った印で、
        // ページのスクリプトの history.go() をフォームの送り直しとして尋ねさせない）
        var traversal = false
        if isMainFrame {
            traversal = (webView as? VamosWebView)?.consumeBrowserTraversal(within: Self.formResubmissionTraversalWindow) ?? false
            marked = browserNavigation.removeValue(forKey: id).flatMap { now().timeIntervalSince($0) <= Self.browserNavigationTrust ? $0 : nil }
            nextBrowserNavigation[id] = nil
            firstAfterRestore = restoredFromState.remove(id) != nil
        }
        guard let url = action.request.url else { return .cancel }
        // 保存した状態から戻したページが POST だった（前の版が書いた状態）：送らずに、同じ URL を GET で開く
        if firstAfterRestore, action.request.httpMethod?.uppercased() == "POST" {
            logger.notice("戻した状態の POST は送らず、GET で開き直す")
            Task { @MainActor [weak webView] in webView?.load(URLRequest(url: url)) }
            return .cancel
        }
        // download 属性つきのリンクなど（9.11）。枠の中や裏のタブから勝手に始めさせない
        if action.shouldPerformDownload {
            let from = frameOrigin(action, in: webView)
            // 始めた枠が分からなければ、移る枠で決める
            let decision = await downloadDecision(id, webView: webView, isMainFrame: Self.sourceFrame(of: action)?.isMainFrame ?? isMainFrame, from: from)
            let (gated, repeated) = gateByUserAction(decision, id: id, webView: webView, byBrowserNavigation: marked != nil)
            return admit(gated, id: id, url: url, repeated: repeated) ? .download : .cancel
        }
        switch url.scheme?.lowercased() {
        case "http", "https", "about", "blob":
            break
        case "data":
            // 一番上の枠での data: への移動は断る（N-07）
            if isMainFrame { return .cancel }
        case "file":
            return .cancel
        case "javascript":
            // ほかのアプリへは渡さない（ページの中のスクリプトは WebKit が移動とせずに扱う）
            return .cancel
        case let scheme? where testSchemeHandlers[scheme] != nil:
            break
        case "webkit-extension":
            // 拡張機能のページ（拡張機能の設計書 8.4）：一番上の枠は断る。枠の中は、このタブのコントローラに読み込んだ拡張機能のものだけ許す。
            // 外のアプリの確認には回さない
            guard !isMainFrame, webView.configuration.webExtensionController?.extensionContext(for: url) != nil else { return .cancel }
            return .allow
        default:
            await confirmExternal(url, from: Self.sourceFrame(of: action), in: webView, tabID: id, byBrowserNavigation: marked != nil)
            return .cancel
        }

        // リンクの ⌘ クリックと中ボタンのクリックは新しいタブを裏で開く。⇧ も押していれば表で開く（9.0。Arc・Chrome と同じ）
        if action.navigationType == .linkActivated, Self.opensInNewTab(action) {
            // ページのスクリプトは ⌘ 付きのクリックを作れるので、ここで開いたタブには「ブラウザが始めた移動」の印を付けない（9.11）。
            // 裏で始まるダウンロードは預かって確かめる
            browser.openTab(url: url, origin: .page(opener: id), select: action.modifierFlags.contains(.shift))
            return .cancel
        }
        // フォームの送り直し（POST の結果の再読み込み、POST の結果へ戻る・進む）は黙って送らない。表示中なら尋ね、裏のタブでは止める（9.4）
        if Self.isFormResubmission(action) {
            // 枠だけの戻る・進む（決済の枠など）は一番上の枠の判定を通らないので、ここで印を使う
            if !isMainFrame { traversal = (webView as? VamosWebView)?.consumeBrowserTraversal(within: Self.formResubmissionTraversalWindow) ?? false }
            guard await confirmFormResubmission(id, webView: webView, target: url, byBrowser: traversal) else { return .cancel }
        }
        // 新しい窓を開く移動（target=_blank など。targetFrame が nil）は、開いた元のページは移らない。
        // 開いた元の広告ブロック・確定前のオリジン・重みは変えない（窓は自分の移動の判定で、自分の置き場に付ける。9.10）
        if action.targetFrame == nil { return .allow }
        // 広告ブロック：移る先のサイトに合わせて付け外しする（9.10）
        // iframe は、そのホストのスクリプトの差し込みがまだ入っていなければ足す
        if isMainFrame {
            applyBlocker(to: webView, url: url)
            pendingMainOrigin[id] = Self.originKey(url)
            // ブラウザが始めた移動なら、始まったときにその移動に結ぶ（navigationStarted）
            nextBrowserNavigation[id] = marked
        } else {
            // 枠の応答がダウンロードになったとき、応答の URL ではなく、移動を始めた枠のオリジンで比べる
            noteFrameNavigation(id, url: url, origin: frameOrigin(action, in: webView), top: Self.originKey(webView.url))
            if url.scheme?.lowercased().hasPrefix("http") == true {
                blocker.prepareFrame(webView.configuration.userContentController, host: url.host())
            }
        }
        // POST を送る一番上の枠の移動。確定したら、その項目を POST の結果として覚える（タブの状態に本文を書かないため）
        if isMainFrame {
            if action.request.httpMethod?.uppercased() == "POST" { pendingPost.insert(id) } else { pendingPost.remove(id) }
        } else if action.request.httpMethod?.uppercased() == "POST" {
            subframePost.insert(id)
        }
        // 履歴の重み（9.3）。コマンドバーからの入力のあとのリダイレクトは、入力の重みのままにする
        if isMainFrame {
            switch action.navigationType {
            case .linkActivated, .formSubmitted, .formResubmitted: pendingWeight[id] = HistoryWeight.link
            case .reload, .backForward: pendingWeight[id] = HistoryWeight.minor
            default: if pendingWeight[id] == nil { pendingWeight[id] = HistoryWeight.minor }
            }
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let policy = Self.responsePolicy(contentDisposition: disposition, canShowMIMEType: response.canShowMIMEType)
        guard policy == .download else { return policy }
        return await downloadResponsePolicy(webView, url: response.response.url, isMainFrame: response.isForMainFrame)
    }

    /// フォームを送り直す移動か。WebKit が送り直しとするもの（POST の結果の再読み込み・戻る・進む）と、
    /// 戻る・進む・再読み込みで POST を送るもの
    static func isFormResubmission(_ action: WKNavigationAction) -> Bool {
        if action.navigationType == .formResubmitted { return true }
        guard action.request.httpMethod?.uppercased() == "POST" else { return false }
        return action.navigationType == .backForward || action.navigationType == .reload
    }

    /// ブラウザが始めた戻る・進む・再読み込みから、フォームの送り直しの判定までの長さ
    static let formResubmissionTraversalWindow: TimeInterval = 10

    /// 表示中のタブで、フォームを送り直すかを尋ねる。裏のタブでは尋ねずに止める。答えを待つあいだにタブを閉じたら止める。
    /// 尋ねるのは、利用者が始めた戻る・進む・再読み込み（ブラウザの操作か、ページの中の本物のクリック・キー）のときだけ。
    /// ページのスクリプトの `history.back()`・`location.reload()` は尋ねずに止める（別のサイトへ移ったあとに戻らせて、
    /// 前のサイトへの POST を送らせない。繰り返して確認を積ませない）。1 つのタブで尋ねるのは 1 度に 1 つ。
    /// 示すオリジンは、今のページではなく POST の送り先
    private func confirmFormResubmission(_ id: UUID, webView: WKWebView, target: URL?, byBrowser: Bool) async -> Bool {
        guard isDisplayed(id), let view = tabView(of: webView) else {
            logger.notice("裏のタブのフォームの送り直しを止めた")
            return false
        }
        let vamos = webView as? VamosWebView
        guard byBrowser || vamos?.consumeUserAction(.formResubmission) == true else {
            logger.notice("ページが始めたフォームの送り直しを止めた")
            return false
        }
        guard !pendingResubmission.contains(id) else { return false }
        pendingResubmission.insert(id)
        defer { pendingResubmission.remove(id) }
        let answer = await view.ask(.init(
            origin: Self.originKey(target) ?? target?.host() ?? "",
            message: String(localized: "フォームをもう一度送信しますか？"),
            buttons: [String(localized: "キャンセル"), String(localized: "再送信")],
            cancelIndex: 0
        ))
        return answer.button == 1 && tabID(of: webView) == id
    }

    /// ダウンロードになる応答を始めるか。一番上の枠の応答は、ブラウザが始めた移動のものなら、印から 10 分までは裏のタブでも始める。
    /// 枠の応答は、応答の URL ではなく、その移動を始めた枠のオリジンで比べる
    func downloadResponsePolicy(_ webView: WKWebView, url: URL?, isMainFrame: Bool) async -> WKNavigationResponsePolicy {
        guard let id = tabID(of: webView) else { return .cancel }
        let byBrowser = isMainFrame && isTrustedBrowserNavigation(id)
        let from = isMainFrame ? Self.originKey(url) : frameNavigationOrigin(id, url: url)
        let decision = await downloadDecision(id, webView: webView, isMainFrame: isMainFrame, from: from, byBrowserNavigation: byBrowser)
        let (gated, repeated) = gateByUserAction(decision, id: id, webView: webView, byBrowserNavigation: byBrowser)
        return admit(gated, id: id, url: url, repeated: repeated) ? .download : .cancel
    }

    /// 表示中のタブで確認なしに始めると決まったダウンロードを、利用者の操作で数える（9.11）。確認なしに始めるのは、
    /// ブラウザが始めた移動のものと、本物の操作（クリック・キー。`VamosWebView.userActionWindow` 秒まで）1 回につき 1 件だけ。
    /// 同じ操作の 2 件目からと、操作のないものは預かり、すぐにタブに確認を出す（Chrome の「複数のファイルのダウンロード」。
    /// ページが読み込んだだけで、間を空けて何件でも保存させない）。`repeated` は同じ操作の 2 件目以降か（確認の文を変える）
    func gateByUserAction(_ decision: DownloadDecision, id: UUID, webView: WKWebView, byBrowserNavigation: Bool) -> (DownloadDecision, repeated: Bool) {
        // 確認で許した印は、この判定で必ず使い切る（残すと、あとの別のダウンロードが操作なしに通る）
        let confirmed = confirmedFrameDownloads.remove(id) != nil
        guard decision == .allow, isDisplayed(id), !byBrowserNavigation else { return (decision, false) }
        guard let view = webView as? VamosWebView else { return (.deny, false) }
        if confirmed { return (.allow, false) }
        if view.consumeUserAction(.download) { return (.allow, false) }
        let repeated = view.recentUserAction() != nil
        logger.notice("表示中のタブのダウンロードを、利用者の操作 1 回につき 1 件を超えたので預かった")
        return (holdIfRoom(id, webView: webView), repeated)
    }

    /// ダウンロードの扱い（9.11）
    enum DownloadDecision: Equatable {
        /// すぐに始める
        case allow
        /// 預かり、タブを表示したときに聞く（`.download` で受け、保存先を決める前に止めておく）
        case hold
        /// 始めない
        case deny
    }

    /// 決めたことを WebKit への答えにする。預かるときも `.download` で受ける（URL を覚えて取り直すと、POST の書き出しや
    /// 使ったら消える blob: が取れないため）。預かったものは didBecome で結び、保存先を決める前で止めておく
    private func admit(_ decision: DownloadDecision, id: UUID, url: URL?, repeated: Bool = false) -> Bool {
        switch decision {
        case .allow: return true
        case .deny: return false
        case .hold:
            guard let url else { return false }
            pendingHolds[id, default: []].append((url, repeated))
            return true
        }
    }

    /// ダウンロードをすぐに始めてよいか（9.11。`downloadDecision` が `.allow` か）。表示中のタブだけが対象になる。
    /// 一番上の枠からのものは始め、枠の中からは、一番上と同じオリジンは始め、別のオリジンはそのサイトにつきセッションで 1 回聞く
    func allowsDownload(_ id: UUID, webView: WKWebView, isMainFrame: Bool, from origin: String?) async -> Bool {
        await downloadDecision(id, webView: webView, isMainFrame: isMainFrame, from: origin) == .allow
    }

    /// 表示中のタブ：一番上の枠からのものは始め、枠からのものは `allowsFrameDownload`（同じオリジンは始め、別のオリジンは聞く）。
    /// 表示していないタブ：確認なしに始めるのは、ブラウザが始めた一番上の枠の移動の応答（`byBrowserNavigation`。印から 10 分まで）だけ。
    /// ほかはすべて捨てずに預かる（`hold`。1 タブ 3 件まで）。ページが始めた移動（リンクのクリック・フォームの送信を含む。種類によらない）、
    /// 同じオリジンの枠・オリジンが分からない枠。オリジンが分かっていて一番上と違う枠からのものは、尋ねる先の画面がないので断る
    func downloadDecision(_ id: UUID, webView: WKWebView, isMainFrame: Bool, from origin: String?, byBrowserNavigation: Bool = false) async -> DownloadDecision {
        if isDisplayed(id) {
            if isMainFrame { return .allow }
            return await allowsFrameDownload(id, webView: webView, from: origin) ? .allow : .deny
        }
        if isMainFrame {
            return byBrowserNavigation ? .allow : holdIfRoom(id, webView: webView)
        }
        if let origin, origin != Self.originKey(webView.url) { return .deny }
        return holdIfRoom(id, webView: webView)
    }

    /// 預かれるなら預かる。1 タブ 3 件を超えたら断る
    private func holdIfRoom(_ id: UUID, webView: WKWebView) -> DownloadDecision {
        guard tabView(of: webView) != nil, heldDownloadCount(id) < Self.maxHeldDownloads else {
            logger.notice("裏のタブが利用者の操作なしに始めたダウンロードを、預かれる数を超えたので断った")
            return .deny
        }
        return .hold
    }

    /// 表示中のタブの枠からのダウンロード：一番上のページと同じオリジンなら始め、別のオリジンならそのサイトにつきセッションで 1 回聞く
    private func allowsFrameDownload(_ id: UUID, webView: WKWebView, from origin: String?) async -> Bool {
        let top = Self.originKey(webView.url)
        if let top, origin == top, tabView(of: webView) != nil { return true }
        guard let view = tabView(of: webView) else { return false }
        let site = top ?? origin ?? ""
        if allowedDownloadSites.contains(site) { return true }
        let note = origin.flatMap { URL(string: $0)?.host(percentEncoded: true) }.map(Self.embeddedNote(host:))
        let answer = await view.ask(.init(
            origin: origin ?? site,
            note: top == nil ? nil : note,
            message: String(localized: "このページに埋め込まれた部分が、ファイルをダウンロードしようとしています。"),
            buttons: [String(localized: "キャンセル"), String(localized: "ダウンロード")],
            cancelIndex: 0
        ))
        guard answer.button == 1 else { return false }
        allowedDownloadSites.insert(site)
        // 今聞いて利用者が許したので、このダウンロードは操作の数で預からない（2 度目の確認を出さない）
        confirmedFrameDownloads.insert(id)
        return true
    }

    /// 表示できない種類の応答と、添付ファイルとして送られた応答はダウンロードにする（9.11）
    nonisolated static func responsePolicy(contentDisposition: String?, canShowMIMEType: Bool) -> WKNavigationResponsePolicy {
        let disposition = contentDisposition?.lowercased() ?? ""
        if disposition.hasPrefix("attachment") || !canShowMIMEType { return .download }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        guard !holdIfPending(download, url: navigationAction.request.url, in: webView) else { return }
        downloads.add(download, isPrivate: isPrivate, confirmDangerous: dangerousConfirmation(in: webView))
    }

    /// 危ない種類のファイル（DownloadManager.isDangerous）を保存する前に、そのタブで聞く（表示中のタブでも聞く。9.11）。
    /// タブを閉じていたら保存しない
    func dangerousConfirmation(in webView: WKWebView) -> (String) async -> Bool {
        let id = tabID(of: webView)
        let site = Self.originKey(webView.url) ?? ""
        return { [weak self] name in
            guard let self, let id, let view = self.views[id] else { return false }
            let answer = await view.ask(.init(
                origin: site,
                message: Self.dangerousWarning(name),
                buttons: [String(localized: "保存しない"), String(localized: "保存")],
                cancelIndex: 0
            ))
            return answer.button == 1
        }
    }

    static func dangerousWarning(_ name: String) -> String {
        String(localized: "「\(name)」は、開くと Mac の上でコマンドやアプリを動かせる種類のファイルです。信頼できるサイトのものでなければ保存しないでください。")
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        // 預かったものは、確認を出すタブを閉じない
        guard !holdIfPending(download, url: navigationResponse.response.url, in: webView) else { return }
        downloads.add(download, isPrivate: isPrivate, confirmDangerous: dangerousConfirmation(in: webView))
        // ダウンロードの URL を開いただけの空のタブは閉じる（Arc と同じ）。アーカイブには残さない
        if navigationResponse.isForMainFrame, webView.backForwardList.currentItem == nil, let id = tabID(of: webView),
           case .tab? = browser.state.place(of: id) {
            browser.closeTabWhereShown(id, remember: false)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        tabView(of: webView)?.hideError()
        // ブラウザが始めた移動なら、この移動が続くあいだ（リダイレクトを含む）覚える。ほかの移動に替わったら外す
        if let id = tabID(of: webView), let navigation { navigationStarted(id, key: ObjectIdentifier(navigation)) }
    }

    /// 一番上の枠の移動が始まった（`key` はその WKNavigation）。直前の decidePolicyFor で印を使い切って許したものなら覚える
    func navigationStarted(_ id: UUID, key: ObjectIdentifier) {
        browserStartedNavigation[id] = nextBrowserNavigation.removeValue(forKey: id).map { (key, $0) }
    }

    /// 一番上の枠の移動が終わった（確定・失敗）。ブラウザが始めた移動なら外す
    func navigationEnded(_ id: UUID, key: ObjectIdentifier) {
        if browserStartedNavigation[id]?.key == key { browserStartedNavigation[id] = nil }
    }

    private func endBrowserNavigation(_ id: UUID, _ navigation: WKNavigation?) {
        if let navigation { navigationEnded(id, key: ObjectIdentifier(navigation)) }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let id = tabID(of: webView), let url = webView.url else { return }
        tabView(of: webView)?.hideError()
        tabView(of: webView)?.showLink(nil, immediately: true)
        // 前のページの依頼の確認を残さない（新しいページの上で押されて、前のページの依頼が通らないように。N-03）
        tabView(of: webView)?.dismissPromptsForNavigation()
        // 前のページが始めて預かったダウンロードは捨てる
        discardHeldDownloads(id)
        frameNavigationOrigins[id] = nil
        endBrowserNavigation(id, navigation)
        pendingMainOrigin[id] = nil
        uncommittedPopups.remove(id)
        browser.pageCommitted(id, url: url)
        // 確定した時点（新しいページを描く前）で、そのサイトの拡大率に合わせる
        applyStoredZoom(id, webView: webView)
        translator.pageChanged(id)
        // 前のページで打った入力は、移動でなくなる（スクリプトの入らないページへ移ったときも外す）
        (webView as? VamosWebView)?.hasUnsavedInput = false
        passwords.pageChanged(webView)
        lastRecorded[id] = nil
        recordVisit(id, url, weight: pendingWeight.removeValue(forKey: id) ?? HistoryWeight.minor)
        if pendingPost.remove(id) != nil, let item = webView.backForwardList.currentItem,
           postItems[id]?.contains(where: { $0 === item }) != true {
            postItems[id, default: []].append(item)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onPageFinish?(webView)
        if let id = tabID(of: webView) { translator.pageFinished(id, webView: webView) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if let id = tabID(of: webView) {
            pendingMainOrigin[id] = nil
            endBrowserNavigation(id, navigation)
            resetUncommittedURL(id, webView: webView)
        }
        showLoadError(error, in: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if let id = tabID(of: webView) { endBrowserNavigation(id, navigation) }
        showLoadError(error, in: webView)
    }

    /// 一度も確定していないタブ（ページが開いた窓）の移動が失敗・中止した：URL バーの表示を空のページに戻す
    private func resetUncommittedURL(_ id: UUID, webView: WKWebView) {
        guard uncommittedPopups.contains(id), browser.state.tab(id)?.url != URLSchemePolicy.blank else { return }
        browser.pageCommitted(id, url: URLSchemePolicy.blank)
    }

    private func showLoadError(_ error: any Error, in webView: WKWebView) {
        let error = error as NSError
        logger.notice("読み込みの失敗：\(error.domain, privacy: .public) \(error.code, privacy: .public)")
        // 中止と、ポリシーによる中断（ダウンロードへの切り替えなど）はエラーとして出さない
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        // WebKitErrorDomain の 102 は「フレームの読み込みが中断」（ダウンロードへの切り替えなど）
        if (error.domain == WKError.errorDomain || error.domain == "WebKitErrorDomain") && error.code == 102 { return }
        let failingURL = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        tabView(of: webView)?.showError(LoadErrorText.message(for: error, host: failingURL?.host() ?? webView.url?.host())) { [weak webView] in
            guard let webView else { return }
            if let failingURL { webView.load(URLRequest(url: failingURL)) } else { webView.reload() }
        }
    }

    /// ページのプロセスが落ちた（9.4）。表示中なら 1 回だけ読み込み直し、5 分のうちに再び落ちたらエラーを出して止める。裏のタブならアンロードにする
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let id = tabID(of: webView) else { return }
        logger.error("ページのプロセスが終了した")
        let now = now()
        let response = CrashPolicy.response(displayed: isDisplayed(id), recentCrashes: crashes[id] ?? [], now: now)
        switch response {
        case .discard:
            // アンロードで記録も捨てる（選び直して作った新しいページは、落ちた回数を引き継がない）
            discard([id], removeSavedState: false)
        case .showError:
            crashes[id] = CrashPolicy.record(crashes[id] ?? [], now: now)
            tabView(of: webView)?.showError(String(localized: "ページの処理が繰り返し停止しました。")) { [weak webView] in webView?.reload() }
        case .reload:
            crashes[id] = CrashPolicy.record(crashes[id] ?? [], now: now)
            webView.reload()
        }
    }

    /// Basic 認証の確認を出してよいか（9.0、N-03）。表示中のタブで、要求元が一番上のページ（確定したもの、
    /// または一番上の枠で読み込み中の移動先）と同じオリジンのときだけ。別オリジンの枠・部品の認証は聞かずに断る
    /// （信頼したページの上に、埋め込んだ第三者が ID とパスワードの欄を出せないように）
    nonisolated static func authenticationAllowed(challengeOrigin: String?, displayed: Bool, committed: String?, pending: String?) -> Bool {
        guard displayed, let challengeOrigin else { return false }
        return challengeOrigin == committed || challengeOrigin == pending
    }

    /// Basic 認証：要求元のオリジンを示して ID とパスワードを聞く。保存はそのセッション限り（9.0）
    func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest,
              let view = tabView(of: webView) else {
            return (.performDefaultHandling, nil)
        }
        if challenge.previousFailureCount >= 3 { return (.cancelAuthenticationChallenge, nil) }
        let space = challenge.protectionSpace
        let requester = Self.originKey(scheme: space.protocol, host: space.host, port: space.port)
        guard let id = tabID(of: webView),
              Self.authenticationAllowed(challengeOrigin: requester, displayed: isDisplayed(id),
                                         committed: Self.originKey(webView.url), pending: pendingMainOrigin[id]) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let answer = await view.ask(.init(
            origin: requester ?? space.host,
            message: challenge.previousFailureCount > 0 ? String(localized: "ID かパスワードが違います。") : String(localized: "このサイトにログインするには、ID とパスワードが必要です。"),
            fields: [.init(placeholder: "ID", initial: challenge.proposedCredential?.user ?? ""), .init(placeholder: String(localized: "パスワード"), secure: true)],
            buttons: [String(localized: "キャンセル"), String(localized: "ログイン")],
            cancelIndex: 0
        ))
        guard answer.button == 1 else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(user: answer.values[0], password: answer.values[1], persistence: .forSession))
    }

    /// http・https・about・blob 以外のスキームは、要求元と渡す先のアプリを示して確認する。裏のタブからは断る（N-07）。
    /// 利用者の操作（本物のクリック・キーから `VamosWebView.userActionWindow` 秒まで、またはブラウザが始めた移動）のないものは聞かずに断り、
    /// 1 つのタブで出す確認は 1 件まで（重ねて来た依頼は黙って捨てる。操作なしに確認を積み上げさせない。Chrome と同じ）
    private func confirmExternal(_ url: URL, from frame: WKFrameInfo?, in webView: WKWebView, tabID id: UUID, byBrowserNavigation: Bool = false) async {
        guard isDisplayed(id), let view = tabView(of: webView), !pendingExternal.contains(id),
              byBrowserNavigation || (webView as? VamosWebView)?.recentUserAction() != nil,
              let app = appForExternalURL(url) else { return }
        pendingExternal.insert(id)
        defer { pendingExternal.remove(id) }
        let appName = FileManager.default.displayName(atPath: app.path)
        // 始めた枠が分からなければ、一番上のページのオリジンを示す
        let from = frame.map { requester($0, in: webView) } ?? (origin: webView.url.flatMap(Self.text) ?? "", note: nil)
        let answer = await view.ask(.init(
            origin: from.origin,
            note: from.note,
            message: String(localized: "このページが「\(appName)」を開こうとしています。"),
            buttons: [String(localized: "キャンセル"), String(localized: "開く")],
            cancelIndex: 0
        ))
        if answer.button == 1 { openExternalURL(url) }
    }
}

// MARK: - WKUIDelegate

extension TabRuntime: WKUIDelegate {
    /// ページが開く窓は、同じ Space の新しいタブにする。渡された設定で作り、開いた元との関係（`window.opener`）を保つ（9.0、N-06）。
    /// ただしスクリプトの置き場（WKUserContentController）は窓のものを新しく作る。渡された設定のままだと開いた元と共有し、
    /// 広告ブロックの規則と例外が互いに効いてしまう（9.10）
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let opener = tabID(of: webView), admitsPopup(webView) else { return nil }
        let id = UUID()
        configuration.userContentController = contentController()
        let newView = register(VamosWebView(tabID: id, configuration: configuration))
        livePopups.insert(id)
        // 最初の中身は開いた元が書けるので、要求先が http(s) でなければ開いた元のサイトに合わせておく（移ったら自分の移動の判定で付け直す）
        let target = action.request.url
        // 開いた元も about:blank の窓なら、さらにその開いた元の http(s) のページに合わせる
        applyBlocker(to: newView.webView, url: ["http", "https"].contains(target?.scheme?.lowercased() ?? "") ? target : nearestWebURL(from: opener))
        let background = Self.opensInNewTab(action) && !action.modifierFlags.contains(.shift)
        // 確定するまでは要求先を URL バーに出さない（確定しない間の中身は開いた元が書ける。要求先を出すと偽の URL になる）。
        // 確定したら didCommit が本当の URL にする
        uncommittedPopups.insert(id)
        // ページが開いた窓にも「ブラウザが始めた移動」の印は付けない（9.11。表に出ていればダウンロードはそのまま、裏なら預かる）
        browser.openTab(id: id, url: URLSchemePolicy.blank, origin: .page(opener: opener), select: !background)
        extensions?.tabOpened(id)
        return newView.webView
    }

    /// 本物の操作が見えないまま WebKit が通した窓を、続けて開かせない間
    static let unattributedPopupInterval: TimeInterval = 1

    /// 1 回の操作で開ける窓は 1 枚（9.0）。WebKit は操作のない `window.open` をもともと断る（javaScriptCanOpenWindowsAutomatically が false）が、
    /// 1 回の操作の中の `window.open` は何枚でも通す（実測：本物のクリック 1 回で 2 枚、callAsyncJavaScript で 10 枚）。
    /// 本物の操作（クリック・キー）が見えるときは、その操作ごとに 1 枚。見えないとき（WebKit は操作によるものとして通した）は 1 秒に 1 枚
    private func admitsPopup(_ webView: WKWebView) -> Bool {
        guard let view = webView as? VamosWebView else { return false }
        let now = Date()
        if view.recentUserAction(now: now) != nil {
            guard view.consumeUserAction(.popup, now: now) else {
                logger.notice("1 回の操作で 2 枚目の窓を開こうとしたので断った")
                return false
            }
            // 操作で開いた窓も時刻を残す（その操作が 5 秒を過ぎた直後に、操作の見えない窓として続けて開かせない）
            view.lastPopup = now
            return true
        }
        if let last = view.lastPopup, now.timeIntervalSince(last) < Self.unattributedPopupInterval {
            logger.notice("続けて窓を開こうとしたので断った")
            return false
        }
        view.lastPopup = now
        return true
    }

    /// `window.close()` はそのタブを閉じ、開いた元のタブへ戻る
    func webViewDidClose(_ webView: WKWebView) {
        guard let id = tabID(of: webView) else { return }
        browser.pageRequestedClose(id)
    }

    // JS のダイアログはタブの中に出し、先頭にオリジンを示す。裏のタブでは出さない（N-07）

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        guard let id = tabID(of: webView), isDisplayed(id), let view = tabView(of: webView) else { return }
        let from = requester(frame, in: webView)
        _ = await view.ask(.init(origin: from.origin, note: from.note, message: message, buttons: ["OK"], cancelIndex: 0))
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard let id = tabID(of: webView), isDisplayed(id), let view = tabView(of: webView) else { return false }
        let from = requester(frame, in: webView)
        let answer = await view.ask(.init(origin: from.origin, note: from.note, message: message, buttons: [String(localized: "キャンセル"), "OK"], cancelIndex: 0))
        return answer.button == 1
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        guard let id = tabID(of: webView), isDisplayed(id), let view = tabView(of: webView) else { return nil }
        let from = requester(frame, in: webView)
        let answer = await view.ask(.init(
            origin: from.origin,
            note: from.note,
            message: prompt,
            fields: [.init(placeholder: "", initial: defaultText ?? "")],
            buttons: [String(localized: "キャンセル"), "OK"],
            cancelIndex: 0
        ))
        return answer.button == 1 ? answer.values.first : nil
    }

    /// カメラとマイク（F-15、9.9）。保存した決定があればそれに従い、なければタブの中で聞く。
    /// 表示中でないタブからの要求は聞かずに断る。埋め込み（別オリジンの枠）からの要求は毎回聞き、保存しない。
    /// Swift の async 版の名前はこれ（`requestMediaCapturePermissionFor` にすると WebKit から呼ばれない。WebKitDelegateTests で確かめる）
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        guard let id = tabID(of: webView), isDisplayed(id), let view = tabView(of: webView),
              let profileID = browser.state.profileID(ofTab: id) else { return .deny }
        let kinds: [SitePermission.Kind]
        switch type {
        case .camera: kinds = [.camera]
        case .microphone: kinds = [.microphone]
        case .cameraAndMicrophone: kinds = [.camera, .microphone]
        @unknown default: return .deny
        }
        let requester = Self.text(origin)
        // 一番上の枠からの、トップのページと同じオリジンの要求だけ、決定を保存して次から使う。
        // WebKit は `origin` に一番上のオリジンを渡すことがあるため、要求した枠（`frame`）でも確かめる（9.9）
        let remember = frame.isMainFrame && webView.url.flatMap(Self.text) == requester && Self.text(frame.securityOrigin) == requester
        if remember {
            switch browser.permission(profileID: profileID, origin: requester, kinds: kinds) {
            case .allow: return .grant
            case .deny: return .deny
            case .ask: break
            }
        }
        let what = L10n.list(kinds.map(\.label))
        let from = self.requester(frame, in: webView)
        let answer = await view.ask(.init(
            origin: from.origin,
            note: from.note,
            message: String(localized: "\(what)の使用を求めています。") + (remember ? "" : String(localized: "\n埋め込まれたページからの要求なので、決定は保存しません。")),
            buttons: [String(localized: "許可しない"), String(localized: "許可")],
            cancelIndex: 0
        ))
        // 答えずに取り下げた（タブを閉じたなど）ときは、保存せずに断る
        guard let button = answer.button else { return .deny }
        let allowed = button == 1
        if remember { browser.setPermission(profileID: profileID, origin: requester, kinds: kinds, decision: allowed ? .allow : .deny) }
        return allowed ? .grant : .deny
    }

    /// ファイル選択：macOS の選択画面を出す（9.0）
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        guard let window = webView.window else { return nil }
        let response = await panel.beginSheetModal(for: window)
        return response == .OK ? panel.urls : nil
    }

    // ページの `window.print()`（F-01）。公開の受け口はないので、WebKit の非公開の受け口（WKUIDelegatePrivate）で受ける。
    // macOS 26 の WebKit は、完了のブロックを取る方があればそちらを呼ぶ（WebKitDelegateTests で確かめる）。古い方も置いておく

    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func webView(_ webView: WKWebView, printFrame frame: AnyObject?, pdfFirstPageSize size: CGSize, completionHandler: @escaping () -> Void) {
        pagePrintRequested(webView)
        // 印刷の画面はシートで出すので、ページは待たせない（待たせると、ページを描くのに WebKit のプロセスが要り、止まる）
        completionHandler()
    }

    @objc(_webView:printFrame:)
    func webView(_ webView: WKWebView, printFrame frame: AnyObject?) {
        pagePrintRequested(webView)
    }

    /// 続けて印刷の画面を出させない間（ページが `window.print()` を繰り返しても、画面を積み上げない）
    static let pagePrintInterval: TimeInterval = 5
    /// 印刷の依頼を、利用者の操作によるものとみなす、クリック・キーからの秒数
    static let pagePrintGestureWindow: TimeInterval = 10

    /// 表示中のタブで、そのウィンドウにシートが出ていなく、少し前に出していないときだけ、印刷の画面をシートで出す。裏のタブからは出さない
    private func pagePrintRequested(_ webView: WKWebView) {
        guard let id = tabID(of: webView), isDisplayed(id), let window = webView.window, window.attachedSheet == nil else { return }
        let now = now()
        lastPagePrint = lastPagePrint.filter { now.timeIntervalSince($0.value) < Self.pagePrintInterval }
        guard lastPagePrint[id] == nil else { return }
        // 本物のクリック・キーの直後でない印刷は、タブごとに 1 度だけ（閉じても出し直し続けるページを止める。読み込み直しでも戻さない）
        let recentInput = (webView as? VamosWebView)?.lastUserInput.map { now.timeIntervalSince($0) <= Self.pagePrintGestureWindow } ?? false
        if !recentInput {
            guard !unpromptedPrintUsed.contains(id) else { return }
            unpromptedPrintUsed.insert(id)
        }
        lastPagePrint[id] = now
        let operation = webView.printOperation(with: .shared)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

}

extension TabRuntime {
    /// ページの右クリックの「画像をダウンロード」「リンク先のファイルをダウンロード」。利用者が選んだものなので、確認なしに
    /// ダウンロードの一覧へ渡す（9.11）。受け手を付けないと WebKit は保存先を決められず止めてしまう。
    /// 非公開の受け口で、WebKit は移動の委譲先（navigationDelegate。WKNavigationDelegatePrivate）に尋ねる。
    /// TabRuntime は移動と画面の両方の委譲先なので届く。委譲先を分けるときは、移動の側に置くこと
    @objc(_webView:contextMenuDidCreateDownload:)
    func webView(_ webView: WKWebView, contextMenuDidCreateDownload download: WKDownload) {
        downloads.add(download, isPrivate: isPrivate, confirmDangerous: dangerousConfirmation(in: webView))
    }
}

/// 読み込みの失敗を、何が起きて何をすればよいかの文にする（9.4）
enum LoadErrorText {
    static func message(for error: NSError, host: String?) -> String {
        let site = host.map { "\($0) " } ?? ""
        guard error.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch error.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed:
            return String(localized: "インターネットに接続されていません。接続を確かめてから、再読み込みしてください。")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return site.isEmpty ? String(localized: "サーバーが見つかりませんでした。アドレスに誤りがないか確かめてください。") : String(localized: "\(site)が見つかりませんでした。アドレスに誤りがないか確かめてください。")
        case NSURLErrorCannotConnectToHost:
            return String(localized: "\(site)に接続できませんでした。サーバーが止まっているか、接続を受け付けていません。")
        case NSURLErrorTimedOut:
            return String(localized: "\(site)から応答がありませんでした。しばらくしてから再読み込みしてください。")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired:
            // 証明書の問題を回避して開く手段は設けない（N-11）
            return String(localized: "\(site)と安全に接続できませんでした。証明書に問題があるため、このページは開けません。")
        case NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return String(localized: "安全でない接続（http）のため開けませんでした。")
        case NSURLErrorBadURL, NSURLErrorUnsupportedURL:
            return String(localized: "アドレスの形が正しくないため開けませんでした。")
        default:
            return error.localizedDescription
        }
    }
}
