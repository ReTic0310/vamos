import AppKit

/// Space の配色の画面（9.2）。Arc の「Edit Theme Color」と同じ作り：サイドバーの右にカードを出し、
/// 点の模様のキャンバスで色の玉をドラッグして選ぶ（＋で 3 色までのグラデーション）。上で外観（自動・ライト・ダーク）、
/// 下に色見本の段（左右で送る）、波のつまみ（粒子の量）とダイヤル（色の濃さ）。変えたそばから地に反映する。
/// 名前・プロファイル・削除もこのカードの下の段にまとめる。外をクリックするか Esc で閉じる
@MainActor
final class SpaceThemeOverlay: NSView {
    let spaceID: UUID
    private let browser: Browser
    private let card: SpaceThemeCard
    /// カードの左端（ルートの座標）。サイドバーの右端に合わせる
    var anchorX: () -> CGFloat = { 0 }
    var onClose: (() -> Void)?
    var onDelete: ((UUID) -> Void)?
    private static let size = NSSize(width: 356, height: 548)

    init(browser: Browser, spaceID: UUID, focusName: Bool) {
        self.browser = browser
        self.spaceID = spaceID
        card = SpaceThemeCard(browser: browser, spaceID: spaceID)
        super.init(frame: .zero)
        addSubview(card)
        card.onDelete = { [weak self] in
            guard let self else { return }
            self.onDelete?(self.spaceID)
        }
        card.focusName = focusName
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let margin = Theme.margin
        let height = min(Self.size.height, bounds.height - margin * 2)
        let x = min(anchorX() + 10, bounds.width - Self.size.width - margin)
        card.frame = NSRect(x: max(margin, x), y: margin, width: Self.size.width, height: height)
    }

    /// カードの外は全部受けて閉じる（裏のページやサイドバーには届かせない）
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return super.hitTest(point) ?? self
    }

    override func mouseDown(with event: NSEvent) { close() }
    override func rightMouseDown(with event: NSEvent) { close() }
    override func scrollWheel(with event: NSEvent) {}
    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }

    func focus() {
        card.appear()
    }

    /// 外観（ライト・ダーク）が変わったときなど、カードの色を合わせ直す
    func refresh() { card.refresh() }

    func close() {
        guard superview != nil else { return }
        card.commitName()
        removeFromSuperview()
        onClose?()
    }
}

@MainActor
private final class SpaceThemeCard: NSView, NSTextFieldDelegate {
    private let browser: Browser
    private let spaceID: UUID
    private let canvas = ThemeCanvas()
    private let swatches = SwatchRow()
    private let wave = WaveSlider()
    private let dial = IntensityDial()
    private let name = NSTextField()
    private let profiles = NSPopUpButton()
    private let trash = CardButton("trash", "Space を削除")
    var onDelete: (() -> Void)?
    var focusName = false

    private var colors: [String]
    private var theme: SpaceTheme

    init(browser: Browser, spaceID: UUID) {
        self.browser = browser
        self.spaceID = spaceID
        let space = browser.state.space(spaceID)
        theme = space?.theme ?? SpaceTheme()
        colors = [space?.color ?? SpaceColor.swatches[0]] + (space?.theme?.extra ?? [])
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 20
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.shadowOpacity = 0.35
        layer?.shadowRadius = 24
        layer?.shadowOffset = CGSize(width: 0, height: -8)

        canvas.onColors = { [weak self] colors in self?.setColors(colors, fromCanvas: true) }
        canvas.onMode = { [weak self] mode in self?.setMode(mode) }
        swatches.onPick = { [weak self] preset in self?.setColors(preset, fromCanvas: false) }
        wave.onChange = { [weak self] value in
            guard let self else { return }
            self.theme.grain = value
            self.save()
        }
        dial.onChange = { [weak self] value in
            guard let self else { return }
            self.theme.intensity = value
            self.save()
        }

        name.stringValue = space?.name ?? ""
        name.isBordered = false
        name.drawsBackground = false
        name.focusRingType = .none
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        name.textColor = .labelColor
        name.placeholderString = "Space の名前"
        name.lineBreakMode = .byTruncatingTail
        name.cell?.isScrollable = true
        name.delegate = self
        name.setAccessibilityLabel("Space の名前")

        profiles.isBordered = false
        profiles.controlSize = .small
        profiles.font = .systemFont(ofSize: 12, weight: .medium)
        profiles.contentTintColor = .secondaryLabelColor
        profiles.toolTip = "この Space で使うプロファイル（ログインや Cookie を分ける）"
        for profile in browser.state.profiles {
            profiles.addItem(withTitle: profile.name)
            profiles.lastItem?.representedObject = profile.id
            profiles.lastItem?.image = Theme.symbol("person.crop.circle", size: 12)
        }
        if let index = browser.state.profiles.firstIndex(where: { $0.id == space?.profileID }) { profiles.selectItem(at: index) }
        profiles.target = self
        profiles.action = #selector(profileChanged)

        trash.onClick = { [weak self] in self?.onDelete?() }
        trash.isHidden = browser.state.spaces.count <= 1

        for view in [canvas, swatches, wave, dial, name, profiles, trash] as [NSView] { addSubview(view) }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }
    // カードの中の何もない所のクリックで、外のクリック（閉じる）にしない
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(superview) }

    override func layout() {
        super.layout()
        let pad: CGFloat = 14
        let width = bounds.width - pad * 2
        let footer: CGFloat = 36
        let controls: CGFloat = 84
        let row: CGFloat = 44
        // 下から：名前とプロファイルの段、つまみの段、色見本の段、残りをキャンバス
        let footerY: CGFloat = 8
        name.sizeToFit()
        let profileWidth = min(140, profiles.intrinsicContentSize.width)
        trash.frame = NSRect(x: bounds.width - pad - 28, y: footerY + (footer - 28) / 2, width: 28, height: 28)
        let profileRight = trash.isHidden ? bounds.width - pad : trash.frame.minX - 4
        profiles.frame = NSRect(x: profileRight - profileWidth, y: footerY + (footer - 22) / 2, width: profileWidth, height: 22)
        name.frame = NSRect(x: pad + 4, y: footerY + (footer - 18) / 2, width: profiles.frame.minX - pad - 12, height: 18)
        let controlsY = footerY + footer
        dial.frame = NSRect(x: bounds.width - pad - 76, y: controlsY + (controls - 76) / 2, width: 76, height: 76)
        wave.frame = NSRect(x: pad + 4, y: controlsY + (controls - 44) / 2, width: dial.frame.minX - pad - 20, height: 44)
        let rowY = controlsY + controls
        swatches.frame = NSRect(x: pad, y: rowY, width: width, height: row)
        let canvasY = rowY + row + 8
        canvas.frame = NSRect(x: pad, y: canvasY, width: width, height: bounds.height - canvasY - pad)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    func appear() {
        if focusName {
            window?.makeFirstResponder(name)
            name.currentEditor()?.selectAll(nil)
        } else {
            window?.makeFirstResponder(superview)
        }
    }

    /// 外観は Space の設定に合わせる（自動なら macOS の外観）。部品は系統の色で描くので、外観を変えるだけでよい
    func refresh() {
        let systemDark = Theme.isDark(superview?.superview?.effectiveAppearance ?? NSApp.effectiveAppearance)
        let dark = theme.mode == .dark || (theme.mode == .auto && systemDark)
        let wanted = NSAppearance(named: dark ? .darkAqua : .aqua)
        if appearance?.name != wanted?.name { appearance = wanted }
        layer?.backgroundColor = (dark ? NSColor(white: 0.13, alpha: 0.98) : NSColor(white: 0.975, alpha: 0.98)).cgColor
        layer?.borderColor = NSColor(white: dark ? 1 : 0, alpha: dark ? 0.12 : 0.08).cgColor
        layer?.shadowColor = NSColor.black.cgColor
        canvas.update(colors: colors, mode: theme.mode)
        swatches.select(colors)
        wave.value = theme.grain
        dial.value = theme.intensity
        needsDisplay = true
    }

    private func setColors(_ colors: [String], fromCanvas: Bool) {
        guard !colors.isEmpty else { return }
        self.colors = Array(colors.prefix(SpaceTheme.maxColors))
        theme.extra = Array(self.colors.dropFirst())
        if !fromCanvas { canvas.update(colors: self.colors, mode: theme.mode) }
        swatches.select(self.colors)
        save()
    }

    private func setMode(_ mode: SpaceTheme.Mode) {
        theme.mode = mode
        save()
        refresh()
    }

    private func save() {
        browser.updateSpace(spaceID, color: colors[0], theme: theme)
    }

    @objc private func profileChanged() {
        guard let id = profiles.selectedItem?.representedObject as? UUID else { return }
        browser.updateSpace(spaceID, profileID: id)
    }

    func commitName() {
        let title = name.stringValue.trimmingCharacters(in: .whitespaces)
        if !title.isEmpty, title != browser.state.space(spaceID)?.name { browser.updateSpace(spaceID, name: title) }
    }

    func controlTextDidChange(_ notification: Notification) { commitName() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            commitName()
            window?.makeFirstResponder(superview)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            (superview as? SpaceThemeOverlay)?.close()
            return true
        default:
            return false
        }
    }
}

// MARK: - キャンバス

/// 点の模様の面。横が色相、縦が明るさ。色の玉（1 つ目は大きい）をドラッグして色を選ぶ。
/// 何もない所を押すと、いちばん近い玉がそこへ移る。上に外観の切り替え、下に −／＋（色の数）
@MainActor
private final class ThemeCanvas: NSView {
    var onColors: (([String]) -> Void)?
    var onMode: ((SpaceTheme.Mode) -> Void)?
    /// 玉の位置（0〜1）。色からの逆算だと、ドラッグ中に玉がずれるので、位置そのものを持つ
    private var points: [CGPoint] = []
    private var dragging: Int?
    private let modeButtons: [CardButton]
    private let minus = CardButton("minus", "色を減らす", symbolSize: 13, weight: .regular)
    private let plus = CardButton("plus", "色を足す", symbolSize: 13, weight: .regular)
    private static let modes: [(SpaceTheme.Mode, String, String)] = [
        (.auto, "sparkles", "自動（macOS の外観に合わせる）"),
        (.light, "sun.max", "ライト"),
        (.dark, "moon", "ダーク"),
    ]
    private static let inset: CGFloat = 22

    override init(frame: NSRect) {
        modeButtons = Self.modes.map { CardButton($0.1, $0.2, symbolSize: 17, weight: .regular, size: 36) }
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        setAccessibilityRole(.colorWell)
        setAccessibilityLabel("Space の色")
        for (button, mode) in zip(modeButtons, Self.modes) {
            button.onClick = { [weak self] in self?.onMode?(mode.0) }
            addSubview(button)
        }
        minus.onClick = { [weak self] in self?.removeColor() }
        plus.onClick = { [weak self] in self?.addColor() }
        addSubview(minus)
        addSubview(plus)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    func update(colors: [String], mode: SpaceTheme.Mode) {
        if dragging == nil {
            points = colors.map(Self.point(for:))
        }
        for (button, item) in zip(modeButtons, Self.modes) { button.isSelected = item.0 == mode }
        minus.isEnabled = points.count > 1
        plus.isEnabled = points.count < SpaceTheme.maxColors
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let size: CGFloat = 36, gap: CGFloat = 8
        let total = size * CGFloat(modeButtons.count) + gap * CGFloat(modeButtons.count - 1)
        for (i, button) in modeButtons.enumerated() {
            button.frame = NSRect(x: (bounds.width - total) / 2 + CGFloat(i) * (size + gap), y: bounds.height - size - 12, width: size, height: size)
        }
        minus.frame = NSRect(x: bounds.midX - 24 - 28, y: 12, width: 28, height: 28)
        plus.frame = NSRect(x: bounds.midX + 24, y: 12, width: 28, height: 28)
    }

    // 色と位置：横が色相、縦が明るさ（下が暗く、上が明るく淡い）
    private static func color(at point: CGPoint) -> NSColor {
        let level = min(1, max(0, point.y))
        let brightness = 0.32 + 0.66 * level
        let saturation = 0.62 * (1 - 0.4 * level)
        return NSColor(hue: min(1, max(0, point.x)), saturation: saturation, brightness: brightness, alpha: 1).usingColorSpace(.sRGB) ?? .gray
    }

    private static func point(for hex: String) -> CGPoint {
        guard let color = NSColor(hex: hex)?.usingColorSpace(.sRGB) else { return CGPoint(x: 0.7, y: 0.6) }
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return CGPoint(x: h, y: min(1, max(0, (b - 0.32) / 0.66)))
    }

    private static func hex(_ color: NSColor) -> String {
        ColorMath.hex(Double(color.redComponent) * 255, Double(color.greenComponent) * 255, Double(color.blueComponent) * 255)
    }

    private func location(of point: CGPoint) -> NSPoint {
        let i = Self.inset
        return NSPoint(x: i + point.x * (bounds.width - i * 2), y: i + 40 + point.y * (bounds.height - i * 2 - 80))
    }

    private func point(at location: NSPoint) -> CGPoint {
        let i = Self.inset
        return CGPoint(x: min(1, max(0, (location.x - i) / max(1, bounds.width - i * 2))),
                       y: min(1, max(0, (location.y - i - 40) / max(1, bounds.height - i * 2 - 80))))
    }

    private var isDark: Bool { Theme.isDark(effectiveAppearance) }

    override func draw(_ dirtyRect: NSRect) {
        let dark = isDark
        NSColor(white: dark ? 1 : 0, alpha: dark ? 0.035 : 0.035).setFill()
        bounds.fill()
        // 選んだ色を、玉のまわりにぼんやり広げる（どんな地になるかの手がかり）
        if let context = NSGraphicsContext.current?.cgContext {
            for point in points {
                let center = location(of: point)
                let color = Self.color(at: point)
                let radius = max(bounds.width, bounds.height) * 0.55
                let colors = [color.withAlphaComponent(dark ? 0.32 : 0.42).cgColor, color.withAlphaComponent(0).cgColor] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
                    context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
                }
            }
        }
        // 点の模様
        NSColor(white: dark ? 1 : 0, alpha: dark ? 0.16 : 0.13).setFill()
        let step: CGFloat = 8
        var y = step / 2
        while y < bounds.height {
            var x = step / 2
            while x < bounds.width {
                NSBezierPath(ovalIn: NSRect(x: x - 0.8, y: y - 0.8, width: 1.6, height: 1.6)).fill()
                x += step
            }
            y += step
        }
        // 玉。1 つ目は大きく、ほかは少し小さく。玉どうしを細い線でつなぐ
        if points.count > 1 {
            let line = NSBezierPath()
            line.move(to: location(of: points[0]))
            for point in points.dropFirst() { line.line(to: location(of: point)) }
            NSColor.white.withAlphaComponent(0.5).setStroke()
            line.lineWidth = 1.5
            line.setLineDash([3, 4], count: 2, phase: 0)
            line.stroke()
        }
        for (i, point) in points.enumerated().reversed() {
            let center = location(of: point)
            let side: CGFloat = i == 0 ? 34 : 26
            let rect = NSRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.shadowBlurRadius = 6
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            NSGraphicsContext.saveGraphicsState()
            shadow.set()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSGraphicsContext.restoreGraphicsState()
            Self.color(at: point).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 3.5, dy: 3.5)).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        guard !points.isEmpty else { return }
        // いちばん近い玉（押した所の上になくても、そこへ動かす）
        let distances = points.map { hypot(self.location(of: $0).x - location.x, self.location(of: $0).y - location.y) }
        dragging = distances.indices.min { distances[$0] < distances[$1] }
        move(to: location)
    }

    override func mouseDragged(with event: NSEvent) { move(to: convert(event.locationInWindow, from: nil)) }

    override func mouseUp(with event: NSEvent) {
        move(to: convert(event.locationInWindow, from: nil))
        dragging = nil
    }

    private func move(to location: NSPoint) {
        guard let dragging, points.indices.contains(dragging) else { return }
        points[dragging] = point(at: location)
        needsDisplay = true
        onColors?(points.map { Self.hex(Self.color(at: $0)) })
    }

    /// 新しい色は、今の色から色相を回した所に置く（Arc と同じく、相性のよい組になる）
    private func addColor() {
        guard points.count < SpaceTheme.maxColors, let first = points.first else { return }
        let offset = CGFloat(points.count) / 3
        var next = CGPoint(x: (first.x + offset).truncatingRemainder(dividingBy: 1), y: first.y)
        next.y = min(1, max(0, next.y + (points.count == 1 ? -0.12 : 0.12)))
        points.append(next)
        commit()
    }

    private func removeColor() {
        guard points.count > 1 else { return }
        points.removeLast()
        commit()
    }

    private func commit() {
        minus.isEnabled = points.count > 1
        plus.isEnabled = points.count < SpaceTheme.maxColors
        needsDisplay = true
        onColors?(points.map { Self.hex(Self.color(at: $0)) })
    }
}

// MARK: - 色見本の段

/// 9 個ずつの色見本。左右の矢印でページを送る。2 色の見本は丸を半分ずつ塗る
@MainActor
private final class SwatchRow: NSView {
    var onPick: (([String]) -> Void)?
    private static let pages: [[[String]]] = [
        ["#f1ece6", "#e59bc0", "#9d7aa6", "#e06a6e", "#f08a5d", "#f2d56b", "#6fe39a", "#79b8de", "#646a8c"].map { [$0] },
        (SpaceColor.swatches + ["#2b2b2b"]).map { [$0] },
        [["#e59bc0", "#79b8de"], ["#f08a5d", "#f2d56b"], ["#6fe39a", "#79b8de"], ["#9d7aa6", "#e06a6e"], ["#646a8c", "#8ecfd0"],
         ["#f2d56b", "#6fe39a"], ["#e06a6e", "#f08a5d"], ["#a493e0", "#eea6c2"], ["#79b8de", "#a493e0"]],
    ]
    private var page = 0
    private var selected: [String] = []
    private let previous = CardButton("chevron.left", "前の色", symbolSize: 15, weight: .semibold, size: 26)
    private let next = CardButton("chevron.right", "次の色", symbolSize: 15, weight: .semibold, size: 26)
    private var dots: [SwatchDot] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        previous.onClick = { [weak self] in self?.turn(-1) }
        next.onClick = { [weak self] in self?.turn(1) }
        addSubview(previous)
        addSubview(next)
        for _ in 0..<9 {
            let dot = SwatchDot()
            dot.onPick = { [weak self, weak dot] in
                guard let colors = dot?.colors else { return }
                self?.onPick?(colors)
            }
            dots.append(dot)
            addSubview(dot)
        }
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func select(_ colors: [String]) {
        let normalized = colors.map { $0.lowercased() }
        if normalized != selected, let index = Self.pages.firstIndex(where: { $0.contains { $0.map { $0.lowercased() } == normalized } }), selected.isEmpty {
            page = index
        }
        selected = normalized
        render()
    }

    private func turn(_ delta: Int) {
        let target = page + delta
        guard Self.pages.indices.contains(target) else { return }
        page = target
        // ページの入れ替えは、わずかに薄くしてから戻す
        for dot in dots { dot.alphaValue = 0.3 }
        render()
        Theme.animate(0.18) { [self] in for dot in dots { dot.animator().alphaValue = 1 } }
    }

    private func render() {
        let items = Self.pages[page]
        for (dot, colors) in zip(dots, items) {
            dot.colors = colors
            dot.isSelected = colors.map { $0.lowercased() } == selected
        }
        previous.isEnabled = page > 0
        next.isEnabled = page < Self.pages.count - 1
        needsLayout = true
    }

    override func layout() {
        super.layout()
        previous.frame = NSRect(x: 0, y: (bounds.height - 26) / 2, width: 26, height: 26)
        next.frame = NSRect(x: bounds.width - 26, y: (bounds.height - 26) / 2, width: 26, height: 26)
        let left = previous.frame.maxX + 4, right = next.frame.minX - 4
        let slot = (right - left) / CGFloat(dots.count)
        for (i, dot) in dots.enumerated() {
            dot.frame = NSRect(x: left + CGFloat(i) * slot + (slot - 30) / 2, y: (bounds.height - 30) / 2, width: 30, height: 30)
        }
    }
}

@MainActor
private final class SwatchDot: HoverView {
    var colors: [String] = [] { didSet { needsDisplay = true; setAccessibilityLabel("色 " + colors.joined(separator: "・")) } }
    var isSelected = false { didSet { needsDisplay = true } }
    var onPick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = isSelected ? 4.5 : (isHovered ? 2.5 : 3.5)
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let circle = NSBezierPath(ovalIn: rect)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        (NSColor(hex: colors.first ?? "#808080") ?? .gray).setFill()
        circle.fill()
        NSGraphicsContext.restoreGraphicsState()
        if colors.count > 1, let second = NSColor(hex: colors[1]) {
            NSGraphicsContext.saveGraphicsState()
            circle.addClip()
            second.setFill()
            NSRect(x: rect.midX, y: rect.minY, width: rect.width / 2, height: rect.height).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        NSColor.black.withAlphaComponent(0.12).setStroke()
        circle.lineWidth = 0.5
        circle.stroke()
        if isSelected {
            NSColor.labelColor.withAlphaComponent(0.9).setStroke()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 1.5
            ring.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() }
    }

    override func accessibilityPerformPress() -> Bool { onPick?(); return true }
}

// MARK: - 波のつまみ（粒子の量）

/// 丸い溝の上の波。左右にドラッグすると粒子の量が変わり、多いほど波が高く細かくなる。今の量までの波を濃く描く
@MainActor
private final class WaveSlider: NSView {
    var onChange: ((Double) -> Void)?
    var value: Double = 0.2 { didSet { needsDisplay = true; setAccessibilityValue(Int(value * 100)) } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "粒子の量"
        setAccessibilityRole(.slider)
        setAccessibilityLabel("粒子の量")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    private var track: NSRect { NSRect(x: 0, y: bounds.midY - 8, width: bounds.width, height: 16) }

    override func draw(_ dirtyRect: NSRect) {
        let track = self.track
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: track, xRadius: 8, yRadius: 8).fill()
        let start = track.minX + 12, end = track.maxX - 12
        let amplitude = 6 + 8 * CGFloat(value)
        let waves = 5 + 2 * CGFloat(value)
        let path = NSBezierPath()
        let steps = 120
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let point = NSPoint(x: start + (end - start) * t, y: bounds.midY + amplitude * sin(t * waves * 2 * .pi))
            i == 0 ? path.move(to: point) : path.line(to: point)
        }
        path.lineWidth = 4
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.labelColor.withAlphaComponent(0.22).setStroke()
        path.stroke()
        // 今の量まで
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: 0, y: 0, width: start + (end - start) * CGFloat(value), height: bounds.height).clip()
        NSColor.labelColor.withAlphaComponent(0.6).setStroke()
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func set(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        value = Double(min(1, max(0, (x - 12) / max(1, bounds.width - 24))))
        onChange?(value)
    }

    override func mouseDown(with event: NSEvent) { set(event) }
    override func mouseDragged(with event: NSEvent) { set(event) }

    override func scrollWheel(with event: NSEvent) {
        value = min(1, max(0, value + Double(event.scrollingDeltaX - event.scrollingDeltaY) * 0.004))
        onChange?(value)
    }

    override func accessibilityPerformIncrement() -> Bool { value = min(1, value + 0.1); onChange?(value); return true }
    override func accessibilityPerformDecrement() -> Bool { value = max(0, value - 0.1); onChange?(value); return true }
}

// MARK: - ダイヤル（色の濃さ）

/// 点の輪で囲んだ丸いダイヤル。回すと色の濃さが変わる（左下が 0、右下が最大。今の値までの点を濃く描く）
@MainActor
private final class IntensityDial: NSView {
    var onChange: ((Double) -> Void)?
    var value: Double = 0.8 { didSet { needsDisplay = true; setAccessibilityValue(Int(value * 100)) } }
    private static let sweep: CGFloat = 270
    private static let start: CGFloat = 225
    private static let dotCount = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = "色の濃さ"
        setAccessibilityRole(.slider)
        setAccessibilityLabel("色の濃さ")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        let outer = min(bounds.width, bounds.height) / 2 - 4
        for i in 0..<Self.dotCount {
            let t = CGFloat(i) / CGFloat(Self.dotCount - 1)
            let angle = (Self.start - Self.sweep * t) * .pi / 180
            let point = NSPoint(x: center.x + outer * cos(angle), y: center.y + outer * sin(angle))
            let on = t <= CGFloat(value) + 0.001
            NSColor.labelColor.withAlphaComponent(on ? 0.65 : 0.18).setFill()
            let side: CGFloat = on ? 3.6 : 3
            NSBezierPath(ovalIn: NSRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side)).fill()
        }
        let inner = outer - 12
        let knob = NSBezierPath(ovalIn: NSRect(x: center.x - inner, y: center.y - inner, width: inner * 2, height: inner * 2))
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        knob.fill()
        NSColor.labelColor.withAlphaComponent(0.3).setStroke()
        knob.lineWidth = 1.5
        knob.stroke()
        // 今の向きの印
        let angle = (Self.start - Self.sweep * CGFloat(value)) * .pi / 180
        let mark = NSPoint(x: center.x + (inner - 7) * cos(angle), y: center.y + (inner - 7) * sin(angle))
        NSColor.labelColor.withAlphaComponent(0.75).setFill()
        NSBezierPath(ovalIn: NSRect(x: mark.x - 2.5, y: mark.y - 2.5, width: 5, height: 5)).fill()
    }

    private func set(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        var degrees = atan2(point.y - bounds.midY, point.x - bounds.midX) * 180 / .pi
        // 225°（左下）から時計回りに測る。下の切れ目では近い端に寄せる
        var t = (Self.start - degrees)
        if t < 0 { t += 360 }
        if t > Self.sweep {
            degrees = t - Self.sweep < (360 - Self.sweep) / 2 ? Self.sweep : 0
            t = degrees
        }
        value = Double(min(1, max(0, t / Self.sweep)))
        onChange?(value)
    }

    override func mouseDown(with event: NSEvent) { set(event) }
    override func mouseDragged(with event: NSEvent) { set(event) }

    override func scrollWheel(with event: NSEvent) {
        value = min(1, max(0, value + Double(event.scrollingDeltaY - event.scrollingDeltaX) * 0.004))
        onChange?(value)
    }

    override func accessibilityPerformIncrement() -> Bool { value = min(1, value + 0.1); onChange?(value); return true }
    override func accessibilityPerformDecrement() -> Bool { value = max(0, value - 0.1); onChange?(value); return true }
}

// MARK: - カードのボタン

/// カードの中のアイコンのボタン。系統の色（カードの外観に従う）で描く。選んでいるものは淡い角丸の面を敷く
@MainActor
private final class CardButton: HoverView {
    var onClick: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true } }
    var isEnabled = true { didSet { needsDisplay = true } }
    private let symbol: String
    private let symbolSize: CGFloat
    private let weight: NSFont.Weight

    init(_ symbol: String, _ label: String, symbolSize: CGFloat = 14, weight: NSFont.Weight = .medium, size: CGFloat = 28) {
        self.symbol = symbol
        self.symbolSize = symbolSize
        self.weight = weight
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        toolTip = label
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (isSelected || isHovered) {
            NSColor.labelColor.withAlphaComponent(isSelected ? 0.12 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        }
        let alpha: CGFloat = !isEnabled ? 0.18 : (isSelected || isHovered ? 0.85 : 0.5)
        guard let image = Theme.symbol(symbol, size: symbolSize, weight: weight)?.tinted(NSColor.labelColor.withAlphaComponent(alpha)) else { return }
        let size = image.size
        image.draw(in: NSRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height))
    }

    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick?()
        return true
    }
}
