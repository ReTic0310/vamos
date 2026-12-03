import AppKit

/// Space の作成・編集（9.2）。Arc と同じく 1 つの画面にまとめる：名前、色（大きな面をなぞって選ぶ・色見本・自由な色）、
/// プロファイル、削除。既存の Space は変えたそばから反映し（「完了」で閉じる）、新しい Space は「作成」で作る
@MainActor
final class SpaceEditor: NSViewController, NSTextFieldDelegate {
    private let browser: Browser
    private let spaceID: UUID?
    private let name = NSTextField()
    private let profiles = NSPopUpButton()
    private var swatches: [Swatch] = []
    private let custom = CustomSwatch()
    private let pad = ColorPad()
    private var color: String
    var onDone: (() -> Void)?
    /// 削除を選んだ（確認はサイドバーが出す）
    var onDelete: ((UUID) -> Void)?

    init(browser: Browser, spaceID: UUID?) {
        self.browser = browser
        self.spaceID = spaceID
        let space = spaceID.flatMap { browser.state.space($0) }
        color = space?.color ?? SpaceColor.swatches[browser.state.spaces.count % SpaceColor.swatches.count]
        super.init(nibName: nil, bundle: nil)
        name.stringValue = space?.name ?? ""
        for profile in browser.state.profiles {
            profiles.addItem(withTitle: profile.name)
            profiles.lastItem?.representedObject = profile.id
        }
        let profileID = space?.profileID ?? browser.activeSpace.profileID
        if let index = browser.state.profiles.firstIndex(where: { $0.id == profileID }) { profiles.selectItem(at: index) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var isNew: Bool { spaceID == nil }

    override func loadView() {
        // 名前：枠のない大きな欄（Arc と同じく、その場で書き換える）
        name.isBordered = false
        name.drawsBackground = false
        name.focusRingType = .none
        name.font = .systemFont(ofSize: 17, weight: .semibold)
        name.placeholderString = isNew ? "Space \(browser.state.spaces.count + 1)" : "名前"
        name.delegate = self

        pad.onPick = { [weak self] hex, _ in self?.pick(hex) }

        let colors = NSStackView()
        colors.spacing = 4
        for hex in SpaceColor.swatches {
            let swatch = Swatch(hex: hex)
            swatch.onPick = { [weak self] in self?.pick(hex) }
            swatches.append(swatch)
            colors.addArrangedSubview(swatch)
        }
        custom.onPick = { [weak self] in self?.openColorPanel() }
        colors.addArrangedSubview(custom)

        profiles.controlSize = .small
        profiles.font = .systemFont(ofSize: 12)
        profiles.target = self
        profiles.action = #selector(profileChanged)
        let profileLabel = Self.caption("プロファイル")
        let profileRow = NSStackView(views: [profileLabel, NSView(), profiles])
        profileRow.spacing = 8

        // 下：左に削除（既存の Space で、ほかにも Space があるとき）、右に完了（新しいときはキャンセルと作成）
        var bottom: [NSView] = []
        if !isNew, browser.state.spaces.count > 1 {
            let delete = NSButton(title: "Space を削除", target: self, action: #selector(deleteSpace))
            delete.isBordered = false
            delete.contentTintColor = .systemRed
            delete.font = .systemFont(ofSize: 12, weight: .medium)
            delete.toolTip = "この Space と、そのピン留め・タブを消す"
            bottom.append(delete)
        }
        bottom.append(NSView())
        if isNew {
            let cancel = NSButton(title: "キャンセル", target: self, action: #selector(cancelEdit))
            cancel.keyEquivalent = "\u{1b}"
            bottom.append(cancel)
        }
        let done = NSButton(title: isNew ? "作成" : "完了", target: self, action: #selector(save))
        done.keyEquivalent = "\r"
        bottom.append(done)
        let buttons = NSStackView(views: bottom)
        buttons.spacing = 8

        let stack = NSStackView(views: [name, pad, colors, profileRow, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(10, after: pad)
        stack.setCustomSpacing(16, after: colors)
        stack.setCustomSpacing(16, after: profileRow)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 14, right: 16)
        for view in [name, pad, profileRow, buttons] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
        pad.heightAnchor.constraint(equalToConstant: 140).isActive = true
        stack.widthAnchor.constraint(equalToConstant: 300).isActive = true
        view = stack
        updateSwatches()
    }

    private static func caption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        label.textColor = .secondaryLabelColor
        return label
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if isNew { view.window?.makeFirstResponder(name) }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if NSColorPanel.sharedColorPanelExists { NSColorPanel.shared.close() }
        // 既存の Space は閉じるだけで名前も確定する（Esc や外のクリックで閉じても失わない）
        if !isNew { applyName() }
    }

    /// 色を選んだ。既存の Space はすぐ反映する（なぞっている間も地の色が変わる）
    private func pick(_ hex: String) {
        color = hex
        updateSwatches()
        if let spaceID { browser.updateSpace(spaceID, color: hex) }
    }

    private func openColorPanel() {
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.color = NSColor(hex: color) ?? .gray
        panel.setTarget(self)
        panel.setAction(#selector(customColor(_:)))
        panel.orderFront(nil)
    }

    @objc private func customColor(_ sender: NSColorPanel) {
        guard let rgb = sender.color.usingColorSpace(.sRGB) else { return }
        pick(ColorMath.hex(Double(rgb.redComponent) * 255, Double(rgb.greenComponent) * 255, Double(rgb.blueComponent) * 255))
    }

    private func updateSwatches() {
        for swatch in swatches { swatch.isSelected = swatch.hex.lowercased() == color.lowercased() }
        let isCustom = !swatches.contains { $0.isSelected }
        custom.color = isCustom ? NSColor(hex: color) : nil
        pad.color = NSColor(hex: color)
    }

    private var selectedProfile: UUID { profiles.selectedItem?.representedObject as? UUID ?? browser.state.profiles[0].id }

    @objc private func profileChanged() {
        if let spaceID { browser.updateSpace(spaceID, profileID: selectedProfile) }
    }

    private func applyName() {
        guard let spaceID else { return }
        let title = name.stringValue.trimmingCharacters(in: .whitespaces)
        if !title.isEmpty, title != browser.state.space(spaceID)?.name { browser.updateSpace(spaceID, name: title) }
    }

    @objc private func cancelEdit() {
        onDone?()
    }

    @objc private func deleteSpace() {
        guard let spaceID else { return }
        onDone?()
        onDelete?(spaceID)
    }

    @objc private func save() {
        if isNew {
            let title = name.stringValue.trimmingCharacters(in: .whitespaces)
            browser.createSpace(name: title.isEmpty ? name.placeholderString ?? "Space" : title, color: color, profileID: selectedProfile)
        } else {
            applyName()
        }
        onDone?()
    }

    func controlTextDidChange(_ notification: Notification) {
        // 既存の Space は書いたそばから名前を変える（サイドバーの区切り線の名前もすぐ変わる）
        if !isNew { applyName() }
    }

    // Enter で確定（欄の中の Enter はボタンの keyEquivalent に届かないことがあるため）
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): save(); return true
        case #selector(NSResponder.cancelOperation(_:)): isNew ? cancelEdit() : save(); return true
        default: return false
        }
    }
}

/// 色の面（Arc の「色を選ぶ」面にならう）。横が色相、縦が明るさ。細かな点の模様を重ね、今の色の位置に輪を出す。
/// クリックかドラッグで選ぶ
@MainActor
private final class ColorPad: NSView {
    var onPick: ((String, _ done: Bool) -> Void)?
    var color: NSColor? { didSet { needsDisplay = true } }
    private static let saturation: CGFloat = 0.55
    private static let brightness: ClosedRange<CGFloat> = 0.3...0.97
    private var image: CGImage?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        setAccessibilityRole(.colorWell)
        setAccessibilityLabel("Space の色")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    /// 小さな絵を作って引き伸ばす（なめらかな面になる）
    private static func makeImage() -> CGImage? {
        let width = 72, height = 32
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let color = Self.color(hue: CGFloat(x) / CGFloat(width - 1), level: CGFloat(y) / CGFloat(height - 1))
                let i = ((height - 1 - y) * width + x) * 4
                pixels[i] = UInt8(color.redComponent * 255)
                pixels[i + 1] = UInt8(color.greenComponent * 255)
                pixels[i + 2] = UInt8(color.blueComponent * 255)
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)
        return provider.flatMap {
            CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    /// level：0 が下（暗い）、1 が上（明るい）
    private static func color(hue: CGFloat, level: CGFloat) -> NSColor {
        let b = brightness.lowerBound + (brightness.upperBound - brightness.lowerBound) * level
        // 明るいほど淡く（Arc の色に近い、やわらかい色）
        let s = saturation * (1 - 0.35 * level)
        return NSColor(hue: hue, saturation: s, brightness: b, alpha: 1).usingColorSpace(.sRGB) ?? .gray
    }

    override func draw(_ dirtyRect: NSRect) {
        if image == nil { image = Self.makeImage() }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        if let image {
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
        }
        // 細かな点の模様
        NSColor.black.withAlphaComponent(0.08).setFill()
        let step: CGFloat = 7
        var y = step / 2
        while y < bounds.height {
            var x = step / 2
            while x < bounds.width {
                NSRect(x: x, y: y, width: 1.2, height: 1.2).fill()
                x += step
            }
            y += step
        }
        // 今の色の位置
        guard let color = color?.usingColorSpace(.sRGB) else { return }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let range = Self.brightness
        let level = min(1, max(0, (brightness - range.lowerBound) / (range.upperBound - range.lowerBound)))
        let center = NSPoint(x: 8 + hue * (bounds.width - 16), y: 8 + level * (bounds.height - 16))
        let ring = NSRect(x: center.x - 8, y: center.y - 8, width: 16, height: 16)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: ring).fill()
        NSGraphicsContext.restoreGraphicsState()
        color.setFill()
        NSBezierPath(ovalIn: ring.insetBy(dx: 3, dy: 3)).fill()
    }

    private func pick(_ event: NSEvent, done: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        let hue = min(1, max(0, (point.x - 8) / max(1, bounds.width - 16)))
        let level = min(1, max(0, (point.y - 8) / max(1, bounds.height - 16)))
        let picked = Self.color(hue: hue, level: level)
        color = picked
        onPick?(ColorMath.hex(Double(picked.redComponent) * 255, Double(picked.greenComponent) * 255, Double(picked.blueComponent) * 255), done)
    }

    override func mouseDown(with event: NSEvent) { pick(event, done: false) }
    override func mouseDragged(with event: NSEvent) { pick(event, done: false) }
    override func mouseUp(with event: NSEvent) { pick(event, done: true) }
}

/// 「ほかの色」：虹色の丸。押すとカラーパネルを出す。選んだ色が 8 色にないときは、その色で塗って輪を描く
@MainActor
private final class CustomSwatch: HoverView {
    var onPick: (() -> Void)?
    var color: NSColor? { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = "ほかの色"
        setAccessibilityRole(.button)
        setAccessibilityLabel("ほかの色")
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 24), heightAnchor.constraint(equalToConstant: 24)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let inset: CGFloat = color != nil || isHovered ? 4 : 3
        let rect = bounds.insetBy(dx: inset, dy: inset)
        if let color {
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.labelColor.withAlphaComponent(0.85).setStroke()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 1.5
            ring.stroke()
            return
        }
        // 色相を 24 に分けた扇で、色の輪を描く
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let steps = 24
        for i in 0..<steps {
            let wedge = NSBezierPath()
            wedge.move(to: center)
            wedge.appendArc(withCenter: center, radius: rect.width / 2, startAngle: CGFloat(i) * 360 / CGFloat(steps), endAngle: CGFloat(i + 1) * 360 / CGFloat(steps) + 0.5)
            wedge.close()
            NSColor(hue: CGFloat(i) / CGFloat(steps), saturation: 0.55, brightness: 0.95, alpha: 1).setFill()
            wedge.fill()
        }
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() }
    }

    override func accessibilityPerformPress() -> Bool { onPick?(); return true }
}

/// 色見本の丸。選んでいるものは外側に輪を描く
@MainActor
private final class Swatch: HoverView {
    let hex: String
    var onPick: (() -> Void)?
    var isSelected = false { didSet { needsDisplay = true } }

    init(hex: String) {
        self.hex = hex
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityRole(.button)
        setAccessibilityLabel("色 \(hex)")
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 24), heightAnchor.constraint(equalToConstant: 24)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let fill = NSColor(hex: hex) ?? .gray
        let inset: CGFloat = isSelected || isHovered ? 4 : 3
        fill.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset)).fill()
        // 地との境目が見えるように、ごく薄い線を引く
        NSColor.labelColor.withAlphaComponent(0.12).setStroke()
        let edge = NSBezierPath(ovalIn: bounds.insetBy(dx: inset + 0.25, dy: inset + 0.25))
        edge.lineWidth = 0.5
        edge.stroke()
        if isSelected {
            NSColor.labelColor.withAlphaComponent(0.85).setStroke()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 1.5
            ring.stroke()
        }
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPick?() }
    }

    override func accessibilityPerformPress() -> Bool { onPick?(); return true }
}
