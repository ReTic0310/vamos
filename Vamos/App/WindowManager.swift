import AppKit

/// 開いているウィンドウの一覧（9.16、9.17）。ふだんのウィンドウは Browser の `windows` と 1 対 1 で、
/// プライベートウィンドウはそれぞれ自分の PrivateSession を持つ。
/// タブの実行環境（TabRuntime）やダウンロードからの知らせは 1 か所で受けて、関わるウィンドウへ配る
@MainActor
final class WindowManager {
    let session: AppSession
    let favicons: FaviconStore
    private(set) var controllers: [MainWindowController] = []
    private var privateSessions: [ObjectIdentifier: PrivateSession] = [:]
    /// 前に来た順（最後が最新）
    private var keyOrder: [ObjectIdentifier] = []
    /// ウィンドウを画面に出すか（テストでは出さない）
    var showsWindows = true
    /// 終了の途中（ウィンドウが閉じても、Browser の一覧からは外さない。次の起動で戻す）
    var isTerminating = false
    /// 状態が変わった（設定のウィンドウを描き直す）
    var onChanged: (() -> Void)?
    /// 拡張機能が変わった（管理の画面を描き直す）
    var onExtensionsChanged: (() -> Void)?

    private var browser: Browser { session.browser }
    private var runtime: TabRuntime { session.runtime }

    init(session: AppSession, favicons: FaviconStore) {
        self.session = session
        self.favicons = favicons
        connect(runtime, isPrivate: false)
        runtime.onPageFinish = { [weak favicons] in favicons?.pageDidFinish($0) }
        favicons.onUpdate = { [weak self] in self?.normalControllers.forEach { $0.render() } }
        session.onChanged = { [weak self] in
            self?.normalControllers.forEach { $0.render() }
            self?.onChanged?()
        }
        // ふだんのダウンロードの一覧（プライベートウィンドウは自分の一覧を持つ。9.17）
        // 拡張機能が変わったら、URL バーのボタンを描き直す（拡張機能の設計書 3.2）
        session.extensions.windows = self
        session.extensions.onChange = { [weak self] in
            self?.normalControllers.forEach { $0.updateExtensions() }
            self?.onExtensionsChanged?()
        }
        runtime.downloads.onChange = { [weak self] in self?.normalControllers.forEach { $0.downloadsChanged() } }
        runtime.downloads.onNotice = { [weak self] text in
            let key = self?.keyController
            ((key?.isPrivate == false ? key : nil) ?? self?.normalControllers.first)?.showNotice(text)
        }
        // 通知を押したら、そのタブを表示しているウィンドウ（なければ前のウィンドウ）で表示する（9.8）
        runtime.notifications.onActivateTab = { [weak self] id in self?.activateTab(id) }
        // プライベートのタブは使い方として覚えない（9.17）。プライベートのタブはふだんの Browser に入らないが、念のため見る
        session.routing.isPrivateTab = { [weak self] id in
            self?.privateSessions.values.contains { $0.browser.state.tab(id) != nil } ?? false
        }
    }

    /// あるタブの実行環境からの知らせを、そのタブを持つウィンドウへ配る
    private func connect(_ runtime: TabRuntime, isPrivate: Bool) {
        // runtime 自身は捕まえない（プライベートのものは、閉じたら手放す）
        let runtimeID = ObjectIdentifier(runtime)
        let targets: () -> [MainWindowController] = { [weak self] in self?.controllers.filter { $0.runtimeID == runtimeID } ?? [] }
        runtime.onFullscreenChange = { id, on in targets().forEach { $0.pageFullscreenChanged(id, on) } }
        runtime.onNavigationStateChange = { id in targets().forEach { $0.navigationStateChanged(id) } }
        runtime.onAudioChange = { _ in targets().forEach { $0.render() } }
        runtime.translator.onChange = { id in targets().forEach { $0.translatorChanged(id) } }
        runtime.onZoomChange = { id, _ in targets().forEach { $0.zoomChanged(id) } }
        runtime.translator.onNotice = { [weak self] text in
            let key = self?.keyController
            (targets().first { $0 === key } ?? targets().first)?.showNotice(text)
        }
    }

    // MARK: - 一覧

    var normalControllers: [MainWindowController] { controllers.filter { !$0.isPrivate } }

    /// 最後に前に来たウィンドウ（見えているもの）
    var frontController: MainWindowController? {
        if let key = NSApp.keyWindow, let controller = controllers.first(where: { $0.window === key }) { return controller }
        for id in keyOrder.reversed() {
            if let controller = controllers.first(where: { ObjectIdentifier($0) == id }), controller.window?.isVisible == true || !showsWindows {
                return controller
            }
        }
        return controllers.last
    }

    /// 前のふだんのウィンドウ（プライベートは除く）
    var frontNormalController: MainWindowController? {
        if let front = frontController, !front.isPrivate { return front }
        for id in keyOrder.reversed() {
            if let controller = normalControllers.first(where: { ObjectIdentifier($0) == id }) { return controller }
        }
        return normalControllers.last
    }

    var keyController: MainWindowController? { frontController }

    func controller(for windowID: UUID) -> MainWindowController? {
        normalControllers.first { $0.windowID == windowID }
    }

    // MARK: - 開く

    /// 前回のウィンドウを、それぞれの Space・選択・位置で戻す。最後に使ったウィンドウを前にする
    /// `transparent` なら、窓を透明にして出す（初めての起動で、案内を描き終えてから `reveal()` で見せる）
    func restoreWindows(transparent: Bool = false) {
        let focused = browser.focusedWindowID
        let ids = browser.state.windows.map(\.id).filter { $0 != focused } + (focused.map { [$0] } ?? [])
        for id in ids {
            let controller = makeController(windowID: id)
            if transparent { controller.window?.alphaValue = 0 }
            show(controller)
        }
        if let focused { browser.focusWindow(focused) }
    }

    /// 透明にして出した窓を見せる
    func reveal() {
        for controller in controllers { controller.window?.alphaValue = 1 }
    }

    /// ⌘N：新しいウィンドウ。最後に使った Space を表示し、ほかのウィンドウのタブは選ばない（9.16）
    @discardableResult
    func newWindow() -> MainWindowController {
        let previous = frontNormalController?.window
        let id = browser.openWindow()
        let controller = makeController(windowID: id)
        if browser.window(id)?.frame == nil { controller.cascade(from: previous) }
        show(controller)
        return controller
    }

    /// ⌘⇧N：プライベートウィンドウ（9.17）
    @discardableResult
    func newPrivateWindow() -> MainWindowController {
        let previous = frontController?.window
        let main = browser
        let privateSession = PrivateSession(main: runtime, iconDirectory: session.store.directory) { [weak main] in main?.state.profiles.first?.id }
        let controller = MainWindowController(browser: WindowBrowser(model: privateSession.browser, windowID: privateSession.windowID),
                                              runtime: privateSession.runtime, favicons: privateSession.favicons, history: session.history,
                                              isPrivate: true)
        privateSessions[ObjectIdentifier(controller)] = privateSession
        privateSession.onChanged = { [weak controller] in controller?.render() }
        privateSession.favicons.onUpdate = { [weak controller] in controller?.render() }
        // プライベートのダウンロードは、このウィンドウの一覧にだけ出す（9.17）
        privateSession.runtime.downloads.onChange = { [weak controller] in controller?.downloadsChanged() }
        privateSession.runtime.downloads.onNotice = { [weak controller] text in controller?.showNotice(text) }
        connect(privateSession.runtime, isPrivate: true)
        register(controller)
        controller.cascade(from: previous)
        show(controller)
        return controller
    }

    private func makeController(windowID: UUID) -> MainWindowController {
        let controller = MainWindowController(browser: WindowBrowser(model: browser, windowID: windowID), runtime: runtime,
                                              favicons: favicons, history: session.history)
        register(controller)
        return controller
    }

    private func register(_ controller: MainWindowController) {
        controller.onClose = { [weak self] in self?.closed($0) }
        controller.onBecomeKey = { [weak self] controller in
            guard let self else { return }
            let id = ObjectIdentifier(controller)
            self.keyOrder.removeAll { $0 == id }
            self.keyOrder.append(id)
            if !controller.isPrivate { self.session.extensions.windowFocused(controller.windowID) }
        }
        controllers.append(controller)
        keyOrder.append(ObjectIdentifier(controller))
    }

    private func show(_ controller: MainWindowController) {
        guard showsWindows else { return }
        controller.showWindow(nil)
    }

    /// ウィンドウが閉じた。ふだんのウィンドウは Browser の一覧から外す（タブは閉じない）。プライベートは中身を捨てる
    private func closed(_ controller: MainWindowController) {
        controllers.removeAll { $0 === controller }
        keyOrder.removeAll { $0 == ObjectIdentifier(controller) }
        controller.onClose = nil
        controller.onBecomeKey = nil
        if !controller.isPrivate { session.extensions.windowClosed(controller.windowID) }
        if controller.isPrivate {
            privateSessions.removeValue(forKey: ObjectIdentifier(controller))?.close()
        } else if !isTerminating {
            browser.closeWindow(controller.windowID)
        }
    }

    /// プライベートの中身（テスト用）
    func privateSession(of controller: MainWindowController) -> PrivateSession? {
        privateSessions[ObjectIdentifier(controller)]
    }

    // MARK: - 外から開くもの

    /// ほかのアプリが開いたリンクを開くウィンドウ。前のふだんのウィンドウで、なければ新しく開く。プライベートには開かない（9.17）。
    /// 振り分けの決まりを足すときは、ここだけを変える
    func windowForExternalLinks() -> MainWindowController {
        frontNormalController ?? newWindow()
    }

    /// ほかのアプリが開いた `http`・`https` の URL（F-19）。前のふだんのウィンドウで、外部リンクの振り分け（9.15）が決めた Space の
    /// 新しいタブで開く。振り分けないときは、そのウィンドウの今の Space
    func openExternal(_ urls: [URL], source: String? = nil) async {
        let first = windowForExternalLinks()
        let windowID = first.windowID
        // 判定（最大 1.5 秒）の間にほかのウィンドウが前に来ても、開くのは最初に決めたウィンドウ。
        // ただしその間に閉じられていたら、開く直前に決め直す（閉じたウィンドウに開かない）
        var target: MainWindowController?
        await session.routing.open(urls, source: source, current: first.model.activeSpace.id) { [weak self] in
            guard let self else { return }
            let controller = self.normalControllers.first { $0.windowID == windowID } ?? self.windowForExternalLinks()
            controller.model.focus()
            target = controller
        }
        guard let controller = target ?? normalControllers.first(where: { $0.windowID == windowID }) else { return }
        show(controller)
    }

    /// 通知を押した：そのタブを表示しているウィンドウ、なければ前のふだんのウィンドウ（なければ新しく）で表示する
    func activateTab(_ id: UUID) {
        let controller = browser.window(showing: id).flatMap(controller(for:)) ?? frontNormalController ?? newWindow()
        controller.model.focus().reveal(id)
        show(controller)
        if showsWindows { NSApp.activate() }
    }

    /// Dock のアイコン：隠したウィンドウを出す。1 つもなければ開く（10.1）
    func reopen() {
        if let controller = frontController {
            show(controller)
        } else {
            newWindow()
        }
    }

    /// 終了とスリープの前：ふだんのウィンドウの位置を書き留める
    func recordFrames() {
        normalControllers.forEach { $0.recordFrame() }
    }
}
