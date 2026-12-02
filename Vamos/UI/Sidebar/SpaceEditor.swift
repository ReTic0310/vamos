import AppKit

/// Space の作成・編集（9.2）。下部バーの「＋」か、その Space の印から出すポップオーバー。
/// 見出し、名前、色（8 色と自由な色）、プロファイル、右下に「キャンセル」と「作成／保存」
@MainActor
final class SpaceEditor: NSViewController, NSTextFieldDelegate {
    private let browser: Browser
    private let spaceID: UUID?
    private let name = NSTextField()
    private let profiles = NSPopUpButton()
    private var swatches: [Swatch] = []
    private let custom = CustomSwatch()
    private var color: String
    var onDone: (() -> Void)?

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

    override func loadView() {
        let title = NSTextField(labelWithString: spaceID == nil ? "新しい Space" : "Space を編集")
        title.font = .systemFont(ofSize: 13, weight: .semibold)

        // 名前：角を丸めた薄い面の中に、枠のない欄を置く
        let nameBox = NSView()
        nameBox.wantsLayer = true
        nameBox.layer?.cornerRadius = 8
        nameBox.layer?.cornerCurve = .continuous
        nameBox.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        name.isBordered = false
        name.drawsBackground = false
        name.focusRingType = .none
        name.font = .systemFont(ofSize: 13)
        name.placeholderString = spaceID == nil ? "Space \(browser.state.spaces.count + 1)" : "名前"
        name.delegate = self
        name.translatesAutoresizingMaskIntoConstraints = false
        nameBox.addSubview(name)
        NSLayoutConstraint.activate([
            nameBox.heightAnchor.constraint(equalToConstant: 30),
            name.leadingAnchor.constraint(equalTo: nameBox.leadingAnchor, constant: 9),
            name.trailingAnchor.constraint(equalTo: nameBox.trailingAnchor, constant: -9),
            name.centerYAnchor.constraint(equalTo: nameBox.centerYAnchor),
        ])

        let colors = NSStackView()
        colors.spacing = 6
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
        let profileLabel = Self.caption("プロファイル")
        let profileRow = NSStackView(views: [profileLabel, NSView(), profiles])
        profileRow.spacing = 8

        let cancel = NSButton(title: "キャンセル", target: self, action: #selector(cancelEdit))
        cancel.keyEquivalent = "\u{1b}"
        cancel.controlSize = .regular
        let done = NSButton(title: spaceID == nil ? "作成" : "保存", target: self, action: #selector(save))
        done.keyEquivalent = "\r"
        let buttons = NSStackView(views: [NSView(), cancel, done])
        buttons.spacing = 8

        let stack = NSStackView(views: [title, nameBox, Self.caption("色"), colors, profileRow, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(12, after: title)
        stack.setCustomSpacing(14, after: nameBox)
        stack.setCustomSpacing(8, after: stack.arrangedSubviews[2])
        stack.setCustomSpacing(14, after: colors)
        stack.setCustomSpacing(16, after: profileRow)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        for view in [nameBox, profileRow, buttons] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        }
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
        view.window?.makeFirstResponder(name)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        if NSColorPanel.sharedColorPanelExists { NSColorPanel.shared.close() }
    }

    private func pick(_ hex: String) {
        color = hex
        updateSwatches()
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
        color = ColorMath.hex(Double(rgb.redComponent) * 255, Double(rgb.greenComponent) * 255, Double(rgb.blueComponent) * 255)
        updateSwatches()
    }

    private func updateSwatches() {
        for swatch in swatches { swatch.isSelected = swatch.hex.lowercased() == color.lowercased() }
        let isCustom = !swatches.contains { $0.isSelected }
        custom.color = isCustom ? NSColor(hex: color) : nil
    }

    @objc private func cancelEdit() {
        onDone?()
    }

    @objc private func save() {
        let title = name.stringValue.trimmingCharacters(in: .whitespaces)
        let profileID = profiles.selectedItem?.representedObject as? UUID ?? browser.state.profiles[0].id
        if let spaceID {
            let current = browser.state.space(spaceID)?.name ?? ""
            browser.updateSpace(spaceID, name: title.isEmpty ? current : title, color: color, profileID: profileID)
        } else {
            browser.createSpace(name: title.isEmpty ? name.placeholderString ?? "Space" : title, color: color, profileID: profileID)
        }
        onDone?()
    }

    // Enter で保存（欄の中の Enter はボタンの keyEquivalent に届かないことがあるため）
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): save(); return true
        case #selector(NSResponder.cancelOperation(_:)): cancelEdit(); return true
        default: return false
        }
    }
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
