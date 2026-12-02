import AppKit

/// サイドバー（9.1）。上から：今のページのドメイン、お気に入り、Space 名・ピン留め・区切り線・タブ、Space の切り替え欄。
/// 上端の 38pt は信号機のボタンの場所で、つかんでウィンドウを動かせる
@MainActor
final class SidebarView: NSView {
    private let browser: Browser
    let domain = DomainPill()
    private let favorites: FavoritesGrid
    private let outline: SidebarOutline
    private let switcher: SpaceSwitcher
    private let resizeHandle = ResizeHandle()
    private var swipe: CGFloat = 0
    private var isSwiping = false

    var onNewTab: (() -> Void)?
    var onEditURL: (() -> Void)?
    var onResize: ((CGFloat, _ done: Bool) -> Void)?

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
        for view in [domain, favorites, outline, switcher, resizeHandle] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let inset: CGFloat = 10
        NSLayoutConstraint.activate([
            domain.topAnchor.constraint(equalTo: topAnchor, constant: 38),
            domain.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            domain.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            favorites.topAnchor.constraint(equalTo: domain.bottomAnchor, constant: 10),
            favorites.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset),
            favorites.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            outline.topAnchor.constraint(equalTo: favorites.bottomAnchor, constant: 6),
            outline.leadingAnchor.constraint(equalTo: leadingAnchor),
            outline.trailingAnchor.constraint(equalTo: trailingAnchor),
            outline.bottomAnchor.constraint(equalTo: switcher.topAnchor),
            switcher.leadingAnchor.constraint(equalTo: leadingAnchor),
            switcher.trailingAnchor.constraint(equalTo: trailingAnchor),
            switcher.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            resizeHandle.topAnchor.constraint(equalTo: topAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: bottomAnchor),
            resizeHandle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 3),
            resizeHandle.widthAnchor.constraint(equalToConstant: 6),
        ])

        domain.onClick = { [weak self] in self?.onEditURL?() }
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

    func render() {
        domain.show(browser.selectedTab?.url)
        favorites.render()
        outline.render()
        switcher.render()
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
            menu.addItem(Action("削除") { [weak self] in self?.browser.deleteFolder(id) }.item)
            return menu
        }
        guard let place = browser.state.place(of: id) else { return nil }
        if place.isSaved {
            menu.addItem(Action("登録したページに戻る") { [weak self] in self?.browser.returnToSaved(id) }.item)
            menu.addItem(Action("今のページを登録し直す") { [weak self] in self?.browser.saveCurrentURL(id) }.item)
            menu.addItem(.separator())
        }
        menu.addItem(Action("名前を変更") { [weak self] in self?.rename(id) }.item)
        switch place {
        case .tab:
            menu.addItem(Action("ピン留めする") { [weak self] in self?.browser.togglePin(id) }.item)
            menu.addItem(.separator())
            menu.addItem(Action("閉じる") { [weak self] in self?.browser.closeTab(id) }.item)
        case .pinned, .favorite:
            menu.addItem(Action("削除") { [weak self] in self?.browser.deleteItem(id) }.item)
        }
        return menu
    }

    /// ピン留めの区分（Space 名の行と、行のない所）
    private func sectionMenu() -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(Action("新しいフォルダ") { [weak self] in
            guard let self else { return }
            let id = self.browser.createFolder()
            self.outline.beginRenaming(id)
        }.item)
        menu.addItem(Action("Space を編集…") { [weak self] in
            guard let self else { return }
            self.showSpaceEditor(self.browser.activeSpace.id)
        }.item)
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
        let popover = NSPopover()
        popover.contentViewController = editor
        popover.behavior = .transient
        editor.onDone = { [weak popover] in popover?.close() }
        popover.show(relativeTo: switcher.bounds, of: switcher, preferredEdge: .maxY)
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
