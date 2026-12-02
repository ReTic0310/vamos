import AppKit

/// お気に入り（9.1）。ファビコンだけのタイルを 1 行に 4 個並べる。
/// 選んでいるものは白く浮かせ、読み込み済みでないものも同じ見た目にする（状態の違いを増やさない）
@MainActor
final class FavoritesGrid: NSView {
    private let browser: Browser
    private let favicons: FaviconStore
    private var tiles: [Tile] = []
    private var dropIndex: Int?
    var menuProvider: ((UUID) -> NSMenu?)?

    static let columns = 4
    static let tileHeight: CGFloat = 46
    static let gap: CGFloat = 8

    init(browser: Browser, favicons: FaviconStore) {
        self.browser = browser
        self.favicons = favicons
        super.init(frame: .zero)
        registerForDraggedTypes([.vamosItem])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var favorites: [Tab] {
        browser.state.profile(browser.activeSpace.profileID)?.favorites ?? []
    }

    func render() {
        let favorites = favorites
        while tiles.count > favorites.count { tiles.removeLast().removeFromSuperview() }
        while tiles.count < favorites.count {
            let tile = Tile()
            tile.grid = self
            addSubview(tile)
            tiles.append(tile)
        }
        for (tile, tab) in zip(tiles, favorites) {
            tile.id = tab.id
            tile.image = favicons.image(for: tab.savedURL ?? tab.url)
            tile.toolTip = tab.customTitle ?? tab.title
            tile.isSelected = browser.selectedTabID == tab.id
            tile.needsDisplay = true
        }
        isHidden = favorites.isEmpty && dropIndex == nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let rows = max(1, Int(ceil(Double(tiles.count) / Double(Self.columns))))
        return NSSize(width: NSView.noIntrinsicMetric, height: tiles.isEmpty ? 0 : CGFloat(rows) * Self.tileHeight + CGFloat(rows - 1) * Self.gap)
    }

    override func layout() {
        super.layout()
        let width = (bounds.width - Self.gap * CGFloat(Self.columns - 1)) / CGFloat(Self.columns)
        for (i, tile) in tiles.enumerated() {
            let row = i / Self.columns, column = i % Self.columns
            tile.frame = NSRect(x: CGFloat(column) * (width + Self.gap), y: CGFloat(row) * (Self.tileHeight + Self.gap), width: width, height: Self.tileHeight)
        }
    }

    fileprivate func clicked(_ tile: Tile) {
        guard let id = tile.id else { return }
        browser.selectTab(id)
    }

    fileprivate func menu(for tile: Tile) -> NSMenu? {
        tile.id.flatMap { menuProvider?($0) }
    }

    // MARK: - ドロップ（タブやピン留めをお気に入りにする、並べ替える）

    private func index(at point: NSPoint) -> Int {
        let width = (bounds.width + Self.gap) / CGFloat(Self.columns)
        let column = min(Self.columns - 1, max(0, Int((point.x + width / 2) / width)))
        let row = max(0, Int(point.y / (Self.tileHeight + Self.gap)))
        return min(tiles.count, row * Self.columns + column)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let id = SidebarDrag.id(from: sender), browser.state.tab(id) != nil else { return [] }
        dropIndex = index(at: convert(sender.draggingLocation, from: nil))
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { dropIndex = nil }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { dropIndex = nil }
        guard let id = SidebarDrag.id(from: sender), browser.state.tab(id) != nil else { return false }
        browser.move(id, to: .favorites(index: index(at: convert(sender.draggingLocation, from: nil))))
        return true
    }

    // MARK: - タイル

    @MainActor
    fileprivate final class Tile: HoverView, NSDraggingSource {
        weak var grid: FavoritesGrid?
        var id: UUID?
        var image: NSImage?
        var isSelected = false
        private var downEvent: NSEvent?

        override var wantsUpdateLayer: Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            let path = NSBezierPath(roundedRect: bounds, xRadius: Theme.cornerRadius + 2, yRadius: Theme.cornerRadius + 2)
            Theme.fill(isSelected ? .selected : (isHovered ? .selected : .control), effectiveAppearance).setFill()
            path.fill()
            let side: CGFloat = 18
            let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            if let image {
                image.draw(in: rect)
            } else if let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil) {
                globe.withSymbolConfiguration(.init(pointSize: 15, weight: .regular))?.draw(in: rect)
            }
        }

        override func mouseDown(with event: NSEvent) { downEvent = event }

        override func mouseDragged(with event: NSEvent) {
            guard let down = downEvent, let id, hypot(event.locationInWindow.x - down.locationInWindow.x, event.locationInWindow.y - down.locationInWindow.y) > 4 else { return }
            downEvent = nil
            let item = NSDraggingItem(pasteboardWriter: SidebarDrag.item(id))
            item.setDraggingFrame(bounds, contents: snapshot())
            beginDraggingSession(with: [item], event: event, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            if downEvent != nil { grid?.clicked(self) }
            downEvent = nil
        }

        override func menu(for event: NSEvent) -> NSMenu? { grid?.menu(for: self) }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            context == .withinApplication ? .move : []
        }

        private func snapshot() -> NSImage {
            let image = NSImage(size: bounds.size)
            if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
                cacheDisplay(in: bounds, to: rep)
                image.addRepresentation(rep)
            }
            return image
        }
    }
}
