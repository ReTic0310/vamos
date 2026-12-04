import AppKit
import UniformTypeIdentifiers

/// サイドバーの最下部のダウンロードの印（9.11）。今回の起動中にダウンロードがあったときだけ出す。
/// 進行中は周りに進み具合の輪を描く。押すと一覧を出す
@MainActor
final class DownloadsButton: HoverView {
    var downloads: DownloadManager?
    private var popover: NSPopover?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = String(localized: "ダウンロード")
        setAccessibilityRole(.button)
        setAccessibilityLabel(String(localized: "ダウンロード"))
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 30), heightAnchor.constraint(equalToConstant: 30)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    /// 出た・隠れた（Space の切り替え欄が場所を空け直す）
    var onShownChange: (() -> Void)?
    override var isHidden: Bool {
        didSet { if oldValue != isHidden { onShownChange?() } }
    }

    func render() {
        isHidden = downloads?.items.isEmpty ?? true
        needsDisplay = true
        (popover?.contentViewController as? DownloadsListController)?.reload()
    }

    override func draw(_ dirtyRect: NSRect) {
        let colors = themeColors
        if isHovered {
            colors.hover.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: Theme.buttonRadius, yRadius: Theme.buttonRadius).fill()
        }
        let running = !(downloads?.running.isEmpty ?? true)
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        if running {
            // 輪の下地と進み具合（大きさがわからなければ 4 分の 1 の弧）
            let radius: CGFloat = 9.5
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = 2
            colors.fg.withAlphaComponent(0.16).setStroke()
            track.stroke()
            let fraction = downloads?.overallFraction ?? 0.25
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * max(0.04, fraction), clockwise: true)
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            colors.fg.withAlphaComponent(0.85).setStroke()
            arc.stroke()
        }
        let size: CGFloat = running ? 10 : 14
        if let image = Theme.symbol("arrow.down", size: size, weight: .semibold)?.tinted(isHovered || running ? colors.fg : colors.fg2) {
            let rect = NSRect(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2, width: image.size.width, height: image.size.height)
            image.draw(in: rect)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        showList()
    }

    override func accessibilityPerformPress() -> Bool { showList(); return true }

    private func showList() {
        guard let downloads else { return }
        if let popover, popover.isShown { popover.close(); return }
        let popover = SolidPopover.make(DownloadsListController(downloads: downloads), behavior: .transient)
        popover.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
        self.popover = popover
    }
}

/// ダウンロードの一覧：ファイルのアイコン、名前、進み具合か結果、中止か Finder で表示
@MainActor
private final class DownloadsListController: NSViewController {
    private let downloads: DownloadManager
    private let stack = NSStackView()
    private let clear = NSButton(title: String(localized: "終わったものを消す"), target: nil, action: nil)

    init(downloads: DownloadManager) {
        self.downloads = downloads
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: String(localized: "ダウンロード"))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        clear.bezelStyle = .accessoryBarAction
        clear.controlSize = .small
        clear.target = self
        clear.action = #selector(clearFinished)
        let header = NSStackView(views: [title, NSView(), clear])
        header.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(header)
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 320),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8),
        ])
        view = root
        reload()
    }

    func reload() {
        guard isViewLoaded else { return }
        let items = downloads.items.prefix(12)
        var rows = stack.arrangedSubviews.compactMap { $0 as? DownloadRow }
        while rows.count > items.count { rows.removeLast().removeFromSuperview() }
        while rows.count < items.count {
            let row = DownloadRow(downloads: downloads)
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            rows.append(row)
        }
        for (row, item) in zip(rows, items) { row.show(item) }
        clear.isHidden = !downloads.items.contains { $0.status != .running }
        preferredContentSize = view.fittingSize
    }

    @objc private func clearFinished() {
        downloads.clearFinished()
        if downloads.items.isEmpty { view.window?.close() }
    }
}

@MainActor
private final class DownloadRow: HoverView {
    private let downloads: DownloadManager
    private var id: UUID?
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private let action = IconButton("magnifyingglass", String(localized: "Finder で表示"), size: 26)
    private var isFinished = false

    init(downloads: DownloadManager) {
        self.downloads = downloads
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyUpOrDown
        name.font = .systemFont(ofSize: Theme.textSize, weight: .medium)
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        progress.style = .bar
        progress.controlSize = .small
        progress.minValue = 0
        progress.maxValue = 1
        let text = NSStackView(views: [name, progress, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        for view in [icon, text, action] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 52),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 32),
            icon.heightAnchor.constraint(equalToConstant: 32),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.trailingAnchor.constraint(equalTo: action.leadingAnchor, constant: -6),
            progress.widthAnchor.constraint(equalTo: text.widthAnchor),
            action.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            action.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        action.onClick = { [weak self] in
            guard let self, let id = self.id else { return }
            if self.isFinished { downloads.reveal(id) } else { downloads.cancel(id) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ item: DownloadManager.Item) {
        id = item.id
        name.stringValue = item.filename
        let ext = (item.filename as NSString).pathExtension
        if let destination = item.destination, item.status == .finished {
            icon.image = NSWorkspace.shared.icon(forFile: destination.path)
        } else {
            icon.image = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        isFinished = item.status == .finished
        progress.isHidden = item.status != .running
        action.isHidden = !(item.status == .running || (item.status == .finished && item.destination != nil))
        switch item.status {
        case .running:
            if let fraction = item.fraction {
                progress.isIndeterminate = false
                progress.doubleValue = fraction
                detail.stringValue = "\(formatter.string(fromByteCount: item.completed)) / \(formatter.string(fromByteCount: item.total))"
            } else {
                progress.isIndeterminate = true
                progress.startAnimation(nil)
                detail.stringValue = formatter.string(fromByteCount: item.completed)
            }
            action.symbol = "xmark"
            action.toolTip = String(localized: "中止")
        case .finished:
            let size = max(item.total, item.completed)
            detail.stringValue = size > 0 ? String(localized: "完了・\(formatter.string(fromByteCount: size))") : String(localized: "完了")
            action.symbol = "magnifyingglass"
            action.toolTip = String(localized: "Finder で表示")
        case .failed(let message):
            detail.stringValue = String(localized: "失敗：\(message)")
        case .cancelled:
            detail.stringValue = String(localized: "中止しました")
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered else { return }
        NSColor.labelColor.withAlphaComponent(0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }

    override func mouseUp(with event: NSEvent) {
        guard event.clickCount == 2, isFinished, let id else { return }
        downloads.reveal(id)
    }
}
