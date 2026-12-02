import AppKit

/// サイドバーの一覧（9.1）：Space 名、ピン留め（フォルダを含む）、区切り線、新しいタブ、タブ。
/// NSOutlineView を行の再利用つきで使い、行の高さは固定。並びが変わらなければ、変わった行だけを描き直す
@MainActor
final class SidebarOutline: NSScrollView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    final class Row: NSObject {
        enum Kind { case header, folder, tab, divider, newTab }
        let id: UUID
        var kind: Kind
        var title = ""
        var url: URL?
        /// ピン留めが登録した URL から離れている
        var isAway = false
        /// 「タブ」の区分の行（閉じるボタンを出す）
        var isTab = false
        var isOpen = false
        var children: [Row] = []

        init(id: UUID, kind: Kind) {
            self.id = id
            self.kind = kind
        }
    }

    private let browser: Browser
    private let favicons: FaviconStore
    private let outline = Outline()
    private var roots: [Row] = []
    private var rows: [UUID: Row] = [:]
    private var signature: [String] = []
    private var isSyncing = false
    private var renaming: UUID?
    var onNewTab: (() -> Void)?
    var itemMenu: ((UUID) -> NSMenu?)?
    var sectionMenu: (() -> NSMenu?)?
    /// 横向きの 2 本指スワイプ（Space の切り替え）を外へ渡す
    var onHorizontalScroll: ((NSEvent) -> Bool)?

    private static let headerID = UUID(), dividerID = UUID(), newTabID = UUID()

    init(browser: Browser, favicons: FaviconStore) {
        self.browser = browser
        self.favicons = favicons
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowHeight = Theme.rowHeight
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.backgroundColor = .clear
        outline.style = .plain
        outline.selectionHighlightStyle = .regular
        outline.indentationPerLevel = 14
        outline.indentationMarkerFollowsCell = false
        outline.focusRingType = .none
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked)
        outline.registerForDraggedTypes([.vamosItem])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.draggingDestinationFeedbackStyle = .gap
        outline.menuProvider = { [weak self] row in self?.menu(forRow: row) }
        documentView = outline
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func scrollWheel(with event: NSEvent) {
        if onHorizontalScroll?(event) == true { return }
        super.scrollWheel(with: event)
    }

    // MARK: - 描画

    func render() {
        guard renaming == nil else { return }
        let space = browser.activeSpace
        let header = row(Self.headerID, .header)
        header.title = space.name
        let pinned: [Row] = space.pinned.map { row(for: $0, isTab: false) }
        let tabs: [Row] = space.tabs.map { row(for: Node.tab($0), isTab: true) }
        let middle: [Row] = [row(Self.dividerID, .divider), row(Self.newTabID, .newTab)]
        roots = [header] + pinned + middle + tabs

        let newSignature = Self.signature(roots)
        if newSignature != signature {
            signature = newSignature
            outline.reloadData()
            expandOpenFolders(roots)
        } else {
            // 並びが同じなら、見えている行だけを描き直す
            let visible = outline.rows(in: outline.visibleRect)
            if visible.length > 0 {
                outline.reloadData(forRowIndexes: IndexSet(integersIn: visible.location..<NSMaxRange(visible)), columnIndexes: [0])
            }
        }
        syncSelection()
    }

    private static func signature(_ rows: [Row]) -> [String] {
        rows.flatMap { row in ["\(row.id)\(row.kind)\(row.isOpen)"] + signature(row.children) }
    }

    private func expandOpenFolders(_ rows: [Row]) {
        for row in rows where row.kind == .folder {
            if row.isOpen {
                outline.expandItem(row)
                expandOpenFolders(row.children)
            } else {
                outline.collapseItem(row)
            }
        }
    }

    private func syncSelection() {
        isSyncing = true
        defer { isSyncing = false }
        if let id = browser.selectedTabID, let row = rows[id], outline.row(forItem: row) >= 0 {
            let index = outline.row(forItem: row)
            if outline.selectedRow != index {
                outline.selectRowIndexes([index], byExtendingSelection: false)
                outline.scrollRowToVisible(index)
            }
        } else {
            outline.deselectAll(nil)
        }
    }

    private func row(_ id: UUID, _ kind: Row.Kind) -> Row {
        let row = rows[id] ?? Row(id: id, kind: kind)
        rows[id] = row
        return row
    }

    private func row(for node: Node, isTab: Bool) -> Row {
        switch node {
        case .tab(let tab):
            let r = row(tab.id, .tab)
            r.title = tab.customTitle ?? tab.title
            r.url = isTab ? tab.url : (tab.savedURL ?? tab.url)
            r.isAway = !isTab && tab.savedURL.map { !Self.samePage($0, tab.url) } ?? false
            r.isTab = isTab
            r.children = []
            return r
        case .folder(let folder):
            let r = row(folder.id, .folder)
            r.title = folder.name
            r.isOpen = folder.isOpen
            var children: [Row] = []
            for child in folder.children { children.append(row(for: child, isTab: false)) }
            r.children = children
            return r
        }
    }

    /// ページ内の移動（# 以降）は同じページとみなす
    private static func samePage(_ a: URL, _ b: URL) -> Bool {
        var a = URLComponents(url: a, resolvingAgainstBaseURL: false), b = URLComponents(url: b, resolvingAgainstBaseURL: false)
        a?.fragment = nil
        b?.fragment = nil
        return a?.url == b?.url
    }

    // MARK: - 操作

    @objc private func clicked() {
        let index = outline.clickedRow
        guard index >= 0, let row = outline.item(atRow: index) as? Row else { return }
        switch row.kind {
        case .folder: browser.setFolderOpen(row.id, !row.isOpen) // フォルダはクリックで開閉する
        case .newTab: onNewTab?()
        default: break
        }
    }

    fileprivate func close(_ id: UUID) { browser.closeTab(id) }
    fileprivate func returnToSaved(_ id: UUID) { browser.returnToSaved(id) }

    /// 行の名前をその場で編集する
    func beginRenaming(_ id: UUID) {
        guard let row = rows[id] else { return }
        let index = outline.row(forItem: row)
        guard index >= 0, let cell = outline.view(atColumn: 0, row: index, makeIfNecessary: true) as? Cell else { return }
        renaming = id
        cell.title.isEditable = true
        cell.title.delegate = self
        window?.makeFirstResponder(cell.title)
        cell.title.currentEditor()?.selectAll(nil)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let id = renaming else { return }
        field.isEditable = false
        renaming = nil
        browser.rename(id, to: field.stringValue)
    }

    private func menu(forRow index: Int) -> NSMenu? {
        guard index >= 0, let row = outline.item(atRow: index) as? Row else { return sectionMenu?() }
        switch row.kind {
        case .header, .divider: return sectionMenu?()
        case .newTab: return nil
        case .tab, .folder: return itemMenu?(row.id)
        }
    }

    // MARK: - NSOutlineViewDataSource

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Row)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Row)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Row)?.kind == .folder
    }

    // MARK: ドラッグ

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let row = item as? Row, row.kind == .tab || row.kind == .folder else { return nil }
        return SidebarDrag.item(row.id)
    }

    /// 落とす先を、Browser の置き場所に読み替える
    private func destination(for item: Any?, index: Int, dragged: UUID) -> Browser.Destination? {
        let isFolder = browser.activeSpace.pinned.folder(dragged) != nil
        if let row = item as? Row {
            switch row.kind {
            case .folder:
                return .pinned(parent: row.id, index: index < 0 ? Int.max : index)
            case .tab:
                return nil // タブの上に重ねる（分割）は v0.3
            default:
                return nil
            }
        }
        let pinnedCount = browser.activeSpace.pinned.count
        let tabsStart = 1 + pinnedCount + 2
        if index < 0 { return nil }
        if index <= 1 + pinnedCount { return .pinned(parent: nil, index: max(0, index - 1)) }
        if isFolder { return nil }
        return .tabs(index: max(0, index - tabsStart))
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let id = SidebarDrag.id(from: info) else { return [] }
        if let row = item as? Row, row.kind == .tab {
            // 行の上に落とそうとしたら、その行の手前に落とす
            let parent = outlineView.parent(forItem: row)
            let siblings = (parent as? Row)?.children ?? roots
            guard let i = siblings.firstIndex(of: row) else { return [] }
            outlineView.setDropItem(parent, dropChildIndex: i)
            return destination(for: parent, index: i, dragged: id) != nil ? .move : []
        }
        return destination(for: item, index: index, dragged: id) != nil ? .move : []
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let id = SidebarDrag.id(from: info), let destination = destination(for: item, index: index, dragged: id) else { return false }
        browser.move(id, to: destination)
        return true
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        RowView()
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        switch (item as? Row)?.kind {
        case .header: 26
        case .divider: 13
        default: Theme.rowHeight
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? Row else { return nil }
        switch row.kind {
        case .divider:
            return outlineView.makeView(withIdentifier: Divider.identifier, owner: nil) ?? Divider()
        default:
            let cell = outlineView.makeView(withIdentifier: Cell.identifier, owner: nil) as? Cell ?? Cell()
            cell.outline = self
            cell.configure(row, image: icon(for: row))
            return cell
        }
    }

    private func icon(for row: Row) -> NSImage? {
        switch row.kind {
        case .tab: favicons.image(for: row.url) ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        case .folder: NSImage(systemSymbolName: row.isOpen ? "folder" : "folder.fill", accessibilityDescription: nil)
        case .newTab: NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        default: nil
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? Row)?.kind == .tab
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing, let row = outline.item(atRow: outline.selectedRow) as? Row, row.kind == .tab else { return }
        browser.selectTab(row.id)
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isSyncing, let row = notification.userInfo?["NSObject"] as? Row, !row.isOpen else { return }
        browser.setFolderOpen(row.id, true)
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isSyncing, let row = notification.userInfo?["NSObject"] as? Row, row.isOpen else { return }
        browser.setFolderOpen(row.id, false)
    }
}

// MARK: - 部品

/// 開閉の三角を出さない（フォルダはクリックで開閉する）。右クリックの対象を行ごとに決める
@MainActor
private final class Outline: NSOutlineView {
    var menuProvider: ((Int) -> NSMenu?)?

    override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

/// 選択は白く浮かせ、ホバーは淡く塗る。角は丸める
@MainActor
private final class RowView: NSTableRowView {
    private var hovered = false {
        didSet {
            needsDisplay = true
            (view(atColumn: 0) as? Cell)?.isHovered = hovered
        }
    }
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func prepareForReuse() {
        super.prepareForReuse()
        hovered = false
    }

    private var shape: NSBezierPath {
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0), xRadius: Theme.cornerRadius, yRadius: Theme.cornerRadius)
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(Theme.isDark(effectiveAppearance) ? 0.3 : 0.08)
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        Theme.fill(.selected, effectiveAppearance).setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard hovered, !isSelected else { return }
        Theme.fill(.hover, effectiveAppearance).setFill()
        shape.fill()
    }

    override var isEmphasized: Bool { get { false } set {} }
}

@MainActor
private final class Divider: NSView {
    static let identifier = NSUserInterfaceItemIdentifier("divider")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.12).setFill()
        NSRect(x: 14, y: bounds.midY, width: bounds.width - 28, height: 1).fill()
    }
}

@MainActor
private final class Cell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("cell")
    weak var outline: SidebarOutline?
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    private let accessory = NSButton()
    private var row: SidebarOutline.Row?
    var isHovered = false { didSet { updateAccessory() } }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        title.translatesAutoresizingMaskIntoConstraints = false
        title.lineBreakMode = .byTruncatingTail
        title.cell?.isScrollable = false
        title.focusRingType = .none
        accessory.translatesAutoresizingMaskIntoConstraints = false
        accessory.isBordered = false
        accessory.contentTintColor = .secondaryLabelColor
        accessory.target = self
        accessory.action = #selector(accessoryClicked)
        addSubview(icon)
        addSubview(title)
        addSubview(accessory)
        imageView = icon
        textField = title
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            title.centerYAnchor.constraint(equalTo: centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: accessory.leadingAnchor, constant: -4),
            accessory.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            accessory.centerYAnchor.constraint(equalTo: centerYAnchor),
            accessory.widthAnchor.constraint(equalToConstant: 18),
            accessory.heightAnchor.constraint(equalToConstant: 18),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: SidebarOutline.Row, image: NSImage?) {
        self.row = row
        icon.image = image
        icon.contentTintColor = .secondaryLabelColor
        title.stringValue = row.title
        title.isEditable = false
        switch row.kind {
        case .header:
            title.font = .systemFont(ofSize: 11.5, weight: .semibold)
            title.textColor = .secondaryLabelColor
            icon.isHidden = true
        case .newTab:
            title.stringValue = "新しいタブ"
            title.font = .systemFont(ofSize: 13)
            title.textColor = .secondaryLabelColor
            icon.isHidden = false
        default:
            title.font = .systemFont(ofSize: 13)
            title.textColor = .labelColor
            icon.isHidden = false
        }
        updateAccessory()
    }

    /// タブはホバーで閉じるボタン。登録した URL から離れたピン留めは、戻るボタンを常に出す（別の場所にいる印を兼ねる）
    private func updateAccessory() {
        guard let row else { return accessory.isHidden = true }
        if row.kind == .tab && row.isAway {
            accessory.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: "登録したページに戻る")
            accessory.toolTip = "登録したページに戻る"
            accessory.isHidden = false
        } else if row.kind == .tab && row.isTab && isHovered {
            accessory.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "閉じる")
            accessory.toolTip = "閉じる"
            accessory.isHidden = false
        } else {
            accessory.isHidden = true
        }
        accessory.image = accessory.image?.withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
    }

    @objc private func accessoryClicked() {
        guard let row else { return }
        if row.isAway { outline?.returnToSaved(row.id) } else { outline?.close(row.id) }
    }
}
