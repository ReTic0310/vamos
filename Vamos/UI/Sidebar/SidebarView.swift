import AppKit

/// サイドバー（9.1）。Arc と同じ並び：
/// 最上段（信号機・サイドバーの切り替え・戻る・進む・再読み込み）、お気に入り、Space 名・ピン留め・区切り線・新しいタブ・タブ、最下部の Space の切り替え。
/// 固定しているときは窓の地の上にそのまま載り、隠しているときは自分で地を持って重なる
@MainActor
final class SidebarView: NSView {
    private let browser: Browser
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

    init(browser: Browser, favicons: FaviconStore) {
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
        let colors = Theme.colors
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

    /// Space を切り替えたら、並びの向きに合わせて中身を横に滑らせる（Arc と同じ）
    private func slide(from old: UUID, to new: UUID) {
        guard !Theme.reduceMotion, let layer = pane.layer,
              let a = browser.state.spaces.firstIndex(where: { $0.id == old }),
              let b = browser.state.spaces.firstIndex(where: { $0.id == new }) else { return }
        let transition = CATransition()
        transition.type = .push
        transition.subtype = b > a ? .fromRight : .fromLeft
        transition.duration = 0.24
        transition.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
        layer.add(transition, forKey: "space")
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

    /// お気に入り・ピン留め・タブ・フォルダ
    private func itemMenu(_ id: UUID) -> NSMenu? {
        let menu = NSMenu()
        if browser.activeSpace.pinned.folder(id) != nil {
            menu.addItem(Action("名前を変更") { [weak self] in self?.outline.beginRenaming(id) }.item)
            menu.addItem(Action("フォルダを削除") { [weak self] in self?.browser.deleteFolder(id) }.item)
            return menu
        }
        guard let place = browser.state.place(of: id) else { return nil }
        if place.isSaved {
            menu.addItem(Action("登録したページに戻る") { [weak self] in self?.browser.returnToSaved(id) }.item)
            menu.addItem(Action("今のページを登録し直す") { [weak self] in self?.browser.saveCurrentURL(id) }.item)
            menu.addItem(.separator())
        }
        // 分割（9.13）：今のタブと並べる・解く
        if let split = browser.activeSpace.split, split.contains(id) {
            menu.addItem(Action("分割を解く") { [weak self] in self?.browser.unsplit() }.item)
        } else if let current = browser.selectedTabID, current != id {
            menu.addItem(Action("今のタブと並べる") { [weak self] in self?.browser.makeSplit(left: current, right: id) }.item)
        }
        // 音が鳴っている・消してあるタブ
        switch audioState?(id) ?? .silent {
        case .playing: menu.addItem(Action("このタブの音を消す") { [weak self] in self?.onToggleMute?(id) }.item)
        case .muted: menu.addItem(Action("このタブの音を戻す") { [weak self] in self?.onToggleMute?(id) }.item)
        case .silent: break
        }
        menu.addItem(Action("名前を変更") { [weak self] in self?.rename(id) }.item)
        if let url = browser.state.tab(id).map({ $0.savedURL ?? $0.url }) {
            menu.addItem(Action("リンクをコピー") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }.item)
        }
        switch place {
        case .tab:
            menu.addItem(Action("ピン留めする") { [weak self] in self?.browser.togglePin(id) }.item)
            menu.addItem(Action("お気に入りに追加") { [weak self] in
                guard let self else { return }
                let count = self.browser.state.profile(self.browser.activeSpace.profileID)?.favorites.count ?? 0
                self.browser.move(id, to: .favorites(index: count))
            }.item)
            addMoveToSpace(menu, id)
            menu.addItem(.separator())
            menu.addItem(Action("タブを閉じる") { [weak self] in self?.browser.closeTab(id) }.item)
        case .pinned:
            menu.addItem(Action("ピン留めを外す") { [weak self] in self?.browser.togglePin(id) }.item)
            addMoveToSpace(menu, id)
            menu.addItem(.separator())
            menu.addItem(Action("削除") { [weak self] in self?.browser.deleteItem(id) }.item)
        case .favorite:
            menu.addItem(.separator())
            menu.addItem(Action("お気に入りから削除") { [weak self] in self?.browser.deleteItem(id) }.item)
        }
        return menu
    }

    /// ほかの Space へ移す
    private func addMoveToSpace(_ menu: NSMenu, _ id: UUID) {
        let others = browser.state.spaces.filter { $0.id != browser.state.activeSpaceID }
        guard !others.isEmpty else { return }
        let sub = NSMenu()
        for space in others {
            sub.addItem(Action(space.name) { [weak self] in self?.browser.move(id, to: .space(space.id)) }.item)
        }
        let item = NSMenuItem(title: "Space へ移動", action: nil, keyEquivalent: "")
        item.submenu = sub
        menu.addItem(item)
    }

    /// ピン留めの区分（Space 名の行と、行のない所）
    private func sectionMenu() -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(Action("新しいフォルダ") { [weak self] in
            guard let self else { return }
            let id = self.browser.createFolder()
            self.outline.beginRenaming(id)
        }.item)
        menu.addItem(.separator())
        menu.addItem(Action("Space を編集…") { [weak self] in
            guard let self else { return }
            self.showSpaceEditor(self.browser.activeSpace.id)
        }.item)
        let delete = Action("Space を削除…") { [weak self] in
            guard let self else { return }
            self.confirmDeleteSpace(self.browser.activeSpace.id)
        }.item
        delete.isEnabled = browser.state.spaces.count > 1
        menu.autoenablesItems = false
        menu.addItem(delete)
        return menu
    }

    private func spaceMenu(_ id: UUID) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(Action("編集…") { [weak self] in self?.showSpaceEditor(id) }.item)
        let delete = Action("削除…") { [weak self] in self?.confirmDeleteSpace(id) }.item
        delete.isEnabled = browser.state.spaces.count > 1
        menu.autoenablesItems = false
        menu.addItem(delete)
        return menu
    }

    /// お気に入りはタイルに名前がないので、小さな窓で聞く。ほかは行の中で直接編集する
    func rename(_ id: UUID) {
        guard case .favorite? = browser.state.place(of: id) else { return outline.beginRenaming(id) }
        guard let window, let tab = browser.state.tab(id) else { return }
        let alert = NSAlert()
        alert.messageText = "名前を変更"
        let field = NSTextField(string: tab.customTitle ?? tab.title)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "変更")
        alert.addButton(withTitle: "キャンセル")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            if response == .alertFirstButtonReturn { self?.browser.rename(id, to: field.stringValue) }
        }
    }

    // MARK: - Space の作成・編集・削除

    /// nil なら新しい Space を作る
    func showSpaceEditor(_ id: UUID?) {
        let editor = SpaceEditor(browser: browser, spaceID: id)
        // カラーパネルを使っても閉じないように、外の窓の操作では閉じない
        let popover = SolidPopover.make(editor, behavior: .semitransient)
        editor.onDone = { [weak popover] in popover?.close() }
        let anchor = switcher.anchor(for: id)
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    func confirmDeleteSpace(_ id: UUID) {
        guard let window, let space = browser.state.space(id), browser.state.spaces.count > 1 else { return }
        let alert = NSAlert()
        alert.messageText = "Space「\(space.name)」を削除しますか？"
        alert.informativeText = "この Space のピン留めとタブも消えます。"
        alert.addButton(withTitle: "削除")
        alert.addButton(withTitle: "キャンセル")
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
