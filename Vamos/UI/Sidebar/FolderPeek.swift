import AppKit

/// 閉じたフォルダに少しのあいだポインタを置くと、サイドバーの右に出す中身の一覧（9.1。Arc と同じ）。
/// 上に検索欄、その下にフォルダの中のタブ（入れ子のフォルダの中も）を、最後に開いた時期とともに並べる。
/// 選ぶとそのタブを開いて閉じる。ポインタが離れる・ほかをクリックする・Esc で閉じる
@MainActor
final class FolderPeek: NSView, NSTextFieldDelegate {
    struct Item: Equatable {
        let id: UUID
        let title: String
        let url: URL?
        let date: Date
    }

    /// フォルダの中のタブを、並びの順に（入れ子のフォルダの中も）
    static func items(in folder: Folder) -> [Item] {
        var items: [Item] = []
        func walk(_ nodes: [Node]) {
            for node in nodes {
                switch node {
                case .tab(let tab):
                    items.append(Item(id: tab.id, title: tab.customTitle ?? tab.title, url: tab.savedURL ?? tab.url, date: tab.lastActiveAt))
                case .folder(let folder):
                    walk(folder.children)
                }
            }
        }
        walk(folder.children)
        return items
    }

    static let width: CGFloat = 300
    static let rowHeight: CGFloat = 44
    static let searchHeight: CGFloat = 44
    static let maxRows = 7

    let folderID: UUID
    var onOpen: ((UUID) -> Void)?
    var onClose: (() -> Void)?
    /// ポインタが入った・出た
    var onPointer: ((Bool) -> Void)?

    private var all: [Item]
    private(set) var shown: [Item] = []
    private(set) var selected: Int?
    private let favicons: FaviconStore
    private let now: Date
    private let effect = NSVisualEffectView()
    let search = NSTextField()
    private let separator = NSBox()
    private let scroll = NSScrollView()
    private let list = FlippedView()
    private let empty = NSTextField(labelWithString: String(localized: "見つかりません"))
    private var area: NSTrackingArea?

    init(folder: Folder, favicons: FaviconStore, appearance: NSAppearance, now: Date = .now) {
        folderID = folder.id
        all = Self.items(in: folder)
        self.favicons = favicons
        self.now = now
        super.init(frame: .zero)
        self.appearance = appearance
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 16
        layer?.shadowOffset = CGSize(width: 0, height: -6)

        effect.material = .popover
        effect.state = .active
        effect.blendingMode = .withinWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.14).cgColor
        effect.autoresizingMask = [.width, .height]
        addSubview(effect)

        let glass = NSImageView(image: Theme.symbol("magnifyingglass", size: 14, weight: .semibold) ?? NSImage())
        glass.contentTintColor = .secondaryLabelColor
        glass.frame = NSRect(x: 16, y: 0, width: 18, height: Self.searchHeight)
        glass.autoresizingMask = [.minYMargin]
        glass.tag = 1
        effect.addSubview(glass)
        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.font = .systemFont(ofSize: 15)
        search.placeholderString = String(localized: "「\(folder.name)」を検索…")
        search.delegate = self
        search.cell?.lineBreakMode = .byTruncatingTail
        search.cell?.usesSingleLineMode = true
        search.setAccessibilityLabel(String(localized: "フォルダの中を検索"))
        effect.addSubview(search)
        separator.boxType = .separator
        effect.addSubview(separator)

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .allowed
        scroll.documentView = list
        effect.addSubview(scroll)
        empty.textColor = .secondaryLabelColor
        empty.font = .systemFont(ofSize: 13)
        empty.alignment = .center
        empty.isHidden = true
        effect.addSubview(empty)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "「\(folder.name)」の中身"))
        apply("")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 中身の高さに合わせた大きさ（7 行より多ければ中で動かす）
    var preferredSize: NSSize {
        let rows = max(1, min(Self.maxRows, shown.count))
        return NSSize(width: Self.width, height: Self.searchHeight + 1 + CGFloat(rows) * Self.rowHeight + 12)
    }

    /// 開いたあとにフォルダの中が変わった（名前・追加・削除）
    func update(_ folder: Folder) {
        let items = Self.items(in: folder)
        guard items != all else { return }
        all = items
        apply(search.stringValue)
    }

    override func layout() {
        super.layout()
        effect.frame = bounds
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 12, cornerHeight: 12, transform: nil)
        let top = bounds.height - Self.searchHeight
        for view in effect.subviews where view.tag == 1 { view.frame = NSRect(x: 16, y: top, width: 18, height: Self.searchHeight) }
        let fieldHeight = ceil(search.intrinsicContentSize.height)
        search.frame = NSRect(x: 42, y: top + (Self.searchHeight - fieldHeight) / 2, width: bounds.width - 56, height: fieldHeight)
        separator.frame = NSRect(x: 0, y: top - 1, width: bounds.width, height: 1)
        scroll.frame = NSRect(x: 0, y: 6, width: bounds.width, height: max(0, top - 1 - 12))
        empty.frame = NSRect(x: 12, y: scroll.frame.midY - 10, width: bounds.width - 24, height: 20)
        layoutRows()
    }

    private func layoutRows() {
        let width = scroll.contentSize.width
        list.frame = NSRect(x: 0, y: 0, width: width, height: max(scroll.contentSize.height, CGFloat(shown.count) * Self.rowHeight))
        for (index, row) in list.subviews.enumerated() {
            row.frame = NSRect(x: 6, y: CGFloat(index) * Self.rowHeight, width: width - 12, height: Self.rowHeight)
        }
    }

    // MARK: 絞り込みと選択

    private func apply(_ query: String) {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        shown = words.isEmpty ? all : all.filter { item in
            words.allSatisfy { item.title.localizedCaseInsensitiveContains($0) || (item.url?.absoluteString.localizedCaseInsensitiveContains($0) ?? false) }
        }
        list.subviews.forEach { $0.removeFromSuperview() }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        for (index, item) in shown.enumerated() {
            let row = PeekRow(item: item, icon: favicons.image(for: item.url) ?? Theme.symbol("globe", size: 14, weight: .regular),
                              detail: formatter.localizedString(for: min(item.date, now), relativeTo: now))
            row.onHover = { [weak self] in self?.select(index, scroll: false) }
            row.onClick = { [weak self] in self?.open(index) }
            list.addSubview(row)
        }
        empty.isHidden = !shown.isEmpty
        selected = nil
        // 絞り込んでいるときは、いちばん上を選んでおく（Return で開ける）
        if !words.isEmpty, !shown.isEmpty { select(0, scroll: true) }
        needsLayout = true
    }

    func select(_ index: Int?, scroll: Bool) {
        selected = index.flatMap { shown.indices.contains($0) ? $0 : nil }
        for (i, row) in list.subviews.enumerated() { (row as? PeekRow)?.isSelected = i == selected }
        if scroll, let selected, list.subviews.indices.contains(selected) { list.subviews[selected].scrollToVisible(list.subviews[selected].bounds) }
    }

    func open(_ index: Int) {
        guard shown.indices.contains(index) else { return }
        onOpen?(shown[index].id)
    }

    func controlTextDidChange(_ notification: Notification) { apply(search.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            select(min(shown.count - 1, (selected ?? -1) + 1), scroll: true)
        case #selector(NSResponder.moveUp(_:)):
            select(max(0, (selected ?? shown.count) - 1), scroll: true)
        case #selector(NSResponder.insertNewline(_:)):
            if let selected { open(selected) }
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
        default:
            return false
        }
        return true
    }

    /// 検索欄に字を入れている（ポインタが離れても閉じない）
    var isSearching: Bool { !search.stringValue.isEmpty }

    // MARK: ポインタ

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onPointer?(true) }
    override func mouseExited(with event: NSEvent) {
        select(isSearching ? selected : nil, scroll: false)
        onPointer?(false)
    }

    /// 下のサイドバーや Web 表示へクリックを通さない
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) ?? (frame.contains(point) ? self : nil)
    }
    override func mouseDown(with event: NSEvent) {}
}

/// 一覧の 1 行：アイコン・名前・最後に開いた時期
@MainActor
private final class PeekRow: HoverView {
    var onHover: (() -> Void)?
    var onClick: (() -> Void)?
    var isSelected = false { didSet { if oldValue != isSelected { needsDisplay = true } } }
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init(item: FolderPeek.Item, icon image: NSImage?, detail text: String) {
        super.init(frame: .zero)
        icon.image = image
        icon.imageScaling = .scaleProportionallyUpOrDown
        title.stringValue = item.title.isEmpty ? (item.url?.host() ?? "") : item.title
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        detail.stringValue = text
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        for view in [icon, title, detail] as [NSView] { addSubview(view) }
        setAccessibilityRole(.button)
        setAccessibilityLabel(title.stringValue)
        toolTip = item.url?.absoluteString
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 10, y: (bounds.height - 18) / 2, width: 18, height: 18)
        let x: CGFloat = 38
        title.frame = NSRect(x: x, y: 5, width: bounds.width - x - 10, height: 18)
        detail.frame = NSRect(x: x, y: 23, width: bounds.width - x - 10, height: 15)
    }

    override func hoverChanged() {
        super.hoverChanged()
        if isHovered { onHover?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isSelected else { return }
        NSColor.labelColor.withAlphaComponent(0.09).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 1), xRadius: 8, yRadius: 8).fill()
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

@MainActor
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// いつ出していつ閉じるかを決める（MainWindowController が持つ）
@MainActor
final class FolderPeekController {
    /// ポインタを置いてから出すまで。ほかのフォルダの一覧を出しているときは短く
    static var delay: Duration = .milliseconds(450)
    static var switchDelay: Duration = .milliseconds(150)
    /// 離れてから閉じるまで（フォルダの行から一覧へ移る間に閉じないように）
    static var grace: Duration = .milliseconds(250)

    private weak var root: NSView?
    private let browser: WindowBrowser
    private let favicons: FaviconStore
    private(set) var peek: FolderPeek?
    /// いまポインタが載っている閉じたフォルダの行
    private var hovered: (id: UUID, anchor: NSView)?
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private var monitor: Any?
    private var pointerInside = false
    private weak var previousResponder: NSResponder?
    /// サイドバーの枠（root の座標）
    var sidebarFrame: () -> NSRect = { .zero }
    /// 出せるか（案内やコマンドバーの最中は出さない）
    var canShow: () -> Bool = { true }
    var appearance: () -> NSAppearance = { NSApp.effectiveAppearance }
    var onClosed: (() -> Void)?

    init(root: NSView, browser: WindowBrowser, favicons: FaviconStore) {
        self.root = root
        self.browser = browser
        self.favicons = favicons
    }

    var isShown: Bool { peek != nil }

    /// サイドバーの行のポインタ：閉じたフォルダに載った（id）・離れた（nil）
    func folderHovered(_ id: UUID?, anchor: NSView?) {
        showTask?.cancel()
        if let id, let anchor {
            hovered = (id, anchor)
            cancelHide()
            guard peek?.folderID != id else { return }
            let delay = peek == nil ? Self.delay : Self.switchDelay
            showTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled, let hovered = self.hovered, hovered.id == id else { return }
                self.show(id, anchor: hovered.anchor)
            }
        } else {
            hovered = nil
            if peek != nil { scheduleHide() }
        }
    }

    func show(_ id: UUID, anchor: NSView) {
        guard let root, let window = root.window, window.isVisible, canShow(),
              let folder = browser.activeSpace.pinned.folder(id), !folder.isOpen, anchor.window === window else { return }
        close(restoresFocus: false)
        let peek = FolderPeek(folder: folder, favicons: favicons, appearance: appearance())
        peek.onOpen = { [weak self] tab in
            guard let self else { return }
            self.close()
            self.browser.selectTab(tab)
        }
        peek.onClose = { [weak self] in self?.close() }
        peek.onPointer = { [weak self] inside in
            guard let self else { return }
            self.pointerInside = inside
            if inside {
                self.cancelHide()
                // 一覧に入ったら検索欄へ（載せただけではページの入力から奪わない）
                self.focusSearch()
            } else {
                self.scheduleHide()
            }
        }
        let size = peek.preferredSize
        let anchorFrame = anchor.convert(anchor.bounds, to: root)
        let x = sidebarFrame().maxX + 6
        var top = min(root.bounds.maxY - 8, anchorFrame.maxY + 8)
        if top - size.height < 8 { top = min(root.bounds.maxY - 8, size.height + 8) }
        peek.frame = NSRect(x: x, y: top - size.height, width: size.width, height: min(size.height, root.bounds.height - 16))
        root.addSubview(peek, positioned: .above, relativeTo: nil)
        self.peek = peek
        pointerInside = false
        if !Theme.reduceMotion {
            peek.alphaValue = 0
            Theme.animate(0.16) { peek.animator().alphaValue = 1 }
        }
        // ほかをクリックしたら閉じる（クリックはそのまま通す）
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let peek = self.peek, event.window === peek.window else { return }
                if !peek.bounds.contains(peek.convert(event.locationInWindow, from: nil)) { self.close() }
            }
            return event
        }
    }

    private func focusSearch() {
        guard let peek, let window = peek.window else { return }
        if window.firstResponder !== peek.search.currentEditor() {
            previousResponder = window.firstResponder
            window.makeFirstResponder(peek.search)
        }
    }

    func close(restoresFocus: Bool = true) {
        showTask?.cancel()
        cancelHide()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard let peek else { return }
        self.peek = nil
        pointerInside = false
        let window = peek.window
        let wasFocused = window.map { $0.firstResponder === peek.search.currentEditor() && peek.search.currentEditor() != nil } ?? false
        if wasFocused, restoresFocus, let window {
            if let previous = previousResponder as? NSView, previous.window === window {
                window.makeFirstResponder(previous)
            } else {
                window.makeFirstResponder(nil)
            }
        }
        previousResponder = nil
        if Theme.reduceMotion {
            peek.removeFromSuperview()
        } else {
            Theme.animate(0.12) { peek.animator().alphaValue = 0 } completion: { peek.removeFromSuperview() }
        }
        onClosed?()
    }

    /// サイドバーを描き直した：フォルダが開いた・なくなった・ほかの Space へ移ったら閉じる。中身が変わったら直す
    func refresh() {
        guard let peek else { return }
        guard let folder = browser.activeSpace.pinned.folder(peek.folderID), !folder.isOpen else { return close() }
        peek.update(folder)
    }

    /// root の座標の点が一覧の上か
    func contains(_ point: NSPoint) -> Bool { peek?.frame.contains(point) ?? false }

    private func scheduleHide() {
        cancelHide()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: Self.grace)
            guard let self, !Task.isCancelled, let peek = self.peek else { return }
            // 一覧の上・同じフォルダの行の上にいる、検索中なら閉じない
            if self.pointerInside || peek.isSearching { return }
            if let hovered = self.hovered, hovered.id == peek.folderID { return }
            self.close()
        }
    }

    private func cancelHide() {
        hideTask?.cancel()
        hideTask = nil
    }
}
