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
        /// 音が鳴っている・消してある（読み込み済みのタブだけ）
        var audio: PageAudio.State = .silent
        /// 分割の組に入っている（括って示す。9.13）
        var inSplit = false
        var children: [Row] = []

        init(id: UUID, kind: Kind) {
            self.id = id
            self.kind = kind
        }
    }

    private let browser: WindowBrowser
    private let favicons: FaviconStore
    private let outline = Outline()
    private var roots: [Row] = []
    private var rows: [UUID: Row] = [:]
    private var signature: [Shape] = []
    /// 持っている行の数（テスト用）
    var cachedRowCount: Int { rows.count }
    private var isSyncing = false
    private var renaming: UUID?
    var onNewTab: (() -> Void)?
    var itemMenu: ((UUID) -> NSMenu?)?
    var sectionMenu: (() -> NSMenu?)?
    /// 横向きの 2 本指スワイプ（Space の切り替え）を外へ渡す
    var onHorizontalScroll: ((NSEvent) -> Bool)?
    var audioState: ((UUID) -> PageAudio.State)?
    var onToggleMute: ((UUID) -> Void)?
    /// ポインタが閉じたフォルダの行に載った（id と行）・離れた（nil）。中身の一覧を出すため（FolderPeek）
    var onFolderHover: ((UUID?, NSView?) -> Void)?

    private static let dividerID = UUID(), newTabID = UUID()

    init(browser: WindowBrowser, favicons: FaviconStore) {
        self.browser = browser
        self.favicons = favicons
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowHeight = Theme.rowHeight
        outline.intercellSpacing = NSSize(width: 0, height: 2)
        outline.usesAutomaticRowHeights = false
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
        contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        automaticallyAdjustsContentInsets = false
        useThinScroller()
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
        let pinned: [Row] = space.pinned.map { row(for: $0, isTab: false) }
        let tabs: [Row] = space.tabs.map { row(for: Node.tab($0), isTab: true) }
        // Space の名前は区切り線の左に小さく出す（Arc と同じく、ピン留めの上には見出しを置かない）
        let divider = row(Self.dividerID, .divider)
        divider.title = space.name
        let middle: [Row] = [divider, row(Self.newTabID, .newTab)]
        roots = pinned + middle + tabs
        // 今の並びにない行は手放す（閉じたタブやほかの Space の行を、描き直すたびに溜めない）
        var live: [UUID: Row] = [:]
        func collect(_ list: [Row]) {
            for row in list {
                live[row.id] = row
                collect(row.children)
            }
        }
        collect(roots)
        rows = live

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

    /// 並びの形（行の ID・種類・開閉）。文字にせずに比べる（タブが多いと、描き直すたびの文字づくりが重い）
    private struct Shape: Equatable {
        let id: UUID
        let kind: Row.Kind
        let isOpen: Bool
    }

    private static func signature(_ rows: [Row]) -> [Shape] {
        var shapes: [Shape] = []
        func add(_ list: [Row]) {
            for row in list {
                shapes.append(Shape(id: row.id, kind: row.kind, isOpen: row.isOpen))
                add(row.children)
            }
        }
        add(rows)
        return shapes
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
            r.audio = audioState?(tab.id) ?? .silent
            r.inSplit = browser.activeSpace.split?.contains(tab.id) == true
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

    fileprivate func showSectionMenu(from view: NSView) {
        guard let menu = sectionMenu?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }
    fileprivate func returnToSaved(_ id: UUID) { browser.returnToSaved(id) }

    /// 区切り線の Space 名をその場で編集する（右クリックの「名前を変更…」）
    func beginRenamingSpace() {
        guard let row = rows[Self.dividerID] else { return }
        let index = outline.row(forItem: row)
        guard index >= 0, let divider = outline.view(atColumn: 0, row: index, makeIfNecessary: true) as? Divider else { return }
        outline.scrollRowToVisible(index)
        let id = browser.activeSpace.id
        divider.beginEditing { [weak self] name in self?.browser.updateSpace(id, name: name) }
    }

    /// 行の名前をその場で編集する
    func beginRenaming(_ id: UUID) {
        guard let row = rows[id] else { return }
        let index = outline.row(forItem: row)
        guard index >= 0, let cell = outline.view(atColumn: 0, row: index, makeIfNecessary: true) as? Cell else { return }
        renaming = id
        cell.title.isEditable = true
        cell.title.drawsBackground = false
        cell.title.delegate = self
        window?.makeFirstResponder(cell.title)
        // 編集中も行の見た目のまま（黒い欄を出さない）。選択の色と挿入点は Space の色に合わせる
        if let editor = cell.title.currentEditor() as? NSTextView {
            let colors = themeColors
            editor.drawsBackground = false
            editor.backgroundColor = .clear
            editor.insertionPointColor = colors.fg
            editor.selectedTextAttributes = [.backgroundColor: colors.fg.withAlphaComponent(0.2), .foregroundColor: colors.fg]
            editor.selectAll(nil)
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, let id = renaming else { return }
        // 入力の部品（フィールドエディタ）はウィンドウで共有するので、ほかの欄のために元へ戻す
        if let editor = notification.userInfo?["NSFieldEditor"] as? NSTextView {
            editor.insertionPointColor = .textInsertionPointColor
            editor.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor, .foregroundColor: NSColor.selectedTextColor]
        }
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
                return nil // タブの上には落とさない（分割は Web 表示の左右へ落とす。9.13）
            default:
                return nil
            }
        }
        let pinnedCount = browser.activeSpace.pinned.count
        let tabsStart = pinnedCount + 2
        if index < 0 { return nil }
        if index <= pinnedCount { return .pinned(parent: nil, index: index) }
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
        guard let id = SidebarDrag.id(from: info) else { return false }
        guard let destination = destination(for: item, index: index, dragged: id) else { return false }
        browser.move(id, to: destination)
        return true
    }

    // MARK: - NSOutlineViewDelegate

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let view = RowView()
        view.onHover = { [weak self] rowView, hovered in self?.rowHovered(rowView, hovered) }
        return view
    }

    private func rowHovered(_ rowView: NSTableRowView, _ hovered: Bool) {
        let index = outline.row(for: rowView)
        let row = index >= 0 ? outline.item(atRow: index) as? Row : nil
        if hovered {
            if let row, row.kind == .folder, !row.isOpen {
                hoveredFolderRow = rowView
                onFolderHover?(row.id, rowView)
            } else {
                hoveredFolderRow = nil
                onFolderHover?(nil, nil)
            }
        } else if hoveredFolderRow === rowView {
            hoveredFolderRow = nil
            onFolderHover?(nil, nil)
        }
    }
    private weak var hoveredFolderRow: NSTableRowView?

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        switch (item as? Row)?.kind {
        case .header: 36
        case .divider: 30
        default: Theme.rowHeight
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? Row else { return nil }
        switch row.kind {
        case .divider:
            let divider = outlineView.makeView(withIdentifier: Divider.identifier, owner: nil) as? Divider ?? Divider()
            divider.configure(name: row.title, icon: SpaceIcon(browser.activeSpace.icon), canClear: !browser.activeSpace.tabs.isEmpty) { [weak self] in self?.browser.clearTabs() }
            return divider
        default:
            let cell = outlineView.makeView(withIdentifier: Cell.identifier, owner: nil) as? Cell ?? Cell()
            cell.outline = self
            cell.configure(row, image: icon(for: row))
            return cell
        }
    }

    private func icon(for row: Row) -> NSImage? {
        switch row.kind {
        case .tab: favicons.image(for: row.url) ?? Theme.symbol("globe", size: 13, weight: .regular)
        case .folder: Theme.symbol(row.isOpen ? "folder" : "folder.fill", size: 13, weight: .regular)
        case .newTab: Theme.symbol("plus", size: 13, weight: .medium)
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

    /// 開閉の三角の分の空きを取らない（左に謎の余白ができる）。フォルダの中だけ字下げする
    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var frame = super.frameOfCell(atColumn: column, row: row)
        let x = CGFloat(max(0, level(forRow: row))) * indentationPerLevel
        frame.size.width = bounds.width - x
        frame.origin.x = x
        return frame
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

/// 選択は白く浮かせ、ホバーは淡く塗る。角は丸める
@MainActor
private final class RowView: NSTableRowView {
    var onHover: ((RowView, Bool) -> Void)?
    private var hovered = false {
        didSet {
            if oldValue != hovered { onHover?(self, hovered) }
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

    /// 上下を少し空け、選んでいる行とホバーの行が並んでもくっつかないようにする
    private var shape: NSBezierPath {
        NSBezierPath(roundedRect: bounds.insetBy(dx: Theme.sidebarInset, dy: 1.5), xRadius: Theme.rowRadius, yRadius: Theme.rowRadius)
    }

    /// 選んでいる行は白く浮かせる（Arc と同じ）
    override func drawSelection(in dirtyRect: NSRect) {
        let colors = themeColors
        let shadow = NSShadow()
        shadow.shadowColor = colors.activeShadow
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 2
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        colors.active.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        // 区切り線の行は塗らない（押せる行に見せない）
        guard (hovered || isDropTarget), !isSelected, view(atColumn: 0) is Cell else { return }
        themeColors.hover.setFill()
        shape.fill()
    }

    override var isTargetForDropOperation: Bool {
        didSet { needsDisplay = true }
    }

    private var isDropTarget: Bool { isTargetForDropOperation }

    override var isEmphasized: Bool { get { false } set {} }
}

/// 区切り線（Arc と同じ）。左に Space の名前を小さく、ホバーすると右に「クリア」（タブをすべて閉じる）を出す
@MainActor
private final class Divider: HoverView, NSTextFieldDelegate {
    static let identifier = NSUserInterfaceItemIdentifier("divider")
    private let name = NSTextField(labelWithString: "")
    private let clear = ClearButton()
    private var canClear = false

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        name.font = .systemFont(ofSize: 11, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        name.isBordered = false
        name.drawsBackground = false
        name.focusRingType = .none
        addSubview(name)
        addSubview(clear)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(name text: String, icon: SpaceIcon?, canClear: Bool, onClear: @escaping () -> Void) {
        guard !isEditing else { return }
        // アイコンがあれば名前の前に添える（絵文字はそのまま、記号は文字と同じ色の小さな絵）
        let title = NSMutableAttributedString()
        switch icon {
        case .emoji(let value)?:
            title.append(NSAttributedString(string: value + " "))
        case .symbol(let symbol)?:
            if let image = Theme.symbol(symbol, size: 10, weight: .semibold)?.tinted(themeColors.fg3) {
                let attachment = NSTextAttachment()
                attachment.image = image
                attachment.bounds = NSRect(x: 0, y: -1, width: image.size.width, height: image.size.height)
                title.append(NSAttributedString(attachment: attachment))
                title.append(NSAttributedString(string: " "))
            }
        case nil:
            break
        }
        title.append(NSAttributedString(string: text))
        title.addAttributes([.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: themeColors.fg3], range: NSRange(location: 0, length: title.length))
        plainName = text
        name.attributedStringValue = title
        name.sizeToFit()
        name.textColor = themeColors.fg3
        self.canClear = canClear
        clear.onClick = onClear
        hoverChanged()
    }

    // MARK: 名前の変更（その場で書き換える）

    private var plainName = ""
    private var isEditing = false
    private var onCommit: ((String) -> Void)?

    func beginEditing(_ commit: @escaping (String) -> Void) {
        onCommit = commit
        isEditing = true
        name.stringValue = plainName
        name.textColor = themeColors.fg
        name.isEditable = true
        name.delegate = self
        needsLayout = true
        window?.makeFirstResponder(name)
        if let editor = name.currentEditor() as? NSTextView {
            let colors = themeColors
            editor.drawsBackground = false
            editor.insertionPointColor = colors.fg
            editor.selectedTextAttributes = [.backgroundColor: colors.fg.withAlphaComponent(0.2), .foregroundColor: colors.fg]
            editor.selectAll(nil)
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard isEditing else { return }
        if let editor = notification.userInfo?["NSFieldEditor"] as? NSTextView {
            editor.insertionPointColor = .textInsertionPointColor
            editor.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor, .foregroundColor: NSColor.selectedTextColor]
        }
        isEditing = false
        name.isEditable = false
        let text = name.stringValue.trimmingCharacters(in: .whitespaces)
        name.textColor = themeColors.fg3
        if !text.isEmpty, text != plainName { onCommit?(text) } else { name.stringValue = plainName }
        onCommit = nil
        needsLayout = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        name.stringValue = plainName
        window?.makeFirstResponder(nil)
        return true
    }

    override func hoverChanged() {
        clear.isHidden = !(isHovered && canClear)
        needsLayout = true
        needsDisplay = true
    }

    // 行の幅は後から決まる。決まったら並べ直す（最初の幅 0 で名前が縮んだままにならないように）
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
        needsDisplay = true
    }

    private var left: CGFloat { Theme.sidebarInset + 10 }
    private var right: CGFloat { Theme.sidebarInset + 4 }

    override func layout() {
        super.layout()
        let size = name.intrinsicContentSize
        let maxName = max(60, (bounds.width - left - right) * (isEditing ? 0.9 : 0.6))
        let fitted = name.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 1000, height: 100)) ?? size
        let width = isEditing ? maxName : min(ceil(fitted.width) + 2, maxName)
        name.frame = NSRect(x: left - 2, y: (bounds.height - fitted.height) / 2, width: width, height: ceil(fitted.height))
        let clearSize = clear.intrinsicContentSize
        clear.frame = NSRect(x: bounds.width - right - clearSize.width, y: (bounds.height - clearSize.height) / 2, width: clearSize.width, height: clearSize.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !isEditing else { return }
        let start = name.stringValue.isEmpty ? left : name.frame.maxX + 8
        let end = clear.isHidden ? bounds.width - right : clear.frame.minX - 6
        guard end > start else { return }
        themeColors.divider.setFill()
        NSRect(x: start, y: bounds.midY - 0.5, width: end - start, height: 1).fill()
    }
}

/// 区切り線の「クリア」（小さな文字のボタン）
@MainActor
private final class ClearButton: HoverView {
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: String(localized: "クリア"))

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        toolTip = String(localized: "この Space のタブをすべて閉じる（⌘⇧T で戻せる）")
        setAccessibilityRole(.button)
        setAccessibilityLabel(String(localized: "タブをクリア"))
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 文字の実際の大きさ（intrinsicContentSize は余白の分だけ足りず、末尾が切れていた）
    private var textSize: NSSize {
        let size = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 1000, height: 100)) ?? label.intrinsicContentSize
        return NSSize(width: ceil(size.width) + 2, height: ceil(size.height))
    }

    override var intrinsicContentSize: NSSize {
        let size = textSize
        return NSSize(width: size.width + 12, height: size.height + 4)
    }

    override func layout() {
        super.layout()
        let size = textSize
        label.frame = NSRect(x: 6, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let colors = themeColors
        label.textColor = isHovered ? colors.fg : colors.fg2
        if isHovered {
            colors.hover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

@MainActor
private final class Cell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("cell")
    weak var outline: SidebarOutline?
    let icon = NSImageView()
    let title = NSTextField(labelWithString: "")
    private let accessory = IconButton("xmark", "", size: 22)
    /// 音の印（鳴っている・消してあるタブだけ）。押すとそのタブの音を消す・戻す
    private let audioButton = IconButton("speaker.wave.2.fill", "", size: 22)
    /// 分割の組に入っている行の左端の線（2 つを括って示す）
    private let splitBar = NSView()
    private var row: SidebarOutline.Row?
    private var titleTrailing: NSLayoutConstraint!
    private var titleBeforeAudio: NSLayoutConstraint!
    /// × や戻るのボタンが出ているときは、題名をその手前で切る（「…」と重ねない）
    private var titleBeforeAccessory: NSLayoutConstraint!
    private var audioAtEdge: NSLayoutConstraint!
    private var audioBeforeAccessory: NSLayoutConstraint!
    private var titleCenter: NSLayoutConstraint!
    var isHovered = false { didSet { updateAccessory() } }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        title.translatesAutoresizingMaskIntoConstraints = false
        title.lineBreakMode = .byTruncatingTail
        title.cell?.isScrollable = false
        title.cell?.wraps = false
        title.maximumNumberOfLines = 1
        title.focusRingType = .none
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        accessory.symbolSize = 10.5
        accessory.onClick = { [weak self] in self?.accessoryClicked() }
        audioButton.symbolSize = 10.5
        audioButton.isHidden = true
        audioButton.onClick = { [weak self] in
            guard let self, let row = self.row else { return }
            self.outline?.onToggleMute?(row.id)
        }
        audioButton.translatesAutoresizingMaskIntoConstraints = false
        splitBar.wantsLayer = true
        splitBar.layer?.cornerRadius = 1.25
        splitBar.isHidden = true
        splitBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(splitBar)
        addSubview(icon)
        addSubview(title)
        addSubview(audioButton)
        addSubview(accessory)
        imageView = icon
        textField = title
        let left = Theme.sidebarInset + 10
        titleTrailing = title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -(Theme.sidebarInset + 8))
        titleCenter = title.centerYAnchor.constraint(equalTo: centerYAnchor)
        titleBeforeAudio = title.trailingAnchor.constraint(lessThanOrEqualTo: audioButton.leadingAnchor, constant: -2)
        titleBeforeAccessory = title.trailingAnchor.constraint(lessThanOrEqualTo: accessory.leadingAnchor, constant: -2)
        audioAtEdge = audioButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(Theme.sidebarInset + 6))
        audioBeforeAccessory = audioButton.trailingAnchor.constraint(equalTo: accessory.leadingAnchor)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: left),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            title.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            titleCenter,
            titleTrailing,
            accessory.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(Theme.sidebarInset + 6)),
            accessory.centerYAnchor.constraint(equalTo: centerYAnchor),
            audioButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            audioAtEdge,
            splitBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Theme.sidebarInset + 3),
            splitBar.centerYAnchor.constraint(equalTo: centerYAnchor),
            splitBar.widthAnchor.constraint(equalToConstant: 2.5),
            splitBar.heightAnchor.constraint(equalToConstant: 16),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ row: SidebarOutline.Row, image: NSImage?) {
        self.row = row
        let colors = themeColors
        icon.image = image
        icon.contentTintColor = colors.fg2
        title.stringValue = row.title
        title.isEditable = false
        switch row.kind {
        case .header:
            // Space の名前：上を空け、小さく薄く出す
            title.font = .systemFont(ofSize: 11.5, weight: .semibold)
            title.textColor = colors.fg2
            icon.isHidden = true
            titleCenter.constant = 5
        case .newTab:
            title.stringValue = String(localized: "新しいタブ")
            title.font = .systemFont(ofSize: Theme.textSize, weight: .medium)
            title.textColor = colors.fg2
            icon.isHidden = false
            titleCenter.constant = 0
        default:
            title.font = .systemFont(ofSize: Theme.textSize, weight: .medium)
            title.textColor = colors.fg
            icon.isHidden = false
            titleCenter.constant = 0
        }
        splitBar.isHidden = !(row.kind == .tab && row.inSplit)
        splitBar.layer?.backgroundColor = colors.accent.cgColor
        // 見出しの行は、アイコンの位置から文字を始める
        if row.kind == .header {
            icon.isHidden = true
        }
        updateAccessory()
    }

    /// タブはホバーで閉じるボタン。登録した URL から離れたピン留めは戻るボタンを常に出す（別の場所にいる印を兼ねる）。
    /// Space の名前の行は、ホバーで「…」（メニュー）
    private func updateAccessory() {
        guard let row else { return accessory.isHidden = true }
        if row.kind == .tab && row.isAway {
            accessory.symbol = "arrow.uturn.backward"
            accessory.toolTip = String(localized: "登録したページに戻る")
            accessory.isHidden = false
        } else if row.kind == .tab && row.isTab && isHovered {
            accessory.symbol = "xmark"
            accessory.toolTip = String(localized: "タブを閉じる（⌘W）")
            accessory.isHidden = false
        } else if row.kind == .header && isHovered {
            accessory.symbol = "ellipsis"
            accessory.toolTip = String(localized: "Space のメニュー")
            accessory.isHidden = false
        } else {
            accessory.isHidden = true
        }
        accessory.needsDisplay = true
        titleBeforeAccessory.isActive = !accessory.isHidden
        updateAudio()
    }

    /// 音の印。× が出ているときはその左、出ていないときは右端に置く
    private func updateAudio() {
        let audio = row?.kind == .tab ? row?.audio ?? .silent : .silent
        audioButton.isHidden = audio == .silent
        titleBeforeAudio.isActive = audio != .silent
        if audio != .silent {
            audioButton.symbol = audio == .muted ? "speaker.slash.fill" : "speaker.wave.2.fill"
            audioButton.toolTip = audio == .muted ? String(localized: "このタブの音を戻す") : String(localized: "このタブの音を消す")
            audioAtEdge.isActive = accessory.isHidden
            audioBeforeAccessory.isActive = !accessory.isHidden
            audioButton.needsDisplay = true
        }
    }

    private func accessoryClicked() {
        guard let row else { return }
        switch row.kind {
        case .header: outline?.showSectionMenu(from: accessory)
        case .tab where row.isAway: outline?.returnToSaved(row.id)
        default: outline?.close(row.id)
        }
    }
}
