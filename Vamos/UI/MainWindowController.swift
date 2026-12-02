import AppKit
import WebKit

/// ただ 1 つのウィンドウ（10.1）。左のサイドバーと右の Web 表示で構成する。
/// タイトルバーは隠し、信号機のボタンはサイドバーの左上に来る。
/// メニューの動作（8.2）の多くはここで受けて、Browser か表示中の WebView へ渡す。
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private let browser: Browser
    private let runtime: TabRuntime
    private let root = NSView()
    private let sidebar: SidebarView
    private let webContainer = WebContainerView()
    private var commandBar: CommandBarView?

    init(browser: Browser, runtime: TabRuntime) {
        self.browser = browser
        self.runtime = runtime
        self.sidebar = SidebarView(browser: browser)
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
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildContent() {
        guard let window else { return }
        root.wantsLayer = true
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        webContainer.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)
        root.addSubview(webContainer)

        let margin: CGFloat = 8
        NSLayoutConstraint.activate([
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: browser.state.settings.sidebarWidth),

            webContainer.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            webContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: margin),
            webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -margin),
        ])
        window.contentView = root
    }

    // MARK: - 描画

    /// Browser の状態に合わせて描き直す
    func render() {
        // 色はサイドバーの背景の色味と、Web 表示の周りの余白にだけ使う（9.2）
        root.layer?.backgroundColor = NSColor(hex: browser.activeSpace.color)?.cgColor
        sidebar.render()
        // 選んでいるタブがなければ何も載せず、Space の色の面だけを出す（9.0）
        webContainer.show(browser.selectedTabID.flatMap(runtime.view(for:)))
    }

    private var currentWebView: VamosWebView? {
        browser.selectedTabID.flatMap(runtime.webView(for:))
    }

    // MARK: - コマンドバー（F-04）

    private func showCommandBar(_ mode: CommandBarView.Mode) {
        commandBar?.close()
        let bar = CommandBarView(browser: browser, mode: mode)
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
