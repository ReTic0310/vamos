import AppKit

/// 色と寸法（10.3）。Space の色から Arc と同じ作りで地と文字の色を決め（SpacePalette）、
/// ほかは白（暗い地では淡い白）の濃さだけで区別して、色数を増やさない。
/// 角の丸みは 4 段階：ボタン 8 ／ 行 10 ／ タイル・Web 表示の板 12 ／ コマンドバー 16
@MainActor
enum Theme {
    // 寸法
    static let rowHeight: CGFloat = 34
    static let buttonRadius: CGFloat = 8
    static let rowRadius: CGFloat = 10
    static let tileRadius: CGFloat = 12
    static let cardRadius: CGFloat = 10
    static let panelRadius: CGFloat = 16
    /// Web 表示の板のまわりの余白
    static let margin: CGFloat = 8
    /// サイドバーの左右の余白
    static let sidebarInset: CGFloat = 8
    /// 信号機のボタンの行の高さ（サイドバーの上端と、上に出す URL バーで共通）
    static let headerHeight: CGFloat = 40
    /// 上の URL バー（toolbar・hover とも）。Arc と同じく薄く
    static let urlBarHeight: CGFloat = 30
    /// サイドバーの行・トースト・小さなバーの文字（Arc と同じく小さめ）
    static let textSize: CGFloat = 12.5
    static let quick: TimeInterval = 0.15
    static let slide: TimeInterval = 0.2

    /// 今の Space の色の組。MainWindowController.render で入れ替える
    private(set) static var colors = ThemeColors(SpacePalette.make(base: SpaceColor.swatches[0], dark: false))

    static func apply(_ palette: SpacePalette) {
        guard palette != colors.palette else { return }
        colors = ThemeColors(palette)
    }

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// 短いアニメーション。「視差効果を減らす」の設定では動かさない（10.3）
    static func animate(_ duration: TimeInterval, _ changes: @escaping () -> Void, completion: (@MainActor () -> Void)? = nil) {
        if reduceMotion {
            changes()
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            context.allowsImplicitAnimation = true
            changes()
        }, completionHandler: { MainActor.assumeIsolated { completion?() } })
    }

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// サイドバーやバーに使う SF Symbols の大きさ
    static func symbol(_ name: String, size: CGFloat = 14, weight: NSFont.Weight = .medium) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: weight))
    }
}

/// 画面の部品が使う色。地が明るいか暗いかで、白の濃さを変える（Roa の themeTokens と同じ値）
@MainActor
struct ThemeColors {
    let palette: SpacePalette
    let fg: NSColor
    let fg2: NSColor
    let fg3: NSColor
    let hover: NSColor
    let press: NSColor
    let active: NSColor
    let activeShadow: NSColor
    let tile: NSColor
    let field: NSColor
    let divider: NSColor
    let accent: NSColor
    let solid: NSColor
    /// 浮かせる板（コマンドバー、確認、吹き出し）の地。明るい地では白に寄せ、Arc のように軽くする
    let surface: NSColor
    /// 地の上の部品（メニューや入力欄）に使う外観
    let appearance: NSAppearance

    init(_ palette: SpacePalette) {
        self.palette = palette
        let light = palette.onLight
        let fg = NSColor(hex: palette.fg) ?? .labelColor
        self.fg = fg
        fg2 = fg.withAlphaComponent(0.62)
        fg3 = fg.withAlphaComponent(0.38)
        hover = NSColor(white: 1, alpha: light ? 0.38 : 0.09)
        press = NSColor(white: 1, alpha: light ? 0.55 : 0.14)
        active = NSColor(white: 1, alpha: light ? 0.86 : 0.16)
        activeShadow = NSColor.black.withAlphaComponent(light ? 0.1 : 0.25)
        tile = NSColor(white: 1, alpha: light ? 0.32 : 0.07)
        field = light ? NSColor.black.withAlphaComponent(0.055) : NSColor(white: 1, alpha: 0.08)
        divider = fg.withAlphaComponent(light ? 0.11 : 0.14)
        accent = NSColor(hex: palette.accent) ?? .controlAccentColor
        solid = NSColor(hex: palette.solid) ?? .windowBackgroundColor
        surface = light ? (solid.blended(withFraction: 0.72, of: .white) ?? solid) : solid
        appearance = NSAppearance(named: light ? .aqua : .darkAqua) ?? NSAppearance.currentDrawing()
    }
}

/// Space の色の地：グラデーションとフィルム調の粒子（Arc と同じ）
@MainActor
final class ThemeBackgroundView: NSView {
    private let gradient = CAGradientLayer()
    private let grain = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(gradient)
        layer?.addSublayer(grain)
        // CSS の 160°：上から下へ、少し右へ流れる
        gradient.startPoint = CGPoint(x: 0.33, y: 1)
        gradient.endPoint = CGPoint(x: 0.67, y: 0)
        grain.backgroundColor = Self.grainPattern.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradient.frame = bounds
        grain.frame = bounds
        CATransaction.commit()
    }

    func apply(_ palette: SpacePalette) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(Theme.reduceMotion ? 0 : 0.3)
        gradient.colors = palette.stops.compactMap { NSColor(hex: $0)?.cgColor }
        gradient.locations = palette.locations.map { NSNumber(value: $0) }
        grain.opacity = Float(palette.grainOpacity)
        CATransaction.commit()
    }

    /// 1 ピクセルごとの白黒のノイズ（256px を 128pt で敷き、Retina の 1 ピクセル単位にする）
    private static let grainPattern: NSColor = {
        let side = 256
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func next() -> UInt64 {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            return seed
        }
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = next()
            let v: UInt8 = r & 1 == 0 ? 0 : 255
            let a = UInt8((r >> 8) & 255)
            // 乗算済みアルファ
            let c = UInt8((UInt16(v) * UInt16(a)) / 255)
            bytes[i] = c
            bytes[i + 1] = c
            bytes[i + 2] = c
            bytes[i + 3] = a
        }
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32)!
        bytes.withUnsafeBytes { buffer in
            rep.bitmapData?.update(from: buffer.bindMemory(to: UInt8.self).baseAddress!, count: buffer.count)
        }
        let image = NSImage(size: NSSize(width: side / 2, height: side / 2))
        image.addRepresentation(rep)
        return NSColor(patternImage: image)
    }()
}

/// 押せる面の共通の作り：ホバーで淡く塗る
@MainActor
class HoverView: NSView {
    var isHovered = false {
        didSet {
            guard oldValue != isHovered else { return }
            hoverChanged()
            watchPointer()
        }
    }
    private var area: NSTrackingArea?
    /// ホバー中だけ、実際のポインタの位置を見張る。ビューが滑る・覆われる・ウィンドウが裏へ回るときは離れた知らせが来ないことがあり、
    /// そのままだと選んでもいないボタンが塗られたまま残るため
    private var watch: Timer?

    private func watchPointer() {
        watch?.invalidate()
        watch = nil
        guard isHovered else { return }
        let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheckHover() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watch = timer
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
        // 位置が変わった（サイドバーが滑って隠れた・出たなど）。離れた知らせは来ないことがあるので、実際のポインタで確かめ直す
        recheckHover()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func viewDidHide() { super.viewDidHide(); isHovered = false }
    override func viewWillMove(toWindow newWindow: NSWindow?) { super.viewWillMove(toWindow: newWindow); isHovered = false }
    // ビューが外されるときにも止める（timer は self を弱く持つが、見張り自体は残さない）
    isolated deinit { watch?.invalidate() }
    func hoverChanged() { needsDisplay = true }

    func recheckHover() {
        guard let window, NSApp.isActive, window.isVisible, !isHiddenOrHasHiddenAncestor, let content = window.contentView else { isHovered = false; return }
        let mouse = window.mouseLocationOutsideOfEventStream
        guard bounds.contains(convert(mouse, from: nil)) else { isHovered = false; return }
        // 上に別の画面（重ねて出したサイドバーなど）があれば、ポインタはこのビューの上にない
        let hit = content.hitTest(content.superview?.convert(mouse, from: nil) ?? mouse)
        isHovered = hit.map { $0 === self || $0.isDescendant(of: self) } ?? false
    }
}

/// サイドバーやバーのアイコンのボタン（28pt 角、角丸 8、ホバーで淡く塗る）
@MainActor
final class IconButton: HoverView {
    var onClick: (() -> Void)?
    var isEnabled = true { didSet { needsDisplay = true } }
    var symbol: String { didSet { needsDisplay = true } }
    var symbolSize: CGFloat = 14
    /// 色を薄くしたいとき（下部バーの「＋」など）
    var restingAlpha: CGFloat = 1
    private var isPressed = false { didSet { needsDisplay = true } }

    init(_ symbol: String, _ tip: String, size: CGFloat = 28) {
        self.symbol = symbol
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        toolTip = tip
        setAccessibilityRole(.button)
        setAccessibilityLabel(tip)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: size), heightAnchor.constraint(equalToConstant: size)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }
    override func accessibilityPerformPress() -> Bool { click(); return true }

    override func draw(_ dirtyRect: NSRect) {
        let colors = Theme.colors
        if isEnabled && (isHovered || isPressed) {
            (isPressed ? colors.press : colors.hover).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
        }
        guard let image = Theme.symbol(symbol, size: symbolSize) else { return }
        let base = isEnabled && isHovered ? colors.fg : colors.fg2
        let factor: CGFloat = !isEnabled ? 0.55 : (isHovered ? 1 : restingAlpha)
        let tinted = image.tinted(base.withAlphaComponent(base.alphaComponent * factor))
        let size = tinted.size
        tinted.draw(in: NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height))
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { click() }
    }

    private func click() {
        guard isEnabled else { return }
        onClick?()
    }
}

extension NSImage {
    /// テンプレート画像を 1 色で塗ったもの
    /// 画像の不透明な所を型として使うので、外観（ライト／ダーク）で記号の色が変わっても同じ色になる
    func tinted(_ color: NSColor) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            color.set()
            rect.fill()
            self.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1)
            return true
        }
        image.cacheMode = .never
        return image
    }
}
