import AppKit

/// ウィンドウの地。外観（ライト／ダーク）が変わったら描き直す
@MainActor
final class RootView: NSView {
    var onAppearanceChange: (() -> Void)?
    override var mouseDownCanMoveWindow: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

/// サイドバーが隠れているとき、ポインタを左端へ寄せたことを知らせる
@MainActor
final class EdgeView: NSView {
    var onEnter: (() -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    /// クリックは下（サイドバーや Web 表示）へ素通りさせる
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 追跡範囲の出入りを、クロージャで知らせる（ビューの持ち主が複数の範囲を見分けるため）
@MainActor
final class HoverWatcher: NSResponder {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    private var area: NSTrackingArea?

    /// `view` 全体を見張る（大きさが変わっても追う）
    func watch(_ view: NSView) {
        if let area { view.removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        view.addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

/// Web 表示の上端に短く重ねる知らせ（10.2）
@MainActor
final class Toast: NSVisualEffectView {
    private let label = NSTextField(labelWithString: "")
    private var hideTask: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.cgColor
        alphaValue = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ text: NSAttributedString, for seconds: Double) {
        label.attributedStringValue = text
        hideTask?.cancel()
        Theme.animate(Theme.quick) { self.animator().alphaValue = 1 }
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            Theme.animate(Theme.slide) { self.animator().alphaValue = 0 }
        }
    }
}

/// ページの全画面は WebKit が別の窓で出すので、知らせは画面の上端に浮かぶ小窓で出す（10.2）
@MainActor
enum FullscreenNotice {
    private static var panel: NSPanel?
    private static var hideTask: Task<Void, Never>?

    static func show(_ message: String, for seconds: Double) {
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        let size = label.fittingSize
        let frame = NSRect(x: 0, y: 0, width: size.width + 28, height: size.height + 14)
        let panel = self.panel ?? {
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.ignoresMouseEvents = true
            panel.hasShadow = false
            return panel
        }()
        let background = NSView(frame: frame)
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        background.layer?.cornerRadius = 8
        label.frame = NSRect(x: 14, y: 7, width: size.width, height: size.height)
        background.addSubview(label)
        panel.contentView = background
        if let screen = NSScreen.main {
            panel.setFrame(NSRect(x: screen.frame.midX - frame.width / 2, y: screen.frame.maxY - frame.height - 24, width: frame.width, height: frame.height), display: true)
        }
        panel.orderFrontRegardless()
        self.panel = panel
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
        }
    }
}
