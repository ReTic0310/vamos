import AppKit

/// 外部リンクを別の Space で開いたことの小さな知らせ（9.15）。「「仕事」で開きました · 今のSpaceで開き直す」。
/// タブの上端中央に出し、8 秒で消える。押せば開き直す
@MainActor
final class RouteNoticeView: CardView {
    static let lifetime: Duration = .seconds(8)
    private let action: () -> Void
    private var hideTask: Task<Void, Never>?

    init(message: String, actionTitle: String, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: .zero)
        radius = 12
        let icon = NSImageView(image: NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        icon.contentTintColor = .secondaryLabelColor
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 12.5)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let separator = NSTextField(labelWithString: "·")
        separator.textColor = .tertiaryLabelColor
        let button = NSButton(title: actionTitle, target: self, action: #selector(press))
        button.isBordered = false
        button.font = .systemFont(ofSize: 12.5, weight: .semibold)
        button.contentTintColor = .controlAccentColor
        let close = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "閉じる") ?? NSImage(), target: self, action: #selector(dismissNow))
        close.isBordered = false
        close.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        close.contentTintColor = .secondaryLabelColor
        let stack = NSStackView(views: [icon, label, separator, button, close])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(lessThanOrEqualToConstant: 460),
        ])
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: Self.lifetime)
            guard !Task.isCancelled else { return }
            self?.dismissNow()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func press() {
        dismissNow()
        action()
    }

    @objc func dismissNow() {
        hideTask?.cancel()
        hideTask = nil
        removeFromSuperview()
    }
}
