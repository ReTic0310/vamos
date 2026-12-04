import AppKit
import SwiftUI
import WebKit

/// ウィンドウ 1 枚（10.1、9.16）。サイドバーの中身はすべてのウィンドウで共通で、表示する Space・選んでいるタブ・分割・
/// サイドバーの幅と出し方はウィンドウごと（`WindowBrowser` が、このウィンドウから見た状態を返す）。Arc と同じ作り：Space の色の地の上に、左のサイドバーと、角を丸めた Web 表示の板を載せる。
/// タイトルバーは隠し、信号機のボタンはサイドバーの最上段に来る（サイドバーと一緒に出入りする）。
/// メニューの動作（8.2）の多くはここで受けて、Browser か表示中の WebView へ渡す。
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private let browser: WindowBrowser
    private let runtime: TabRuntime
    private let favicons: FaviconStore
    private let history: HistoryStore
    private let root = RootView()
    private let background = ThemeBackgroundView()
    private let sidebar: SidebarView
    private let webContainer = WebContainerView()
    private let urlBar = URLBar()
    /// 左端（隠したサイドバーを出す）と上端（隠した URL バーを出す）
    private let edge = EdgeView()
    private let topEdge = EdgeView()
    private let toast = Toast()
    private let findBar = FindBar()
    /// 検索バーを開いたときのタブ（タブを替えたら閉じる）
    private var findTabID: UUID?
    private var commandBar: CommandBarView?
    /// Space の配色の画面（サイドバーの右に出すカード）
    private var spaceCard: SpaceThemeOverlay?
    /// ライブラリ（サイドバーの位置に広げて出す）
    private var library: LibraryView?
    /// はじめの案内（出ているあいだは、サイドバーや URL バーを端から出さない）
    private var welcome: WelcomeView?
    /// 閉じたフォルダに少し載せると、サイドバーの右に出す中身の一覧
    private(set) lazy var folderPeek: FolderPeekController = {
        let peek = FolderPeekController(root: root, browser: browser, favicons: favicons)
        peek.sidebarFrame = { [weak self] in self?.sidebar.frame ?? .zero }
        peek.canShow = { [weak self] in
            guard let self else { return false }
            return self.welcome == nil && self.commandBar == nil && self.spaceCard == nil && self.library == nil
                && (self.browser.state.settings.sidebarPinned || self.isFloatingShown)
        }
        peek.appearance = { [weak self] in self?.sidebar.effectiveAppearance ?? NSApp.effectiveAppearance }
        // 重ねて出したサイドバーは、一覧を閉じたあとポインタが外にあれば隠す
        peek.onClosed = { [weak self] in self?.scheduleSidebarHide() }
        return peek
    }()

    private var sidebarLeading: NSLayoutConstraint!
    private var sidebarTop: NSLayoutConstraint!
    private var sidebarBottom: NSLayoutConstraint!
    private var sidebarWidth: NSLayoutConstraint!
    private var webLeading: NSLayoutConstraint!
    private var webTop: NSLayoutConstraint!
    private var toolbarConstraints: [NSLayoutConstraint] = []
    private var hoverConstraints: [NSLayoutConstraint] = []
    private var hoverBarTop: NSLayoutConstraint!
    private var toolbarLeading: NSLayoutConstraint!
    private let sidebarWatcher = HoverWatcher()
    private let urlBarWatcher = HoverWatcher()
    /// 非固定のとき、重ねて出しているか
    private var isFloatingShown = false
    /// hover の URL バーを出しているか
    private var isURLBarShown = false
    private var hideTask: Task<Void, Never>?
    /// サイドバーを隠すのを、ポップオーバーが閉じるまで待つ間の見張り
    private var popoverObservers: [NSObjectProtocol] = []
    private var urlBarHideTask: Task<Void, Never>?
    /// 知らせの横の位置。分割のときは操作の対象の側の板の真ん中に寄せる
    private lazy var toastCenter = toast.centerXAnchor.constraint(equalTo: webContainer.centerXAnchor)
    /// 今の配置（変わったときだけ並べ直す）
    private var layoutKey: (pinned: Bool, mode: URLBarMode, floating: Bool, library: Bool)?

    /// プライベートウィンドウ（9.17）
    let isPrivate: Bool
    /// 閉じた（AppDelegate が一覧から外す）
    var onClose: ((MainWindowController) -> Void)?
    /// 前に来た（AppDelegate が、最後に使ったウィンドウを覚える）
    var onBecomeKey: ((MainWindowController) -> Void)?

    var windowID: UUID { browser.windowID }
    /// このウィンドウのタブの実行環境（ふだんのものか、プライベートのものか）
    var runtimeID: ObjectIdentifier { ObjectIdentifier(runtime) }
    var model: WindowBrowser { browser }

    init(browser: WindowBrowser, runtime: TabRuntime, favicons: FaviconStore, history: HistoryStore, isPrivate: Bool = false) {
        self.browser = browser
        self.runtime = runtime
        self.favicons = favicons
        self.history = history
        self.isPrivate = isPrivate
        self.sidebar = SidebarView(browser: browser, favicons: favicons)
        let window = VamosWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // 空のツールバーで、信号機をサイドバーの最上段（高さ 40pt）の真ん中に下ろす
        window.toolbar = NSToolbar(identifier: "main")
        window.toolbarStyle = .unifiedCompact
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 640, height: 400)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        if isPrivate { window.title = String(localized: "プライベート") }
        // 位置と大きさはウィンドウごとに保存する（9.16）。前の版の 1 枚だけのウィンドウは、macOS が覚えていた位置を使う
        if let text = browser.model.window(browser.windowID)?.frame, case let frame = NSRectFromString(text), frame.width >= 200, frame.height >= 200 {
            window.setFrame(frame, display: false)
        } else if !isPrivate, !window.setFrameUsingName("MainWindow") {
            window.center()
        } else if isPrivate {
            window.center()
        }
        super.init(window: window)
        window.delegate = self
        window.onUserEvent = { [weak self] in self?.focusModel() }
        buildContent()
        setUpSwitcher()
        render()
    }

    /// このウィンドウで操作する前に、Browser の今のウィンドウをこれにする
    func focusModel() {
        browser.focus()
    }

    /// 隣のウィンドウと重ならないよう、少しずらして出す
    func cascade(from other: NSWindow?) {
        guard let window, let other else { return }
        let origin = NSPoint(x: other.frame.minX + 24, y: other.frame.maxY - 24)
        window.setFrameTopLeftPoint(origin)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildContent() {
        guard let window else { return }
        root.wantsLayer = true
        root.onAppearanceChange = { [weak self] in self?.render() }
        for view in [background, webContainer, urlBar, findBar, sidebar, edge, topEdge, toast] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        let margin = Theme.margin
        sidebarLeading = sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor)
        sidebarTop = sidebar.topAnchor.constraint(equalTo: root.topAnchor)
        sidebarBottom = sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: browser.state.settings.sidebarWidth)
        webLeading = webContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor)
        webTop = webContainer.topAnchor.constraint(equalTo: root.topAnchor, constant: margin)
        hoverBarTop = urlBar.topAnchor.constraint(equalTo: webContainer.topAnchor, constant: 6)
        toolbarLeading = urlBar.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor)
        toolbarConstraints = [
            toolbarLeading,
            urlBar.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            urlBar.topAnchor.constraint(equalTo: root.topAnchor),
            urlBar.heightAnchor.constraint(equalToConstant: Theme.urlBarHeight),
        ]
        hoverConstraints = [
            // ページのスクロールバーに重ならないよう、左右を少し内側へ
            urlBar.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor, constant: 22),
            urlBar.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor, constant: -22),
            hoverBarTop,
            urlBar.heightAnchor.constraint(equalToConstant: Theme.urlBarHeight),
        ]
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            background.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            background.topAnchor.constraint(equalTo: root.topAnchor),
            background.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebarLeading, sidebarTop, sidebarBottom, sidebarWidth, webLeading, webTop,
            webContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
            webContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -margin),
            edge.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            edge.topAnchor.constraint(equalTo: root.topAnchor),
            edge.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            edge.widthAnchor.constraint(equalToConstant: 6),
            topEdge.leadingAnchor.constraint(equalTo: webContainer.leadingAnchor),
            topEdge.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor),
            topEdge.topAnchor.constraint(equalTo: root.topAnchor),
            topEdge.bottomAnchor.constraint(equalTo: webContainer.topAnchor, constant: 6),
            findBar.trailingAnchor.constraint(equalTo: webContainer.trailingAnchor, constant: -10),
            findBar.topAnchor.constraint(equalTo: webContainer.topAnchor, constant: 10),
            toastCenter,
            toast.topAnchor.constraint(equalTo: webContainer.topAnchor, constant: 10),
        ])
        window.contentView = root
        responderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.firstResponderChanged() }
        }

        sidebar.onNewTab = { [weak self] in self?.newTab(nil) }
        sidebar.onEditSpace = { [weak self] id in self?.showSpaceCard(id) }
        sidebar.onLibrary = { [weak self] in self?.toggleLibrary(.archive) }
        sidebar.onFolderHover = { [weak self] id, anchor in self?.folderPeek.folderHovered(id, anchor: anchor) }
        sidebar.audioState = { [weak self] id in self?.runtime.audioState(of: id) ?? .silent }
        sidebar.onToggleMute = { [weak self] id in self?.runtime.toggleMute(id) }
        // サイドバーのタブを Web 表示の左右の半分へ落とすと並べる（9.13）
        webContainer.canSplit = { [weak self] id in
            guard let self, let current = self.browser.selectedTabID, id != current else { return false }
            return self.browser.state.reachableTabIDs(in: self.browser.activeSpace).contains(id)
        }
        webContainer.onSplitDrop = { [weak self] id, side in
            guard let self, let current = self.browser.selectedTabID else { return }
            // 分割中なら、落とした側を差し替える
            let other = self.browser.displayedSplit.map { side == .left ? $0.rightTabID : $0.leftTabID } ?? current
            guard other != id else { return }
            if side == .left { self.browser.makeSplit(left: id, right: other) } else { self.browser.makeSplit(left: other, right: id) }
        }
        sidebar.onResize = { [weak self] width, done in
            guard let self else { return }
            let width = min(400, max(200, width))
            self.sidebarWidth.constant = width
            if self.browser.state.settings.sidebarPinned { self.webLeading.constant = width }
            if done { self.browser.setSidebarWidth(width) }
        }
        for bar in [sidebar.header.navigation, urlBar.navigation] {
            bar.onBack = { [weak self] in self?.goBack(nil) }
            bar.onForward = { [weak self] in self?.goForward(nil) }
            bar.onReload = { [weak self] in self?.reloadPage(nil) }
            bar.onStop = { [weak self] in self?.stopLoading(nil) }
        }
        sidebar.header.toggle.onClick = { [weak self] in self?.toggleSidebarPinned(nil) }
        urlBar.toggle.onClick = { [weak self] in self?.toggleSidebarPinned(nil) }
        urlBar.onEditURL = { [weak self] in self?.editURL(nil) }
        urlBar.onCopy = { [weak self] in self?.copyURL(nil) }
        findBar.isHidden = true
        sidebar.downloadsButton.downloads = runtime.downloads
        urlBar.onTranslate = { [weak self] in self?.translatePage(nil) }
        urlBar.onExtensionsMenu = { [weak self] anchor in self?.showExtensionsMenu(anchor) }
        urlBar.onExtensionAction = { [weak self] id, anchor in self?.runExtension(id, anchor: anchor) }
        urlBar.extensionMenu = { [weak self] id in self?.extensionContextMenu(id) }
        urlBar.onResetZoom = { [weak self] in self?.actualSize(nil) }
        findBar.onClose = { [weak self] in self?.closeFindBar(focusPage: true) }

        edge.onEnter = { [weak self] in self?.showFloatingSidebar() }
        topEdge.onEnter = { [weak self] in self?.showURLBar() }
        sidebarWatcher.watch(sidebar)
        sidebarWatcher.onEnter = { [weak self] in self?.cancelSidebarHide() }
        sidebarWatcher.onExit = { [weak self] in self?.scheduleSidebarHide() }
        urlBarWatcher.watch(urlBar)
        urlBarWatcher.onEnter = { [weak self] in self?.urlBarHideTask?.cancel() }
        urlBarWatcher.onExit = { [weak self] in self?.scheduleURLBarHide() }
    }

    // MARK: - ほかのウィンドウと共通のものからの知らせ（AppDelegate が配る）

    /// ダウンロードの一覧が変わった
    func downloadsChanged() {
        sidebar.downloadsButton.render()
        if library?.category == .downloads { library?.reload() }
    }

    /// 翻訳の状態が変わった
    func translatorChanged(_ id: UUID) {
        if id == browser.selectedTabID { updateTranslateButton() }
    }

    /// タブの拡大率が変わった
    func zoomChanged(_ id: UUID) {
        if id == browser.selectedTabID { updateZoomBadge() }
    }

    /// 短い知らせ（ダウンロードを始めた、など）
    func showNotice(_ text: String) {
        Theme.apply(palette)
        toast.show(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.labelColor]), for: 2)
    }

    // MARK: - 描画

    /// このウィンドウの Space の配色。色は全体で 1 組（Theme.colors）なので、描く前にこのウィンドウの組へ入れ替える
    private(set) var palette = SpacePalette.make(base: SpaceColor.swatches[0], dark: false)

    /// Browser の状態に合わせて描き直す
    func render() {
        guard let window else { return }
        // 色はサイドバーの地と、Web 表示の周りの余白にだけ使う（9.2）
        let space = browser.activeSpace
        let theme = space.theme ?? SpaceTheme()
        let palette = SpacePalette.make(colors: [space.color] + theme.extra, dark: Self.isDark(theme, in: root.effectiveAppearance),
                                        intensity: theme.intensity, grain: theme.grain)
        self.palette = palette
        (window as? VamosWindow)?.palette = palette
        Theme.apply(palette)
        background.apply(palette)
        if let library {
            library.render()
            if library.category == .archive { library.reload() }
        }
        if let spaceCard {
            if spaceCard.spaceID != browser.state.activeSpaceID { spaceCard.close() } else { spaceCard.needsLayout = true }
        }
        window.backgroundColor = Theme.colors.solid
        applyLayout(animated: layoutKey != nil)
        sidebar.render()
        folderPeek.refresh()
        urlBar.render()
        // 選んでいたタブがほかのウィンドウで閉じられて空になったら、サイドバーを出す（Arc と同じ。【実測 2026-12-03】）
        let selected = browser.selectedTabID
        // 離れるタブの絵を、まだウィンドウに載っているうちに撮る（⌃Tab の一覧。9.18）
        if let outgoing = lastSelectedTabID, outgoing != selected { captureThumbnail(outgoing) }
        if selected == nil, let previous = lastSelectedTabID, browser.state.tab(previous) == nil, !browser.state.settings.sidebarPinned {
            showFloatingSidebar()
        }
        lastSelectedTabID = selected
        // 選んでいるタブがなければ何も載せず、Space の色の面だけを出す（9.0）。分割の片方なら 2 つを並べる（9.13）。
        // 同じタブを選んでいるウィンドウがほかにもあるとき、本物の Web 表示を載せるかは TabDisplay が決め、載せない側は写しを出す（9.16）
        let wanted = browser.displayedSplit.map { [$0.leftTabID, $0.rightTabID] } ?? selected.map { [$0] } ?? []
        var contents: [UUID: NSView] = [:]
        for id in wanted {
            if browser.shows(id), let view = runtime.view(for: id) {
                snapshots[id] = nil
                contents[id] = view
            } else {
                contents[id] = snapshotView(for: id, palette: palette)
            }
        }
        snapshots = snapshots.filter { wanted.contains($0.key) }
        if let split = browser.displayedSplit, let left = contents[split.leftTabID], let right = contents[split.rightTabID] {
            webContainer.show(splitView(left: left, right: right, split: split))
        } else {
            webContainer.show(selected.flatMap { contents[$0] })
            // 分割を出していないあいだは板を持たない。板は載せていたタブの表示を強く持つので、残すと閉じた・アンロードした
            // タブの WebView が生き続け、ページのタイマーや音が止まらない（9.13）
            splitContent = nil
        }
        // 写しのあいだは、URL バーを写したときのまま止める
        urlBar.show(selected.flatMap { snapshots[$0]?.url } ?? browser.selectedTab?.url)
        updateTranslateButton()
        updateZoomBadge()
        updateExtensions()
        findBar.render()
        // 選んでいるタブが変わったときに加え、同じタブでも Web 表示が替わった（アンロードして作り直した、ほかのウィンドウへ移った）ら閉じる。
        // 古い Web 表示を指したまま検索しない
        if !findBar.isHidden, findTabID != browser.selectedTabID || findBar.webView == nil || findBar.webView !== currentWebView {
            closeFindBar(focusPage: false)
        }
        updateNavigation()
        alignToast()
    }

    /// 戻る・進む・再読み込みのボタンを、表示中のタブに合わせる
    func updateNavigation() {
        let webView = currentWebView
        let state = NavigationState(
            canGoBack: webView?.canGoBack ?? false,
            canGoForward: webView?.canGoForward ?? false,
            isLoading: webView?.isLoading ?? false,
            hasPage: webView != nil
        )
        sidebar.header.navigation.update(state)
        urlBar.navigation.update(state)
    }

    /// TabRuntime から：このタブの戻る・進む・読み込みが変わった
    func navigationStateChanged(_ id: UUID) {
        guard id == browser.selectedTabID else { return }
        updateNavigation()
    }

    /// 分割の表示は、分割を出しているあいだだけ 1 つを使い回す（並べ替えのたびに作り直さない）。分割を出さなくなったら手放す
    private var splitContent: SplitContentView?
    /// 分割の板を持っているか（テスト用）
    var holdsSplitContent: Bool { splitContent != nil }
    private var responderObservation: NSKeyValueObservation?

    /// 知らせ（ドメインの札など）を、分割のときは対象の側の板の上に出す
    private func alignToast() {
        guard let split = browser.displayedSplit else { toastCenter.constant = 0; return }
        let width = webContainer.bounds.width
        let usable = max(0, width - SplitContentView.gap)
        let leftWidth = (usable * split.ratio).rounded()
        let center = split.activeSide == .left ? leftWidth / 2 : leftWidth + SplitContentView.gap + (usable - leftWidth) / 2
        toastCenter.constant = center - width / 2
    }

    func windowDidResize(_ notification: Notification) {
        alignToast()
    }

    // MARK: - ⌃Tab の切り替え（9.18）

    let switcher = TabSwitchController()
    private var switcherPanel: TabSwitcherPanel?
    private var thumbnailObserver: NSObjectProtocol?

    private func setUpSwitcher() {
        (window as? VamosWindow)?.keyInterceptor = { [weak self] event in
            guard let self, self.window?.attachedSheet == nil else { return false }
            return self.switcher.handle(event)
        }
        switcher.recent = { [weak self] in
            guard let self else { return ([], false) }
            let ids = self.browser.recentTabs()
            return (ids, self.browser.selectedTabID != nil)
        }
        switcher.willPresent = { [weak self] in
            guard let self, let id = self.browser.selectedTabID else { return }
            self.captureThumbnail(id)
        }
        switcher.present = { [weak self] session in self?.presentSwitcher(session) }
        switcher.dismiss = { [weak self] in self?.dismissSwitcher() }
        switcher.commit = { [weak self] id in
            guard let self else { return }
            self.browser.reveal(id)
            if let webView = self.currentWebView { self.window?.makeFirstResponder(webView) }
        }
    }

    /// そのタブがこのウィンドウに載っていれば、縮小画像を撮る
    private func captureThumbnail(_ id: UUID) {
        guard let webView = runtime.webView(for: id), webView.window === window else { return }
        runtime.thumbnails.capture(id, from: webView)
    }

    private func presentSwitcher(_ session: TabSwitcherSession) {
        let items = session.items.map { id -> TabSwitcherPanel.Item in
            let tab = browser.state.tab(id)
            return TabSwitcherPanel.Item(id: id, title: tab.map { $0.customTitle ?? $0.title } ?? "",
                                         icon: favicons.image(for: tab?.url), thumbnail: runtime.thumbnails.image(for: id))
        }
        let panel: TabSwitcherPanel
        if let switcherPanel {
            panel = switcherPanel
        } else {
            panel = TabSwitcherPanel()
            panel.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(panel, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([
                panel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
                panel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
                panel.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -24),
            ])
            panel.onHover = { [weak self] index in self?.switcher.hover(index) }
            panel.onClick = { [weak self] index in self?.switcher.click(index) }
            switcherPanel = panel
            let thumbnails = runtime.thumbnails
            thumbnailObserver = NotificationCenter.default.addObserver(forName: TabThumbnails.didChange, object: thumbnails, queue: .main) { [weak self] note in
                guard let id = note.userInfo?["id"] as? UUID else { return }
                MainActor.assumeIsolated {
                    guard let image = thumbnails.image(for: id) else { return }
                    self?.switcherPanel?.setThumbnail(image, for: id)
                }
            }
        }
        panel.update(items: items, selection: session.selection, accent: NSColor(hex: palette.solid) ?? .controlAccentColor)
    }

    private func dismissSwitcher() {
        if let thumbnailObserver { NotificationCenter.default.removeObserver(thumbnailObserver) }
        thumbnailObserver = nil
        switcherPanel?.removeFromSuperview()
        switcherPanel = nil
    }

    /// 出している一覧（テスト用）
    var switcherPanelView: TabSwitcherPanel? { switcherPanel }

    /// メニューの「直前のタブ」（キーは ⌃Tab を短く押したときと同じ）
    @objc func selectRecentTab(_ sender: Any?) {
        let ids = browser.recentTabs(limit: 2)
        guard browser.selectedTabID != nil, ids.count == 2 else { return }
        switcher.commit(ids[1])
    }

    // MARK: - ほかのウィンドウが本物を持つタブの写し（9.16）

    /// タブ → 写し。本物がこのウィンドウへ戻ったら捨てる
    private var snapshots: [UUID: TabSnapshotView] = [:]
    /// 前の描画で選んでいたタブ
    private var lastSelectedTabID: UUID?

    private func snapshotView(for id: UUID, palette: SpacePalette) -> TabSnapshotView {
        let view: TabSnapshotView
        if let existing = snapshots[id] {
            view = existing
        } else {
            let webView = runtime.webView(for: id)
            view = TabSnapshotView(tabID: id, url: webView?.url ?? browser.state.tab(id)?.url)
            view.onActivate = { [weak self] in
                guard let self else { return }
                self.browser.claim(id)
                if let webView = self.currentWebView { self.window?.makeFirstResponder(webView) }
            }
            if let webView { view.capture(from: webView) }
            snapshots[id] = view
        }
        view.render(color: NSColor(hex: palette.solid) ?? .windowBackgroundColor)
        return view
    }

    /// 写しを出しているタブ（テスト用）
    var snapshotTabIDs: Set<UUID> { Set(snapshots.keys) }

    private func splitView(left: NSView, right: NSView, split: Split) -> SplitContentView {
        let view: SplitContentView
        if let existing = splitContent {
            existing.setViews(left: left, right: right)
            view = existing
        } else {
            view = SplitContentView(left: left, right: right)
            view.onActivate = { [weak self] side in
                guard let self, let split = self.browser.displayedSplit else { return }
                let id = side == .left ? split.leftTabID : split.rightTabID
                if self.browser.selectedTabID != id { self.browser.selectTab(id) }
            }
            view.onRatioChange = { [weak self] ratio in self?.browser.setSplitRatio(ratio) }
            splitContent = view
        }
        view.ratio = split.ratio
        view.render(active: split.activeSide)
        return view
    }

    /// 表示中のタブの Web 表示（このウィンドウに載せているときだけ）
    private var currentWebView: VamosWebView? {
        guard let id = browser.selectedTabID, let webView = runtime.webView(for: id), webView.window === window else { return nil }
        return webView
    }

    // MARK: - 配置：サイドバーの固定と非固定（9.1）、URL バーの出し方（10.2）

    /// 固定のときは Web 表示の領域を実際に狭める。非固定のときは隠し、左端に寄せると重ねて出す。
    /// URL バーは toolbar なら Web 表示の上に場所を取り、hover なら上端に寄せたときだけページに重ねる
    private func applyLayout(animated: Bool) {
        let settings = browser.state.settings
        // ライブラリを開いている間は、サイドバーを広げて固定し、Web 表示を縮める（Arc と同じ）
        let pinned = settings.sidebarPinned || library != nil
        let mode = settings.urlBar
        let key = (pinned: pinned, mode: mode, floating: isFloatingShown, library: library != nil)
        if let layoutKey, layoutKey == key { return }
        let modeChanged = layoutKey?.mode != mode
        layoutKey = key

        let width = library != nil ? LibraryView.width : CGFloat(settings.sidebarWidth)
        let margin = Theme.margin
        let inset = SidebarView.floatingInset
        sidebar.isFloating = !pinned
        if modeChanged {
            NSLayoutConstraint.deactivate(mode == .toolbar ? hoverConstraints : toolbarConstraints)
            NSLayoutConstraint.activate(mode == .toolbar ? toolbarConstraints : hoverConstraints)
            isURLBarShown = false
        }
        // toolbar は Web 表示の板の幅に合わせ、URL を板の真ん中に置く。隠しているときは窓の左端から
        toolbarLeading.constant = pinned ? 0 : -margin
        urlBar.configure(mode: mode, showsControls: !pinned, leading: 6)
        urlBar.alphaValue = mode == .toolbar || isURLBarShown ? 1 : 0
        urlBar.isHidden = mode == .hover && !isURLBarShown

        let changes = { [self] in
            sidebarWidth.animator().constant = width
            webLeading.animator().constant = pinned ? width : margin
            webTop.animator().constant = mode == .toolbar ? Theme.urlBarHeight : margin
            sidebarTop.animator().constant = pinned ? 0 : inset
            sidebarBottom.animator().constant = pinned ? 0 : -inset
            sidebarLeading.animator().constant = pinned ? 0 : (isFloatingShown ? inset : -(width + 20))
            root.layoutSubtreeIfNeeded()
        }
        if animated { Theme.animate(Theme.slide, changes) } else { changes() }
        hideSystemTrafficLights()
    }

    /// macOS の信号機のボタンは使わない（自前の WindowControls を、サイドバーの最上段と URL バーに置く）
    private func hideSystemTrafficLights() {
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window?.standardWindowButton(type)?.isHidden = true
        }
    }

    private func showFloatingSidebar() {
        // ページが全画面のあいだは出さない
        guard welcome == nil, !browser.state.settings.sidebarPinned, !isFloatingShown, !runtime.isFullscreen(browser.selectedTabID) else { return }
        cancelSidebarHide()
        isFloatingShown = true
        applyLayout(animated: true)
    }

    private func hideFloatingSidebar() {
        guard isFloatingShown else { return }
        isFloatingShown = false
        folderPeek.close()
        applyLayout(animated: true)
    }

    /// 離れたら少し待って隠す（メニューやドラッグの最中は隠さない）
    private func scheduleSidebarHide() {
        guard !browser.state.settings.sidebarPinned, isFloatingShown else { return }
        cancelSidebarHide()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self, !Task.isCancelled, NSEvent.pressedMouseButtons == 0, self.commandBar == nil, self.spaceCard == nil, self.library == nil,
                  let window = self.window else { return }
            // ポインタがまだサイドバーか左端にあれば隠さない
            let point = self.root.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if self.sidebar.frame.union(self.edge.frame).contains(point) { return }
            // フォルダの中身の一覧を出しているあいだは隠さない（閉じたときに決め直す）
            if self.folderPeek.isShown { return }
            // メニューやポップオーバーを開いているあいだは隠さない
            if window.attachedSheet != nil || NSApp.windows.contains(where: { $0.isVisible && $0.className.contains("Popover") }) {
                self.scheduleSidebarHideAfterPopover()
                return
            }
            self.hideFloatingSidebar()
        }
    }

    /// ポップオーバーやシートが閉じた知らせで、もう一度決める（開いている間 0.09 秒ごとに見に行かない）。
    /// 知らせの来ない閉じ方に備えて、1 秒ごとにも見直す
    private func scheduleSidebarHideAfterPopover() {
        for name in [NSPopover.didCloseNotification, NSWindow.didEndSheetNotification] {
            popoverObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleSidebarHide() }
            })
        }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.scheduleSidebarHide()
        }
    }

    private func cancelSidebarHide() {
        hideTask?.cancel()
        hideTask = nil
        popoverObservers.forEach(NotificationCenter.default.removeObserver)
        popoverObservers = []
    }

    @objc func toggleSidebarPinned(_ sender: Any?) {
        isFloatingShown = false
        browser.setSidebarPinned(!browser.state.settings.sidebarPinned)
    }

    // MARK: - hover の URL バー（10.2）

    private func showURLBar() {
        guard welcome == nil, browser.state.settings.urlBar == .hover, !isURLBarShown, commandBar == nil,
              !runtime.isFullscreen(browser.selectedTabID) else { return }
        urlBarHideTask?.cancel()
        isURLBarShown = true
        toast.alphaValue = 0
        urlBar.isHidden = false
        hoverBarTop.constant = -10
        root.layoutSubtreeIfNeeded()
        Theme.animate(0.18) { [self] in
            hoverBarTop.animator().constant = 6
            urlBar.animator().alphaValue = 1
            root.layoutSubtreeIfNeeded()
        }
    }

    private func hideURLBar() {
        guard isURLBarShown else { return }
        isURLBarShown = false
        Theme.animate(0.12, { [self] in
            hoverBarTop.animator().constant = -10
            urlBar.animator().alphaValue = 0
            root.layoutSubtreeIfNeeded()
        }, completion: { [weak self] in
            guard let self, !self.isURLBarShown else { return }
            self.urlBar.isHidden = true
        })
    }

    private func scheduleURLBarHide() {
        guard isURLBarShown else { return }
        urlBarHideTask?.cancel()
        urlBarHideTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled, NSEvent.pressedMouseButtons == 0, let window = self.window else { return }
            let point = self.root.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            if self.urlBar.frame.union(self.topEdge.frame).contains(point) { return self.scheduleURLBarHide() }
            // 拡張機能の一覧・ポップアップを出している間は隠さない（拡張機能の設計書 3.2）
            if self.extensionsPopover?.isShown == true || self.runtime.extensions?.isPopupShown == true { return self.scheduleURLBarHide() }
            self.hideURLBar()
        }
    }

    @objc func toggleURLBarMode(_ sender: Any?) {
        browser.setURLBarMode(browser.state.settings.urlBar == .toolbar ? .hover : .toolbar)
    }

    /// ページが全画面に入ったときは「（ドメイン）が全画面で表示中。Esc で解除」を 3 秒だけ出す
    func pageFullscreenChanged(_ id: UUID, _ isFullscreen: Bool) {
        guard isFullscreen, id == browser.selectedTabID else { return }
        if isFloatingShown { hideFloatingSidebar() }
        hideURLBar()
        let host = browser.selectedTab?.url.host(percentEncoded: true) ?? ""
        let domain = PublicSuffixList.shared.registrableDomain(of: host) ?? host
        FullscreenNotice.show(String(localized: "\(domain) が全画面で表示中。Esc で解除"), for: 3)
    }

    // MARK: - コマンドバー（F-04）

    private func showCommandBar(_ mode: CommandBarView.Mode) {
        commandBar?.close()
        let bar = CommandBarView(browser: browser, favicons: favicons, search: history.search(profileID: browser.activeSpace.profileID), mode: mode)
        bar.onOpen = { [weak runtime] id in runtime?.markTyped(id) }
        bar.fetchesSuggestions = !isPrivate
        bar.sidebarInset = browser.state.settings.sidebarPinned ? sidebarWidth.constant : 0
        hideURLBar()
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

    @objc func reopenClosedTab(_ sender: Any?) { browser.reopenClosedTab() }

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

    /// 拡大縮小は、サイト（ホスト名）ごとにプロファイルごとに覚える（9.0）
    @objc func zoomIn(_ sender: Any?) { changeZoom(.zoomIn) }
    @objc func zoomOut(_ sender: Any?) { changeZoom(.zoomOut) }
    @objc func actualSize(_ sender: Any?) { changeZoom(.reset) }

    private func changeZoom(_ change: TabRuntime.ZoomChange) {
        guard let id = browser.selectedTabID, runtime.webView(for: id) != nil else { return }
        runtime.changeZoom(id, change)
    }

    // MARK: - 拡張機能（拡張機能の設計書 3.2・9.1）

    private var extensionsPopover: NSPopover?
    private let extensionsMenu = ExtensionsMenuModel()
    private var lastExtensionTab: UUID?

    /// パズルのアイコンを出しているか（URL バーを隠しているかは問わない。試験用）
    var showsExtensionsButton: Bool { !urlBar.extensionsButton.isHidden }

    /// ポップアップを出す位置の既定（パズルのアイコン）
    var extensionsAnchor: NSView? { urlBar.extensionsButton.isHidden || urlBar.isHidden ? nil : urlBar.extensionsButton }

    /// 今のウインドウのプロファイル（選んでいるタブ、なければ表示中の Space）
    var extensionProfileID: UUID {
        browser.selectedTabID.flatMap(browser.state.profileID(ofTab:)) ?? browser.activeSpace.profileID
    }

    private func extensionItems() -> [ExtensionItem] {
        guard !isPrivate, let service = runtime.extensions else { return [] }
        let profileID = extensionProfileID
        let tabID = browser.selectedTabID
        // タブをまだ開いていないプロファイルでも、入れたものを出す（コントローラを作って読み込む）
        _ = service.controller(for: profileID)
        return service.contexts(for: profileID).map { record, context in
            let action = tabID.flatMap { service.action(record.id, tab: $0) } ?? context.action(for: nil)
            return ExtensionItem(
                id: record.id, name: context.webExtension.displayShortName ?? context.webExtension.displayName ?? record.name,
                icon: service.icon(action, context: context),
                badge: action?.badgeText ?? "", enabled: action?.isEnabled ?? true,
                pinned: record.settings(for: profileID)?.pinned ?? false,
                active: service.isActive(record.id, tab: tabID), hasOptions: context.optionsPageURL != nil,
                siteAccess: record.settings(for: profileID)?.siteAccess ?? .requested
            )
        }
    }

    func updateExtensions() {
        guard !isPrivate, let service = runtime.extensions else {
            urlBar.showExtensions(pinned: [], hasAny: false)
            return
        }
        let items = extensionItems()
        urlBar.showExtensions(pinned: items.filter(\.pinned), hasAny: !items.isEmpty)
        if extensionsPopover?.isShown == true, extensionsMenu.items != items { extensionsMenu.items = items }
        let selected = browser.selectedTabID
        if selected != lastExtensionTab, window?.isKeyWindow == true || lastExtensionTab == nil {
            if let selected { service.tabActivated(selected, previous: lastExtensionTab) }
            lastExtensionTab = selected
        }
    }

    private func showExtensionsMenu(_ anchor: NSView) {
        if let popover = extensionsPopover, popover.isShown {
            popover.close()
            return
        }
        guard let service = runtime.extensions else { return }
        let profileID = extensionProfileID
        extensionsMenu.items = extensionItems()
        extensionsMenu.onRun = { [weak self] id in
            self?.extensionsPopover?.close()
            self?.runExtension(id, anchor: self?.urlBar.extensionsButton)
        }
        extensionsMenu.onPin = { [weak service] id, pinned in service?.setPinned(id, pinned, profileID: profileID) }
        extensionsMenu.onOptions = { [weak self, weak service] id in
            self?.extensionsPopover?.close()
            service?.openOptions(id, profileID: profileID)
        }
        extensionsMenu.onSiteAccess = { [weak service] id, access in service?.setSiteAccess(id, access, profileID: profileID) }
        extensionsMenu.onRemove = { [weak self] id in
            self?.extensionsPopover?.close()
            self?.confirmRemoveExtension(id, profileID: profileID)
        }
        extensionsMenu.onManage = { [weak self] in
            self?.extensionsPopover?.close()
            NSApp.sendAction(#selector(AppDelegate.showExtensions(_:)), to: nil, from: nil)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: ExtensionsMenuView(model: extensionsMenu))
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        extensionsPopover = popover
    }

    private func runExtension(_ id: UUID, anchor: NSView?) {
        runtime.extensions?.performAction(id, tab: browser.selectedTabID, anchor: anchor)
    }

    private func extensionContextMenu(_ id: UUID) -> NSMenu? {
        guard let service = runtime.extensions, let item = extensionItems().first(where: { $0.id == id }) else { return nil }
        let profileID = extensionProfileID
        let menu = NSMenu()
        if item.hasOptions {
            menu.addItem(ClosureMenuItem(String(localized: "オプション…")) { [weak service] in service?.openOptions(id, profileID: profileID) })
        }
        let access = NSMenu()
        let requested = ClosureMenuItem(String(localized: "求めたサイトすべて")) { [weak service] in service?.setSiteAccess(id, .requested, profileID: profileID) }
        requested.state = item.siteAccess == .requested ? .on : .off
        let onClick = ClosureMenuItem(String(localized: "押したときだけ")) { [weak service] in service?.setSiteAccess(id, .onClick, profileID: profileID) }
        onClick.state = item.siteAccess == .onClick ? .on : .off
        access.addItem(requested)
        access.addItem(onClick)
        let accessItem = NSMenuItem(title: String(localized: "サイトへのアクセス"), action: nil, keyEquivalent: "")
        accessItem.submenu = access
        menu.addItem(accessItem)
        menu.addItem(ClosureMenuItem(String(localized: "URL バーから外す")) { [weak service] in service?.setPinned(id, false, profileID: profileID) })
        menu.addItem(ClosureMenuItem(String(localized: "拡張機能を管理…")) { NSApp.sendAction(#selector(AppDelegate.showExtensions(_:)), to: nil, from: nil) })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(String(localized: "外す…")) { [weak self] in self?.confirmRemoveExtension(id, profileID: profileID) })
        return menu
    }

    private func confirmRemoveExtension(_ id: UUID, profileID: UUID) {
        guard let service = runtime.extensions, let record = service.store.record(id), let window else { return }
        let alert = NSAlert()
        let profile = browser.state.profile(profileID)?.name ?? ""
        alert.messageText = String(localized: "「\(profile)」から「\(record.name)」を外しますか？")
        alert.informativeText = String(localized: "このプロファイルでの設定と保存したデータも消えます。")
        alert.addButton(withTitle: String(localized: "外す"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.beginSheetModal(for: window) { [weak service] response in
            guard response == .alertFirstButtonReturn else { return }
            Task { await service?.remove(id, from: profileID) }
        }
    }

    private func updateZoomBadge() {
        urlBar.showZoom(browser.selectedTabID.map(runtime.zoom(of:)) ?? 1)
    }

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
        toast.show(NSAttributedString(string: String(localized: "リンクをコピーしました"), attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.labelColor]), for: 1.5)
    }

    // MARK: - 広告ブロック（F-18）

    /// 今のサイトで広告ブロックを切る・入れる。表示中のタブは読み込み直す（9.10）
    @objc func toggleContentBlocker(_ sender: Any?) {
        guard let host = blockableHost else { return }
        let disabled = browser.toggleBlockerException(host: host)
        let name = ContentBlocker.exceptionHost(host) ?? host
        toast.show(NSAttributedString(string: disabled ? String(localized: "\(name) で広告ブロックを切りました") : String(localized: "\(name) で広告ブロックを入れました"),
                                      attributes: [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.labelColor]), for: 1.5)
    }

    // MARK: - 分割（F-20、9.13）

    /// ⌃⇧=：今のタブと直前に見ていたタブを並べる。並べているときは解く（JIS 配列では ⌃⇧− が ⌃⇧= と同じキーになるため）
    @objc func toggleSplit(_ sender: Any?) {
        if browser.displayedSplit != nil { browser.unsplit() } else { browser.splitWithPrevious() }
    }

    /// ⌃⇧−：両方を残して分割だけを解く
    @objc func unsplit(_ sender: Any?) {
        browser.unsplit()
    }

    /// キー入力の先が分割のもう一方に移ったら、その側を操作の対象にする（Tab キーなど、クリック以外で移ったとき）
    private func firstResponderChanged() {
        guard let split = browser.displayedSplit, let responder = window?.firstResponder as? NSView else { return }
        for id in [split.leftTabID, split.rightTabID] where id != browser.selectedTabID {
            if let webView = runtime.webView(for: id), responder.isDescendant(of: webView) { browser.selectTab(id) }
        }
    }

    // MARK: - 翻訳（F-21、9.14）

    private func updateTranslateButton() {
        let id = browser.selectedTabID
        urlBar.showTranslate(id.map(runtime.translator.suggests) ?? false, translated: id.map(runtime.translator.isTranslated) ?? false)
    }

    /// このページを日本語に訳す。訳しているときは原文に戻す
    /// ページの右クリックの項目は、右クリックしたページのタブを持つ（分割では選んでいる側と限らない）。ほかは選んでいるタブ
    @objc func translatePage(_ sender: Any?) {
        guard let id = translationTarget(sender), runtime.webView(for: id) != nil else { return }
        Task { await runtime.translator.toggle(id) }
    }

    private func translationTarget(_ sender: Any?) -> UUID? {
        if let id = (sender as? NSMenuItem)?.representedObject as? UUID { return id }
        return browser.selectedTabID
    }

    /// Web インスペクタを開く（設定で入れたときだけ）
    @objc func showWebInspector(_ sender: Any?) {
        guard let webView = currentWebView else { return }
        WebInspector.show(webView)
    }

    /// 今のタブの音を消す・戻す（鳴っているか消してあるときだけ選べる）
    @objc func toggleMute(_ sender: Any?) {
        guard let id = browser.selectedTabID, runtime.audioState(of: id) != .silent else { return }
        runtime.toggleMute(id)
    }

    /// http・https のページのホスト
    private var blockableHost: String? {
        guard let url = currentWebView?.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return url.host()
    }

    // MARK: - ページ内検索（F-17）

    @objc func findInPage(_ sender: Any?) {
        guard let webView = currentWebView else { return }
        findBar.webView = webView
        findTabID = browser.selectedTabID
        if findBar.isHidden {
            findBar.isHidden = false
            findBar.alphaValue = 0
            Theme.animate(Theme.quick) { self.findBar.animator().alphaValue = 1 }
        }
        findBar.focus()
        if !findBar.text.isEmpty { findBar.find(backwards: false) }
    }

    @objc func findNext(_ sender: Any?) { findAgain(backwards: false) }
    @objc func findPrevious(_ sender: Any?) { findAgain(backwards: true) }

    private func findAgain(backwards: Bool) {
        guard !findBar.isHidden, !findBar.text.isEmpty else { return findInPage(nil) }
        findBar.find(backwards: backwards)
    }

    private func closeFindBar(focusPage: Bool) {
        guard !findBar.isHidden else { return }
        let hadFocus = findBar.isEditing
        findBar.clearSelection()
        findBar.isHidden = true
        findTabID = nil
        if focusPage || hadFocus, let webView = currentWebView { window?.makeFirstResponder(webView) }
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

    // MARK: - はじめの案内

    /// 窓いっぱいに重ねる。終わったら印を付け、ページへ戻す
    /// `atOnce`：描き終えたら溶け込ませずに出し、`onReady` を呼ぶ（初めての起動で、窓ごと見せるとき）
    func showWelcome(atOnce: Bool = false, onReady: (() -> Void)? = nil) {
        guard welcome == nil else { welcome?.focus(); onReady?(); return }
        commandBar?.removeFromSuperview()
        spaceCard?.close()
        let space = browser.activeSpace
        let view = WelcomeView(currentColor: space.color, isDefaultBrowser: DefaultBrowser.isDefault)
        view.onColor = { [weak self] colors in
            guard let self else { return }
            let main = colors[0]
            // 暗い色なら暗い表示、そうでなければ明るい表示にする（Roa と同じ）
            var theme = self.browser.activeSpace.theme ?? SpaceTheme()
            theme.extra = Array(colors.dropFirst().prefix(SpaceTheme.maxColors - 1))
            theme.mode = ColorMath.hsl(main).l < 0.32 ? .dark : .light
            theme.intensity = 0.8
            theme.grain = 0.25
            self.browser.updateSpace(self.browser.activeSpace.id, color: main, theme: theme)
        }
        // Arc から：読む → 何を取り込むか選ぶ → 取り込んだものを見せる（案内の中で続けて）
        view.onImportArc = { [weak view] in
            guard let view else { return }
            (NSApp.delegate as? AppDelegate)?.welcomeArcPreview(view)
        }
        view.onArcImport = { [weak view] choice in
            guard let view else { return }
            (NSApp.delegate as? AppDelegate)?.welcomeArcImport(choice, view: view)
        }
        view.onFinish = { [weak self, weak view] in
            guard let self, let view else { return }
            self.browser.updateSettings { $0.welcomed = true }
            view.dismiss { [weak self] in
                guard let self else { return }
                if self.welcome === view { self.welcome = nil }
                if let webView = self.currentWebView { self.window?.makeFirstResponder(webView) }
            }
        }
        view.appearsAtOnce = atOnce
        view.onReady = onReady
        view.frame = root.bounds
        view.autoresizingMask = [.width, .height]
        root.addSubview(view)
        welcome = view
    }

    @objc func showArchive(_ sender: Any?) { showLibrary(.archive) }
    @objc func showHistory(_ sender: Any?) { showLibrary(.history) }
    @objc func showDownloads(_ sender: Any?) { showLibrary(.downloads) }

    private func toggleLibrary(_ category: LibraryView.Category) {
        if let library { return library.close() }
        showLibrary(category)
    }

    /// サイドバーの位置に、サイドバーより広く出す（上の段の信号機と移動のボタンは隠さない）
    private func showLibrary(_ category: LibraryView.Category) {
        if let library {
            library.select(category)
            return library.focus()
        }
        spaceCard?.close()
        hideURLBar()
        let view = LibraryView(browser: browser, favicons: favicons, history: history, downloads: runtime.downloads, category: category)
        view.onClose = { [weak self, weak view] in
            guard let self, self.library === view else { return }
            self.library = nil
            self.sidebar.setAccessory(nil)
            // 隠す設定なら、閉じたらサイドバーごと引っ込める
            if !self.browser.state.settings.sidebarPinned { self.isFloatingShown = false }
            self.applyLayout(animated: true)
            if let webView = self.currentWebView { self.window?.makeFirstResponder(webView) }
        }
        library = view
        sidebar.setAccessory(view)
        applyLayout(animated: true)
        view.focus()
    }

    /// 新しい Space：作ってすぐ移り、区切り線の名前をその場で書き換えられるようにする（色は右クリックの「テーマカラーを編集…」）
    @objc func newSpace(_ sender: Any?) { showSpaceCard(nil) }

    @objc func editSpace(_ sender: Any?) { showSpaceCard(browser.activeSpace.id) }

    /// 配色の画面（Arc と同じく、今の Space の地を見ながら選ぶ）。ほかの Space なら先にそこへ移る。
    /// nil なら新しい Space を作り、名前の欄を選んだ状態で出す
    private func showSpaceCard(_ id: UUID?) {
        spaceCard?.close()
        if !browser.state.settings.sidebarPinned { showFloatingSidebar() }
        guard let spaceID = id else {
            browser.createSpace(name: "Space \(browser.state.spaces.count + 1)",
                                color: SpaceColor.swatches[browser.state.spaces.count % SpaceColor.swatches.count],
                                profileID: browser.activeSpace.profileID)
            DispatchQueue.main.async { [weak self] in self?.sidebar.beginRenamingSpace() }
            return
        }
        if browser.state.activeSpaceID != spaceID { browser.switchSpace(spaceID) }
        hideURLBar()
        let card = SpaceThemeOverlay(browser: browser, spaceID: spaceID)
        card.anchorX = { [weak self] in
            guard let self else { return 0 }
            return self.sidebar.isHidden ? 0 : self.sidebar.frame.maxX
        }
        card.onClose = { [weak self, weak card] in
            guard let self, self.spaceCard === card else { return }
            self.spaceCard = nil
            if let webView = self.currentWebView { self.window?.makeFirstResponder(webView) }
            self.scheduleSidebarHide()
        }
        card.frame = root.bounds
        card.autoresizingMask = [.width, .height]
        root.addSubview(card)
        spaceCard = card
        card.layoutSubtreeIfNeeded()
        card.focus()
        if !Theme.reduceMotion {
            card.alphaValue = 0
            Theme.animate(0.16) { card.animator().alphaValue = 1 }
        }
    }

    nonisolated static func isDark(_ theme: SpaceTheme, systemDark: Bool) -> Bool {
        switch theme.mode {
        case .auto: systemDark
        case .light: false
        case .dark: true
        }
    }

    static func isDark(_ theme: SpaceTheme, in appearance: NSAppearance) -> Bool {
        isDark(theme, systemDark: Theme.isDark(appearance))
    }


    // MARK: - 項目（F-02）

    @objc func togglePin(_ sender: Any?) { browser.togglePinSelected() }

    @objc func newFolder(_ sender: Any?) {
        if !browser.state.settings.sidebarPinned { showFloatingSidebar() }
        // 作ったらすぐ名前を入力できるようにする（サイドバーの右クリックと同じ）
        let id = browser.createFolder()
        sidebar.rename(id)
    }

    // MARK: - メニューの有効・無効

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let webView = currentWebView
        switch item.action {
        case #selector(goBack(_:)): return webView?.canGoBack ?? false
        case #selector(goForward(_:)): return webView?.canGoForward ?? false
        case #selector(stopLoading(_:)): return webView?.isLoading ?? false
        case #selector(reloadPage(_:)), #selector(zoomIn(_:)), #selector(zoomOut(_:)), #selector(actualSize(_:)),
             #selector(printPage(_:)), #selector(findInPage(_:)), #selector(findNext(_:)), #selector(findPrevious(_:)):
            return webView != nil
        case #selector(autofillPassword(_:)): return canAutofillPassword
        case #selector(copyURL(_:)): return browser.selectedTab != nil
        case #selector(closeTab(_:)): return commandBar != nil || browser.selectedTabID != nil
        case #selector(openInChrome(_:)): return browser.selectedTab != nil && chromeURL != nil
        case #selector(togglePin(_:)):
            if case .favorite? = browser.selectedTabID.flatMap(browser.state.place(of:)) { return false }
            return browser.selectedTabID != nil
        case #selector(reopenClosedTab(_:)): return browser.canReopenClosedTab
        case #selector(toggleSidebarPinned(_:)):
            item.state = browser.state.settings.sidebarPinned ? .on : .off
            return true
        case #selector(toggleContentBlocker(_:)):
            let disabled = ContentBlocker.isException(blockableHost, in: browser.state.blockerExceptions)
            item.title = disabled ? String(localized: "このサイトで広告ブロックを入れる") : String(localized: "このサイトで広告ブロックを切る")
            return blockableHost != nil
        case #selector(showWebInspector(_:)):
            // 設定で切っているときと、非公開の開き方が使えなくなったときは灰色（右クリックからは開ける）
            item.isHidden = !browser.state.settings.webInspector
            return browser.state.settings.webInspector && WebInspector.canShowDirectly && currentWebView != nil
        case #selector(toggleSplit(_:)):
            item.title = browser.displayedSplit != nil ? String(localized: "分割を解く") : String(localized: "直前のタブと並べる")
            return browser.selectedTabID != nil
        case #selector(unsplit(_:)):
            return browser.displayedSplit != nil
        case #selector(translatePage(_:)):
            let target = translationTarget(item)
            let translated = target.map(runtime.translator.isTranslated) ?? false
            if item.representedObject is UUID {
                item.title = translated ? String(localized: "原文に戻す") : String(localized: "日本語に翻訳")
            } else {
                item.title = translated ? String(localized: "原文に戻す") : String(localized: "このページを翻訳")
            }
            let page = item.representedObject is UUID ? target.flatMap { runtime.webView(for: $0) } : currentWebView
            guard let scheme = page?.url?.scheme?.lowercased() else { return false }
            return scheme == "http" || scheme == "https" || scheme == "file"
        case #selector(toggleMute(_:)):
            let state = browser.selectedTabID.map(runtime.audioState(of:)) ?? .silent
            item.title = state == .muted ? String(localized: "このタブの音を戻す") : String(localized: "このタブの音を消す")
            return state != .silent
        case #selector(toggleURLBarMode(_:)):
            item.state = browser.state.settings.urlBar == .toolbar ? .on : .off
            return true
        default: return true
        }
    }

    // MARK: - NSWindowDelegate

    /// 閉じてもアプリは終了しない（10.1）。タブはすべてのウィンドウで共通なので、閉じない（9.16）
    func windowWillClose(_ notification: Notification) {
        recordFrame()
        switcher.cancel()
        commandBar?.close()
        library?.close()
        spaceCard?.close()
        cancelSidebarHide()
        hideTask?.cancel()
        urlBarHideTask?.cancel()
        onClose?(self)
        // 閉じた窓は使い直さない。窓そのものを AppKit がしばらく持っていても、中身（サイドバーのタブの題名・アイコン、
        // プライベートの閲覧の跡）は今すぐ手放す
        let closing = notification.object as? NSWindow
        DispatchQueue.main.async { [weak closing] in closing?.contentView = nil }
    }

    func windowDidResignKey(_ notification: Notification) {
        switcher.cancel()
        folderPeek.close(restoresFocus: false)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        browser.focus()
        Theme.apply(palette)
        onBecomeKey?(self)
    }

    func windowDidMove(_ notification: Notification) { recordFrame() }
    func windowDidEndLiveResize(_ notification: Notification) { recordFrame() }

    /// 位置と大きさを保存する（全画面のあいだは保存しない）
    func recordFrame() {
        guard let window, !window.styleMask.contains(.fullScreen), !isPrivate else { return }
        browser.model.setWindowFrame(windowID, NSStringFromRect(window.frame))
    }
}

/// メインのウィンドウ。メニューで受けられないショートカット（JIS 配列の ⌃⇧= など）を先に見る
@MainActor
final class VamosWindow: NSWindow {
    /// このウィンドウの Space の配色。描く前と、イベントを渡す前に Theme へ入れる（ウィンドウごとに Space が違う。9.16）
    var palette: SpacePalette? {
        didSet {
            guard let palette, palette != oldValue else { return }
            themeColors = ThemeColors(palette)
        }
    }
    /// このウィンドウの部品が使う色（`NSView.themeColors`）
    private(set) var themeColors: ThemeColors?
    /// クリックやキーを渡す前（このウィンドウを Browser の今のウィンドウにする）
    var onUserEvent: (() -> Void)?
    /// ⌃Tab の切り替え（9.18）。メニューと Web 表示より先にキーを見る。受け取ったら true
    var keyInterceptor: ((NSEvent) -> Bool)?

    private func applyPalette() {
        if let palette { Theme.apply(palette) }
    }

    override func displayIfNeeded() {
        applyPalette()
        super.displayIfNeeded()
    }

    override func display() {
        applyPalette()
        super.display()
    }

    override func layoutIfNeeded() {
        applyPalette()
        super.layoutIfNeeded()
    }

    override func updateConstraintsIfNeeded() {
        applyPalette()
        super.updateConstraintsIfNeeded()
    }

    /// ポインタが動くたびに、重なりの下のページを反応させないようにする（VamosWebView.updateCoverage）
    override func sendEvent(_ event: NSEvent) {
        applyPalette()
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown:
            onUserEvent?()
        default:
            break
        }
        if event.type == .keyDown || event.type == .flagsChanged, keyInterceptor?(event) == true { return }
        switch event.type {
        case .mouseMoved, .mouseEntered, .mouseExited, .leftMouseUp, .scrollWheel:
            VamosWebView.updateCoverage(in: self, event: event)
        case .leftMouseDown where event.clickCount == 2 && isOnTopEdge(event):
            return toggleFill()
        default:
            break
        }
        super.sendEvent(event)
    }

    // MARK: 上端のダブルクリックで画面いっぱいに

    /// 画面いっぱいにする前の大きさ（もう一度ダブルクリックすると戻す）
    private var frameBeforeFill: NSRect?

    /// 上端の帯（信号機の段・URL バーの段）の、ボタンでない所か
    private func isOnTopEdge(_ event: NSEvent) -> Bool {
        guard let content = contentView, !styleMask.contains(.fullScreen) else { return false }
        let point = content.convert(event.locationInWindow, from: nil)
        let fromTop = content.isFlipped ? point.y : content.bounds.maxY - point.y
        guard fromTop >= 0, fromTop <= Theme.headerHeight else { return false }
        guard let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow) else { return true }
        if hit is NSControl || hit is NSText || sequence(first: hit, next: \.superview).contains(where: { $0 is WKWebView }) { return false }
        return hit.mouseDownCanMoveWindow
    }

    /// 画面の使える範囲（メニューバーと Dock を除く）にぴったり合わせる。もう合っていれば前の大きさへ戻す。
    /// macOS の拡大より速く動かす（Slack の起動時のように、すっと広がる）
    func toggleFill() {
        guard let screen = screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let filled = abs(frame.minX - visible.minX) < 2 && abs(frame.maxY - visible.maxY) < 2
            && abs(frame.width - visible.width) < 2 && abs(frame.height - visible.height) < 2
        let target: NSRect
        if filled {
            guard let previous = frameBeforeFill else { return }
            target = previous
            frameBeforeFill = nil
        } else {
            frameBeforeFill = frame
            target = visible
        }
        guard !Theme.reduceMotion else { return setFrame(target, display: true) }
        // 一定の速さで動かすと目が疲れるので、すっと出て最後にゆっくり止まる曲線で動かす
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
            context.allowsImplicitAnimation = true
            animator().setFrame(target, display: true)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, keyInterceptor?(event) == true { return true }
        if event.type == .keyDown, let action = MainMenu.splitShortcut(event) ?? MainMenu.zoomShortcut(event), NSApp.sendAction(action, to: nil, from: self) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
