import AppKit

/// サイドバー（9.1）。Arc と同じ並び：
/// 最上段（信号機・サイドバーの切り替え・戻る・進む・再読み込み）、お気に入り、Space 名・ピン留め・区切り線・新しいタブ・タブ、最下部の Space の切り替え。
/// 固定しているときは窓の地の上にそのまま載り、隠しているときは自分で地を持って重なる
@MainActor
final class SidebarView: NSView {
    private let browser: WindowBrowser
    let header = SidebarHeader()
    private let background = ThemeBackgroundView()
    /// お気に入りと一覧。Space を切り替えるとき、まとめて横に滑らせる
    private let pane = NSView()
    private let favorites: FavoritesGrid
    private let outline: SidebarOutline
    private let switcher: SpaceSwitcher
    /// ダウンロードの印（最下部の左端）
    var downloadsButton: DownloadsButton { switcher.downloadsButton }
    private let resizeHandle = ResizeHandle()
    private var outlineTop: NSLayoutConstraint!
    private var swipe: CGFloat = 0
    private var isSwiping = false
    private var lastSpaceID: UUID?

    var onNewTab: (() -> Void)?
    /// タブの音の状態（TabRuntime）と、消す・戻す
    var audioState: ((UUID) -> PageAudio.State)? {
        didSet { outline.audioState = audioState; favorites.audioState = audioState }
    }
    var onToggleMute: ((UUID) -> Void)? {
        didSet { outline.onToggleMute = onToggleMute; favorites.onToggleMute = onToggleMute }
    }
    var onResize: ((CGFloat, _ done: Bool) -> Void)?
    /// 切り替え欄の左のライブラリのボタン
    var onLibrary: (() -> Void)?
    /// ポインタが閉じたフォルダの行に載った・離れた（FolderPeek）
    var onFolderHover: ((UUID?, NSView?) -> Void)? {
        didSet { outline.onFolderHover = onFolderHover }
    }
    /// 上の段の下を差し替えて出すもの（ライブラリ）。出している間は、お気に入り・一覧・切り替え欄を隠す
    private var accessory: NSView?

    func setAccessory(_ view: NSView?) {
        accessory?.removeFromSuperview()
        accessory = view
        for part in [pane, switcher, resizeHandle] as [NSView] { part.isHidden = view != nil }
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view, positioned: .below, relativeTo: header)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: header.bottomAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    /// 重ねて出すときの、窓の縁からの余白
    static let floatingInset: CGFloat = 6
    private var headerTop: NSLayoutConstraint?
    private var headerLeading: NSLayoutConstraint?

    /// 隠しているときに重ねて出している
    var isFloating = false {
        didSet {
            guard oldValue != isFloating else { return }
            background.isHidden = !isFloating
            // 重ねて出すと板が余白の分だけ下と右へずれる。上の行（切り替え・戻る・進む・再読み込み）は信号機とそろえたままにする
            headerTop?.constant = isFloating ? -Self.floatingInset : 0
            headerLeading?.constant = isFloating ? -Self.floatingInset : 0
            updateFrameStyle()
        }
    }

    init(browser: WindowBrowser, favicons: FaviconStore) {
        self.browser = browser
        favorites = FavoritesGrid(browser: browser, favicons: favicons)
        outline = SidebarOutline(browser: browser, favicons: favicons)
        switcher = SpaceSwitcher(browser: browser)
        super.init(frame: .zero)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { true }

    private func build() {
        wantsLayer = true
        background.isHidden = true
        background.wantsLayer = true
        background.layer?.cornerRadius = Theme.tileRadius
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true
        pane.wantsLayer = true
        for view in [background, header, pane, switcher, resizeHandle] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [favorites, outline] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(view)
        }
        let inset = Theme.sidebarInset
        outlineTop = outline.topAnchor.constraint(equalTo: favorites.bottomAnchor, constant: 4)
        let headerTop = header.topAnchor.constraint(equalTo: topAnchor)
        let headerLeading = header.leadingAnchor.constraint(equalTo: leadingAnchor)
        self.headerTop = headerTop
        self.headerLeading = headerLeading
        NSLayoutConstraint.activate([
            headerTop,
            headerLeading,
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            pane.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            pane.leadingAnchor.constraint(equalTo: leadingAnchor),
            pane.trailingAnchor.constraint(equalTo: trailingAnchor),
            pane.bottomAnchor.constraint(equalTo: switcher.topAnchor),
            favorites.topAnchor.constraint(equalTo: pane.topAnchor),
            favorites.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: inset),
            favorites.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -inset),
            outlineTop,
            outline.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            outline.trailingAnchor.constraint(equalTo: pane.trailingAnchor),
            outline.bottomAnchor.constraint(equalTo: pane.bottomAnchor),
            switcher.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            switcher.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            switcher.bottomAnchor.constraint(equalTo: bottomAnchor),
            resizeHandle.topAnchor.constraint(equalTo: topAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: bottomAnchor),
            resizeHandle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 3),
            resizeHandle.widthAnchor.constraint(equalToConstant: 6),
        ])

        outline.onNewTab = { [weak self] in self?.onNewTab?() }
        outline.itemMenu = { [weak self] id in self?.itemMenu(id) }
        outline.sectionMenu = { [weak self] in self?.sectionMenu() }
        outline.onHorizontalScroll = { [weak self] event in self?.handleSwipe(event) ?? false }
        favorites.menuProvider = { [weak self] id in self?.itemMenu(id) }
        switcher.onAdd = { [weak self] in self?.showSpaceEditor(nil) }
        switcher.onLibrary = { [weak self] in self?.onLibrary?() }
        switcher.menuProvider = { [weak self] id in self?.spaceMenu(id) }
        resizeHandle.onDrag = { [weak self] dx, done in
            guard let self else { return }
            self.onResize?(self.bounds.width + dx, done)
        }
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = isFloating ? CGPath(roundedRect: bounds, cornerWidth: Theme.tileRadius, cornerHeight: Theme.tileRadius, transform: nil) : nil
    }

    /// 重ねて出すときは角を丸め、影を落とす
    private func updateFrameStyle() {
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = isFloating ? 0.28 : 0
        layer?.shadowRadius = 18
        layer?.shadowOffset = CGSize(width: 0, height: -4)
        layer?.borderWidth = isFloating ? 0.5 : 0
        layer?.cornerRadius = isFloating ? Theme.tileRadius : 0
        layer?.cornerCurve = .continuous
        needsLayout = true
    }

    func render() {
        let colors = themeColors
        appearance = colors.appearance
        background.apply(colors.palette)
        layer?.borderColor = colors.fg.withAlphaComponent(0.12).cgColor
        header.redraw()
        let spaceID = browser.state.activeSpaceID
        if let last = lastSpaceID, last != spaceID {
            slide(from: last, to: spaceID)
        }
        lastSpaceID = spaceID
        favorites.render()
        outlineTop.constant = favorites.isHidden ? 0 : 6
        outline.render()
        switcher.render()
    }

    /// Space を切り替えたら、並びの向きに合わせて中身を横に滑らせる（Arc と同じ）。
    /// 古い中身の写しを外へ、新しい中身を反対から入れる。サイドバーの幅で切り抜き、Web 表示の側へははみ出さない。薄くはしない
    private func slide(from old: UUID, to new: UUID) {
        guard !Theme.reduceMotion, let layer = pane.layer, pane.bounds.width > 0,
              let a = browser.state.spaces.firstIndex(where: { $0.id == old }),
              let b = browser.state.spaces.firstIndex(where: { $0.id == new }),
              let rep = pane.bitmapImageRepForCachingDisplay(in: pane.bounds) else { return }
        // まだ古い中身が出ている（render の前に呼ぶ）
        pane.cacheDisplay(in: pane.bounds, to: rep)
        layer.masksToBounds = true
        layer.sublayers?.filter { $0.name == "spaceSnapshot" }.forEach { $0.removeFromSuperlayer() }
        let snapshot = CALayer()
        snapshot.name = "spaceSnapshot"
        snapshot.contents = rep.cgImage
        snapshot.contentsScale = window?.backingScaleFactor ?? 2
        snapshot.frame = layer.bounds
        snapshot.zPosition = 10
        layer.addSublayer(snapshot)

        let width = pane.bounds.width
        let direction: CGFloat = b > a ? -1 : 1 // 右の Space へは左へ流す
        let timing = CAMediaTimingFunction(controlPoints: 0.25, 1, 0.5, 1)
        let duration = 0.32
        CATransaction.begin()
        CATransaction.setCompletionBlock { snapshot.removeFromSuperlayer() }
        let out = CABasicAnimation(keyPath: "transform.translation.x")
        out.fromValue = 0
        out.toValue = direction * width
        out.duration = duration
        out.timingFunction = timing
        snapshot.transform = CATransform3DMakeTranslation(direction * width, 0, 0)
        snapshot.add(out, forKey: "out")
        for view in [favorites, outline] as [NSView] {
            view.wantsLayer = true
            let incoming = CABasicAnimation(keyPath: "transform.translation.x")
            incoming.fromValue = -direction * width
            incoming.toValue = 0
            incoming.duration = duration
            incoming.timingFunction = timing
            view.layer?.add(incoming, forKey: "in")
        }
        CATransaction.commit()
    }

    // MARK: - 2 本指の横スワイプで Space を切り替える（9.2）

    override func scrollWheel(with event: NSEvent) {
        if !handleSwipe(event) { super.scrollWheel(with: event) }
    }

    /// 横向きが主のジェスチャーなら受け取って true
    private func handleSwipe(_ event: NSEvent) -> Bool {
        switch event.phase {
        case .began:
            isSwiping = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            swipe = 0
        case .changed where isSwiping:
            swipe += event.scrollingDeltaX
        case .ended, .cancelled:
            guard isSwiping else { return false }
            isSwiping = false
            if abs(swipe) > 60 { browser.switchSpace(offset: swipe < 0 ? 1 : -1) }
            return true
        default:
            break
        }
        return isSwiping
    }

    // MARK: - 右クリックのメニュー

    /// お気に入り・ピン留め・タブ・フォルダ。Arc と同じく、まとまりごとに線で区切る：
    /// 元に戻す系 → コピー・名前 → 置き場所（ピン留め・お気に入り・Space）→ 並べる・音 → 閉じる・削除
    private func itemMenu(_ id: UUID) -> NSMenu? {
        let menu = NSMenu()
        if browser.activeSpace.pinned.folder(id) != nil {
            // フォルダの中にもフォルダを作れる（Arc と同じ）
            menu.addItem(Action(String(localized: "新しいフォルダ")) { [weak self] in
                guard let self else { return }
                self.browser.setFolderOpen(id, true)
                let child = self.browser.createFolder(parent: id)
                self.outline.beginRenaming(child)
            }.item)
            menu.addItem(Action(String(localized: "名前を変更…")) { [weak self] in self?.outline.beginRenaming(id) }.item)
            menu.addItem(.separator())
            menu.addItem(Action(String(localized: "フォルダを削除")) { [weak self] in self?.browser.deleteFolder(id) }.item)
            return menu
        }
        guard let place = browser.state.place(of: id) else { return nil }
        func group(_ items: [NSMenuItem]) {
            guard !items.isEmpty else { return }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            items.forEach(menu.addItem)
        }
        if place.isSaved {
            group([
                Action(String(localized: "登録したページに戻る")) { [weak self] in self?.browser.returnToSaved(id) }.item,
                Action(String(localized: "今のページを登録し直す")) { [weak self] in self?.browser.saveCurrentURL(id) }.item,
            ])
        }
        var basics: [NSMenuItem] = []
        if let url = browser.state.tab(id).map({ $0.savedURL ?? $0.url }) {
            basics.append(Action(String(localized: "リンクをコピー")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }.item)
        }
        basics.append(Action(String(localized: "名前を変更…")) { [weak self] in self?.rename(id) }.item)
        group(basics)
        switch place {
        case .tab:
            group([
                Action(String(localized: "ピン留めする")) { [weak self] in self?.browser.togglePin(id) }.item,
                Action(String(localized: "お気に入りに追加")) { [weak self] in
                    guard let self else { return }
                    let count = self.browser.state.profile(self.browser.activeSpace.profileID)?.favorites.count ?? 0
                    self.browser.move(id, to: .favorites(index: count))
                }.item,
            ] + moveToSpaceItem(id))
        case .pinned:
            group([Action(String(localized: "ピン留めを外す")) { [weak self] in self?.browser.togglePin(id) }.item] + moveToSpaceItem(id))
        case .favorite:
            break
        }
        // 分割（9.13）と音
        var extras: [NSMenuItem] = []
        if let split = browser.activeSpace.split, split.contains(id) {
            extras.append(Action(String(localized: "分割を解く")) { [weak self] in self?.browser.unsplit() }.item)
        } else if let current = browser.selectedTabID, current != id {
            extras.append(Action(String(localized: "今のタブと並べる")) { [weak self] in self?.browser.makeSplit(left: current, right: id) }.item)
        }
        switch audioState?(id) ?? .silent {
        case .playing: extras.append(Action(String(localized: "このタブの音を消す")) { [weak self] in self?.onToggleMute?(id) }.item)
        case .muted: extras.append(Action(String(localized: "このタブの音を戻す")) { [weak self] in self?.onToggleMute?(id) }.item)
        case .silent: break
        }
        group(extras)
        switch place {
        case .tab: group([Action(String(localized: "タブを閉じる")) { [weak self] in self?.browser.closeTab(id) }.item])
        case .pinned: group([Action(String(localized: "ピン留めを削除")) { [weak self] in self?.browser.deleteItem(id) }.item])
        case .favorite: group([Action(String(localized: "お気に入りから外す")) { [weak self] in self?.browser.deleteItem(id) }.item])
        }
        return menu
    }

    private func moveToSpaceItem(_ id: UUID) -> [NSMenuItem] {
        let temp = NSMenu()
        addMoveToSpace(temp, id)
        let items = temp.items
        temp.removeAllItems()
        return items
    }

    /// ほかの Space へ移す
    private func addMoveToSpace(_ menu: NSMenu, _ id: UUID) {
        let others = browser.state.spaces.filter { $0.id != browser.state.activeSpaceID }
        guard !others.isEmpty else { return }
        let sub = NSMenu()
        for space in others {
            sub.addItem(Action(space.name) { [weak self] in self?.browser.move(id, to: .space(space.id)) }.item)
        }
        let item = NSMenuItem(title: String(localized: "Space へ移動"), action: nil, keyEquivalent: "")
        item.submenu = sub
        menu.addItem(item)
    }

    /// ピン留めの区分（Space 名の行と、行のない所）
    private func sectionMenu() -> NSMenu? { spaceMenu(browser.activeSpace.id) }

    /// Space の右クリック（区切り線・行のない所・切り替え欄の印）。Arc と同じく、操作ごとに分けて並べる
    func spaceMenu(_ id: UUID) -> NSMenu? {
        guard let space = browser.state.space(id) else { return nil }
        let menu = NSMenu()
        menu.addItem(Action(String(localized: "アイコンを変更…")) { [weak self] in self?.showIconPicker(id) }.item)
        menu.addItem(Action(String(localized: "名前を変更…")) { [weak self] in
            guard let self else { return }
            if self.browser.state.activeSpaceID != id { self.browser.switchSpace(id) }
            self.outline.beginRenamingSpace()
        }.item)
        menu.addItem(Action(String(localized: "テーマカラーを編集…")) { [weak self] in self?.showSpaceEditor(id) }.item)
        // プロファイル：今のものに印を付けて並べる
        let profiles = NSMenu()
        for profile in browser.state.profiles {
            let item = Action(profile.name) { [weak self] in self?.browser.updateSpace(id, profileID: profile.id) }.item
            item.state = profile.id == space.profileID ? .on : .off
            profiles.addItem(item)
        }
        let profileItem = NSMenuItem(title: String(localized: "プロファイルを設定"), action: nil, keyEquivalent: "")
        profileItem.submenu = profiles
        menu.addItem(profileItem)
        if id == browser.state.activeSpaceID {
            menu.addItem(.separator())
            menu.addItem(Action(String(localized: "新しいフォルダ")) { [weak self] in
                guard let self else { return }
                let folder = self.browser.createFolder()
                self.outline.beginRenaming(folder)
            }.item)
        }
        if browser.state.spaces.count > 1 {
            menu.addItem(.separator())
            menu.addItem(Action(String(localized: "Space を削除…")) { [weak self] in self?.confirmDeleteSpace(id) }.item)
        }
        return menu
    }

    /// アイコンを選ぶ吹き出しを、切り替え欄のその Space の印から出す
    func showIconPicker(_ id: UUID) {
        guard let space = browser.state.space(id) else { return }
        let picker = SpaceIconPicker(current: SpaceIcon(space.icon)) { [weak self] icon in
            self?.browser.setSpaceIcon(id, icon?.raw)
        }
        let popover = SolidPopover.make(picker, behavior: .transient)
        picker.onDone = { [weak popover] in popover?.close() }
        let anchor = switcher.anchor(for: id)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    /// お気に入りはタイルに名前がないので、小さな窓で聞く。ほかは行の中で直接編集する
    func rename(_ id: UUID) {
        guard case .favorite? = browser.state.place(of: id) else { return outline.beginRenaming(id) }
        guard let window, let tab = browser.state.tab(id) else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "名前を変更")
        let field = NSTextField(string: tab.customTitle ?? tab.title)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "変更"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.browser.rename(id, to: field.stringValue) }
        }
    }

    // MARK: - Space の作成・編集・削除

    /// 配色の画面を出す（nil なら新しい Space を作ってから）。カードはウィンドウが出す
    var onEditSpace: ((UUID?) -> Void)?

    func showSpaceEditor(_ id: UUID?) { onEditSpace?(id) }

    func beginRenamingSpace() { outline.beginRenamingSpace() }

    func confirmDeleteSpace(_ id: UUID) {
        guard let window, let space = browser.state.space(id), browser.state.spaces.count > 1 else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Space「\(space.name)」を削除しますか？")
        alert.informativeText = String(localized: "この Space のピン留めとタブも消えます。")
        alert.addButton(withTitle: String(localized: "削除"))
        alert.addButton(withTitle: String(localized: "キャンセル"))
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.browser.deleteSpace(id) }
        }
    }
}

/// メニューの項目に、その場の処理を結びつける
@MainActor
final class Action: NSObject {
    let item: NSMenuItem
    private let handler: () -> Void

    init(_ title: String, _ handler: @escaping () -> Void) {
        self.handler = handler
        item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        super.init()
        item.target = self
        item.action = #selector(run)
        item.representedObject = self // メニューが生きている間、自分を保つ
    }

    @objc private func run() { handler() }
}

/// サイドバーの右端をつかんで幅を変える（200〜400pt）
@MainActor
private final class ResizeHandle: NSView {
    var onDrag: ((CGFloat, Bool) -> Void)?
    private var start: CGFloat = 0

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) { start = event.locationInWindow.x }

    override func mouseDragged(with event: NSEvent) {
        onDrag?(event.locationInWindow.x - start, false)
        start = event.locationInWindow.x
    }

    override func mouseUp(with event: NSEvent) { onDrag?(0, true) }
}
