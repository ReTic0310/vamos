import AppKit

/// サイドバーの最上部の、今のページのドメイン（10.2、N-04）。
/// 登録可能なドメインを濃く、それより前を薄く出す。パス・クエリ・ユーザー情報は出さない。
/// 押すと完全な URL をコマンドバーに出す（⌘L と同じ）
@MainActor
final class DomainPill: HoverView {
    private let label = NSTextField(labelWithString: "")
    private let lock = NSImageView()
    var onClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Theme.cornerRadius
        layer?.cornerCurve = .continuous
        label.lineBreakMode = .byTruncatingHead
        label.translatesAutoresizingMaskIntoConstraints = false
        lock.translatesAutoresizingMaskIntoConstraints = false
        lock.contentTintColor = .secondaryLabelColor
        addSubview(lock)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),
            lock.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            lock.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: lock.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// 読み込みが確定した URL だけを渡す
    func show(_ url: URL?) {
        label.attributedStringValue = Self.text(for: url)
        let insecure = url?.scheme == "http"
        lock.image = insecure ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "保護されていない") : nil
        lock.isHidden = !insecure
        toolTip = insecure ? "保護されていない通信" : nil
    }

    static func text(for url: URL?) -> NSAttributedString {
        let size: CGFloat = 12.5
        guard let url, let host = url.host(percentEncoded: true), !host.isEmpty else {
            return NSAttributedString(string: "検索するか URL を入力", attributes: [
                .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.tertiaryLabelColor,
            ])
        }
        // 国際化ドメイン名は Punycode のまま出す
        let registrable = PublicSuffixList.shared.registrableDomain(of: host) ?? host
        let prefix = host.hasSuffix(registrable) ? String(host.dropLast(registrable.count)) : ""
        let text = NSMutableAttributedString(string: prefix, attributes: [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.tertiaryLabelColor,
        ])
        text.append(NSAttributedString(string: registrable, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor.labelColor,
        ]))
        return text
    }

    override func updateLayer() {
        layer?.backgroundColor = Theme.fill(isHovered ? .selected : .control, effectiveAppearance).cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
}
