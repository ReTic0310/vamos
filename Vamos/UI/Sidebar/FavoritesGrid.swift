import AppKit

/// お気に入り（9.1）。ファビコンだけのタイルを 1 行に 4 個並べる。
/// 選んでいるものは白く浮かせ、読み込み済みでないものも同じ見た目にする（状態の違いを増やさない）
@MainActor
final class FavoritesGrid: NSView {
    private let browser: WindowBrowser
    private let favicons: FaviconStore
    private var tiles: [Tile] = []
    private var dropIndex: Int?
    var menuProvider: ((UUID) -> NSMenu?)?
    var audioState: ((UUID) -> PageAudio.State)?
    var onToggleMute: ((UUID) -> Void)?

    static let maxColumns = 4
    static let tileHeight: CGFloat = 48
    static let gap: CGFloat = 8

    /// 4 個までは 1 行に広げて並べる（Arc と同じ）
    private var columns: Int { max(1, min(Self.maxColumns, tiles.count)) }

    init(browser: WindowBrowser, favicons: FaviconStore) {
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
            tile.audio = audioState?(tab.id) ?? .silent
            tile.needsDisplay = true
        }
        isHidden = favorites.isEmpty && dropIndex == nil
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let rows = max(1, Int(ceil(Double(tiles.count) / Double(columns))))
        return NSSize(width: NSView.noIntrinsicMetric, height: tiles.isEmpty ? 0 : CGFloat(rows) * Self.tileHeight + CGFloat(rows - 1) * Self.gap)
    }

    override func layout() {
        super.layout()
        let columns = columns
        let width = (bounds.width - Self.gap * CGFloat(columns - 1)) / CGFloat(columns)
        for (i, tile) in tiles.enumerated() {
            let row = i / columns, column = i % columns
            tile.frame = NSRect(x: CGFloat(column) * (width + Self.gap), y: CGFloat(row) * (Self.tileHeight + Self.gap), width: width, height: Self.tileHeight)
        }
    }

    fileprivate func clicked(_ tile: Tile) {
        guard let id = tile.id else { return }
        browser.selectTab(id)
    }

    fileprivate func toggleMute(_ tile: Tile) {
        guard let id = tile.id else { return }
        onToggleMute?(id)
    }

    fileprivate func menu(for tile: Tile) -> NSMenu? {
        tile.id.flatMap { menuProvider?($0) }
    }

    // MARK: - ドロップ（タブやピン留めをお気に入りにする、並べ替える）

    private func index(at point: NSPoint) -> Int {
        let columns = columns
        let width = (bounds.width + Self.gap) / CGFloat(columns)
        let column = min(columns, max(0, Int((point.x + width / 2) / width)))
        let row = max(0, Int(point.y / (Self.tileHeight + Self.gap)))
        return min(tiles.count, row * columns + column)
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
        var audio: PageAudio.State = .silent
        private var downEvent: NSEvent?

        /// 音の印（右上）。鳴っている・消してあるときだけ出し、押すとそのタブの音を消す・戻す（Arc と同じ）
        private var speakerRect: NSRect {
            NSRect(x: bounds.maxX - 20, y: 3, width: 17, height: 17)
        }

        override var wantsUpdateLayer: Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            let colors = themeColors
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Theme.tileRadius, yRadius: Theme.tileRadius)
            if isSelected {
                // 選んでいるものは白く浮かせる
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = colors.activeShadow
                shadow.shadowOffset = NSSize(width: 0, height: -1)
                shadow.shadowBlurRadius = 2
                shadow.set()
                colors.active.setFill()
                path.fill()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                colors.tile.setFill()
                path.fill()
                if isHovered {
                    colors.hover.withAlphaComponent(colors.palette.onLight ? 0.3 : 0.06).setFill()
                    path.fill()
                }
            }
            let side: CGFloat = 20
            let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            if let image {
                image.draw(in: rect)
            } else if let globe = Theme.symbol("globe", size: 16, weight: .regular)?.tinted(colors.fg2) {
                globe.draw(in: NSRect(x: bounds.midX - globe.size.width / 2, y: bounds.midY - globe.size.height / 2, width: globe.size.width, height: globe.size.height))
            }
            if audio != .silent, let speaker = Theme.symbol(audio == .muted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 9.5, weight: .medium)?.tinted(colors.fg2) {
                let box = speakerRect
                speaker.draw(in: NSRect(x: box.midX - speaker.size.width / 2, y: box.midY - speaker.size.height / 2, width: speaker.size.width, height: speaker.size.height))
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
            if downEvent != nil {
                if audio != .silent, speakerRect.insetBy(dx: -3, dy: -3).contains(convert(event.locationInWindow, from: nil)) {
                    grid?.toggleMute(self)
                } else {
                    grid?.clicked(self)
                }
            }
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
