import AppKit
import WebKit

/// ただ 1 つのウィンドウ（10.1）。左のサイドバーと右の Web 表示で構成する。
/// タイトルバーは隠し、信号機のボタンはサイドバーの左上に来る（サイドバーと一緒に出入りする）。
/// メニューの動作（8.2）の多くはここで受けて、Browser か表示中の WebView へ渡す。
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private let browser: Browser
    private let runtime: TabRuntime
    private let favicons: FaviconStore
    private let root = RootView()
    private let sidebar: SidebarView
    private let webContainer = WebContainerView()
    private let edge = EdgeView()
    private let toast = Toast()
    private var commandBar: CommandBarView?

    private var sidebarLeading: NSLayoutConstraint!
    private var sidebarTop: NSLayoutConstraint!
    private var sidebarBottom: NSLayoutConstraint!
    private var sidebarWidth: NSLayoutConstraint!
    private var webLeading: NSLayoutConstraint!
    /// 非固定のとき、重ねて出しているか
    private var isFloatingShown = false
    private var hideTask: Task<Void, Never>?
    private var lastDomain: String?

    init(browser: Browser, runtime: TabRuntime, favicons: FaviconStore) {
        self.browser = browser
        self.runtime = runtime
        self.favicons = favicons
        self.sidebar = SidebarView(browser: browser, favicons: favicons)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 640, height: 400)
        window.center()
        window.setFrameAutosaveName("MainWindow")
        super.init(window: window)
        window.delegate = self
        buildContent()
        layoutSidebar(animated: false)
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildContent() {
        guard let window else { return }
        root.wantsLayer = true
        root.onAppearanceChange = { [weak self] in self?.render() }
        for view in [webContainer, sidebar, edge, toast] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        let margin = Theme.margin
        sidebarLeading = sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor)
        sidebarTop = sidebar.topAnchor.constraint(equalTo: root.topAnchor)
        sidebarBottom = sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: browser.state.settings.sidebarWidth)
        webLeading = webContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor)
        NSLayoutConstraint.activate([
            sidebarLeading, sidebarTop, sidebarBottom, sidebarWidth, webLeading,
            webContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: margin),
            webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -margin),
            edge.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            edge.topAnchor.constraint(equalTo: root.topAnchor),
            edge.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            edge.widthAnchor.constraint(equalToConstant: 6),
            toast.centerXAnchor.constraint(equalTo: webContainer.centerXAnchor),
            toast.topAnchor.constraint(equalTo: webContainer.topAnchor, constant: 10),
        ])
        window.contentView = root

        sidebar.onNewTab = { [weak self] in self?.newTab(nil) }
        sidebar.onEditURL = { [weak self] in self?.editURL(nil) }
        sidebar.onResize = { [weak self] width, done in
            guard let self else { return }
            let width = min(400, max(200, width))
            self.sidebarWidth.constant = width
            if !self.browser.state.settings.sidebarPinned { self.layoutSidebar(animated: false) }
            if done { self.browser.setSidebarWidth(width) }
        }
        edge.onEnter = { [weak self] in self?.showFloatingSidebar() }
        sidebar.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    // MARK: - 描画

    /// Browser の状態に合わせて描き直す
    func render() {
        guard let window else { return }
        // 色はサイドバーの背景の色味と、Web 表示の周りの余白にだけ使う（9.2）
        let background = Theme.background(browser.activeSpace.color, root.effectiveAppearance)
        root.layer?.backgroundColor = background.cgColor
        sidebar.layer?.backgroundColor = browser.state.settings.sidebarPinned ? nil : background.cgColor
        if browser.state.settings.sidebarPinned != (webLeading.constant > Theme.margin) {
            layoutSidebar(animated: true)
        }
        sidebar.render()
        // 選んでいるタブがなければ何も載せず、Space の色の面だけを出す（9.0）
        webContainer.show(browser.selectedTabID.flatMap(runtime.view(for:)))
        window.backgroundColor = background
        announceDomainIfHidden()
    }

    private var currentWebView: VamosWebView? {
        browser.selectedTabID.flatMap(runtime.webView(for:))
    }

    // MARK: - サイドバーの固定と非固定（9.1）

    /// 固定のときは Web 表示の領域を実際に狭める。非固定のときは隠し、左端に寄せると重ねて出す
    private func layoutSidebar(animated: Bool) {
        let pinned = browser.state.settings.sidebarPinned
        let width = sidebarWidth.constant
        let margin = Theme.margin
        sidebar.wantsLayer = true
        // 重ねて出すときは窓の左端に付け、右側の角だけを丸める
        sidebar.layer?.cornerRadius = pinned ? 0 : Theme.webCornerRadius
        sidebar.layer?.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        sidebar.layer?.cornerCurve = .continuous
        sidebar.shadow = pinned ? nil : {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 12
            return shadow
        }()
        let changes = { [self] in
            webLeading.animator().constant = pinned ? width : margin
            sidebarTop.animator().constant = pinned ? 0 : margin
            sidebarBottom.animator().constant = pinned ? 0 : -margin
            sidebarLeading.animator().constant = pinned || isFloatingShown ? 0 : -(width + 20)
            root.layoutSubtreeIfNeeded()
        }
        if animated { Theme.animate(Theme.slide, changes) } else { changes() }
        setTrafficLightsHidden(!pinned && !isFloatingShown)
    }

    private func setTrafficLightsHidden(_ hidden: Bool) {
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window?.standardWindowButton(button)?.isHidden = hidden
        }
    }

    private func showFloatingSidebar() {
        // ページが全画面のあいだは出さない
        guard !browser.state.settings.sidebarPinned, !isFloatingShown, !runtime.isFullscreen(browser.selectedTabID) else { return }
        hideTask?.cancel()
        isFloatingShown = true
        layoutSidebar(animated: true)
    }

    private func hideFloatingSidebar() {
        guard isFloatingShown else { return }
        isFloatingShown = false
        layoutSidebar(animated: true)
    }

    override func mouseEntered(with event: NSEvent) {
        hideTask?.cancel()
    }

    /// 離れたら少し待って隠す（メニューやドラッグの最中は隠さない）
    override func mouseExited(with event: NSEvent) {
        guard !browser.state.settings.sidebarPinned else { return }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, NSEvent.pressedMouseButtons == 0, self.commandBar == nil,
                  let window = self.window else { return }
            // ポインタがまだサイドバーか左端にあれば隠さない
            let point = self.root.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if self.sidebar.frame.union(self.edge.frame).contains(point) { return }
            self.hideFloatingSidebar()
        }
    }

    @objc func toggleSidebarPinned(_ sender: Any?) {
        isFloatingShown = false
        browser.setSidebarPinned(!browser.state.settings.sidebarPinned)
        layoutSidebar(animated: true)
        render()
    }

    // MARK: - ドメインの通知（10.2）

    /// サイドバーを隠しているあいだは、登録可能なドメインが変わるたびに、Web 表示の上端へ 2.5 秒だけ出す
    private func announceDomainIfHidden() {
        let url = browser.selectedTab?.url
        let host = url?.host(percentEncoded: true)
        let domain = host.map { PublicSuffixList.shared.registrableDomain(of: $0) ?? $0 }
        defer { lastDomain = domain }
        let hidden = !browser.state.settings.sidebarPinned && !isFloatingShown
        guard hidden, domain != nil, domain != lastDomain else { return }
        toast.show(DomainPill.text(for: url), for: 2.5)
    }

    /// ページが全画面に入ったときは「（ドメイン）が全画面で表示中。Esc で解除」を 3 秒だけ出す
    func pageFullscreenChanged(_ id: UUID, _ isFullscreen: Bool) {
        guard isFullscreen, id == browser.selectedTabID else { return }
        if isFloatingShown { hideFloatingSidebar() }
        let host = browser.selectedTab?.url.host(percentEncoded: true) ?? ""
        let domain = PublicSuffixList.shared.registrableDomain(of: host) ?? host
        FullscreenNotice.show("\(domain) が全画面で表示中。Esc で解除", for: 3)
    }

    // MARK: - コマンドバー（F-04）

    private func showCommandBar(_ mode: CommandBarView.Mode) {
        commandBar?.close()
        let bar = CommandBarView(browser: browser, favicons: favicons, mode: mode)
        bar.frame = root.bounds
        bar.autoresizingMask = [.width, .height]
        bar.onClose = { [weak self, weak bar] in
            guard let self, self.commandBar === bar else { return }
            self.commandBar = nil
            // 閉じたら、表示中のページへフォーカスを戻す
            if let webView = self.currentWebView { self.window?.makeFirstResponder(webView) }
        }
        root.addSubview(bar)
        commandBar = bar
        bar.focus()
    }

    @objc func newTab(_ sender: Any?) {
        showCommandBar(.newTab)
    }

    @objc func editURL(_ sender: Any?) {
        guard let id = browser.selectedTabID else { return showCommandBar(.newTab) }
        showCommandBar(.currentTab(id))
    }

    // MARK: - タブ（F-02）

    @objc func closeTab(_ sender: Any?) {
        // コマンドバーを開いているときの ⌘W は、コマンドバーを閉じるだけにする
        if let commandBar { return commandBar.close() }
        browser.closeSelectedTab()
    }

    @objc func selectNextTab(_ sender: Any?) { browser.selectAdjacentTab(offset: 1) }
    @objc func selectPreviousTab(_ sender: Any?) { browser.selectAdjacentTab(offset: -1) }

    @objc func selectTabAtIndex(_ sender: NSMenuItem) {
        browser.selectTab(atIndex: sender.tag)
    }

    // MARK: - ページ（F-01）

    @objc func goBack(_ sender: Any?) { currentWebView?.goBack() }
    @objc func goForward(_ sender: Any?) { currentWebView?.goForward() }
    @objc func reloadPage(_ sender: Any?) { currentWebView?.reload() }
    @objc func stopLoading(_ sender: Any?) { currentWebView?.stopLoading() }

    /// 拡大縮小はタブごとに変え、保存しない（9.0）
    private static let zoomSteps: [CGFloat] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    @objc func zoomIn(_ sender: Any?) {
        guard let webView = currentWebView else { return }
        webView.pageZoom = Self.zoomSteps.first { $0 > webView.pageZoom + 0.001 } ?? webView.pageZoom
    }

    @objc func zoomOut(_ sender: Any?) {
        guard let webView = currentWebView else { return }
        webView.pageZoom = Self.zoomSteps.last { $0 < webView.pageZoom - 0.001 } ?? webView.pageZoom
    }

    @objc func actualSize(_ sender: Any?) { currentWebView?.pageZoom = 1 }

    @objc func printPage(_ sender: Any?) {
        guard let webView = currentWebView, let window else { return }
        let operation = webView.printOperation(with: .shared)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    @objc func copyURL(_ sender: Any?) {
        guard let url = currentWebView?.url ?? browser.selectedTab?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    // MARK: - パスワードの自動入力（F-08）

    /// Apple パスワードのパネルを、入力中の欄に出す（9.7）。非公開 API（4.3）
    /// macOS の更新でこの API が消えたら、呼ばずに項目を押せなくする（P-6）。代替はパスワードアプリからのコピーと貼り付け
    private static let passwordsCommand = Selector(("_handleInsertFromPasswordsCommand:"))

    private var canAutofillPassword: Bool {
        guard let webView = currentWebView else { return false }
        return NSApp.target(forAction: Self.passwordsCommand, to: webView, from: nil) != nil
    }

    @objc func autofillPassword(_ sender: Any?) {
        guard let webView = currentWebView, let window, canAutofillPassword else { return }
        if !((window.firstResponder as? NSView)?.isDescendant(of: webView) ?? false) {
            window.makeFirstResponder(webView)
        }
        NSApp.sendAction(Self.passwordsCommand, to: nil, from: nil)
    }

    // MARK: - Chrome で開く（F-09）

    private static let chromeBundleID = "com.google.Chrome"

    private var chromeURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.chromeBundleID)
    }

    @objc func openInChrome(_ sender: Any?) {
        guard let url = currentWebView?.url ?? browser.selectedTab?.url, let chrome = chromeURL else { return }
        NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - Space（F-03）

    @objc func selectNextSpace(_ sender: Any?) { browser.switchSpace(offset: 1) }
    @objc func selectPreviousSpace(_ sender: Any?) { browser.switchSpace(offset: -1) }
    @objc func selectSpaceAtIndex(_ sender: NSMenuItem) { browser.switchSpace(atIndex: sender.tag) }

    @objc func newSpace(_ sender: Any?) {
        if !browser.state.settings.sidebarPinned { showFloatingSidebar() }
        sidebar.showSpaceEditor(nil)
    }

    @objc func editSpace(_ sender: Any?) {
        if !browser.state.settings.sidebarPinned { showFloatingSidebar() }
        sidebar.showSpaceEditor(browser.activeSpace.id)
    }

    @objc func deleteSpace(_ sender: Any?) { sidebar.confirmDeleteSpace(browser.activeSpace.id) }

    // MARK: - 項目（F-02）

    @objc func togglePin(_ sender: Any?) { browser.togglePinSelected() }

    @objc func newFolder(_ sender: Any?) {
        if !browser.state.settings.sidebarPinned { showFloatingSidebar() }
        browser.createFolder()
    }

    // MARK: - メニューの有効・無効

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let webView = currentWebView
        switch item.action {
        case #selector(goBack(_:)): return webView?.canGoBack ?? false
        case #selector(goForward(_:)): return webView?.canGoForward ?? false
        case #selector(stopLoading(_:)): return webView?.isLoading ?? false
        case #selector(reloadPage(_:)), #selector(zoomIn(_:)), #selector(zoomOut(_:)), #selector(actualSize(_:)),
             #selector(printPage(_:)):
            return webView != nil
        case #selector(autofillPassword(_:)): return canAutofillPassword
        case #selector(copyURL(_:)): return browser.selectedTab != nil
        case #selector(closeTab(_:)): return commandBar != nil || browser.selectedTabID != nil
        case #selector(openInChrome(_:)): return browser.selectedTab != nil && chromeURL != nil
        case #selector(togglePin(_:)):
            if case .favorite? = browser.selectedTabID.flatMap(browser.state.place(of:)) { return false }
            return browser.selectedTabID != nil
        case #selector(deleteSpace(_:)): return browser.state.spaces.count > 1
        case #selector(toggleSidebarPinned(_:)):
            item.state = browser.state.settings.sidebarPinned ? .on : .off
            return true
        default: return true
        }
    }

    // MARK: - NSWindowDelegate

    /// 赤いボタンはウィンドウを隠すだけで、アプリは終了しない（10.1）
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}
