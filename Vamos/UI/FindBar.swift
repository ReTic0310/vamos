import AppKit
import WebKit

/// ページ内検索のバー（F-17、9.0）。Web 表示の右上に浮かせる。
/// Enter で次、⇧Enter で前、Esc で閉じる。件数は公開 API で取れないので出さず、見つからないときだけそう出す
@MainActor
final class FindBar: NSView, NSTextFieldDelegate {
    private let field = NSTextField()
    private let status = NSTextField(labelWithString: "")
    private let previous = IconButton("chevron.up", "前を検索（⌘⇧G）", size: 24)
    private let next = IconButton("chevron.down", "次を検索（⌘G）", size: 24)
    private let close = IconButton("xmark", "閉じる（Esc）", size: 24)
    /// 検索する相手（表示中のタブ）
    weak var webView: WKWebView?
    var onClose: (() -> Void)?
    private var searchTask: Task<Void, Never>?

    var text: String { field.stringValue }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "ページ内を検索"
        field.setAccessibilityIdentifier("findBar.field")
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        status.font = .systemFont(ofSize: 12)
        status.setContentCompressionResistancePriority(.required, for: .horizontal)
        for button in [previous, next, close] { button.symbolSize = 11 }
        let stack = NSStackView(views: [field, status, previous, next, close])
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.setCustomSpacing(8, after: status)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 320),
            heightAnchor.constraint(equalToConstant: 38),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        previous.onClick = { [weak self] in self?.find(backwards: true) }
        next.onClick = { [weak self] in self?.find(backwards: false) }
        close.onClick = { [weak self] in self?.onClose?() }
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
        shadow.shadowBlurRadius = 14
        shadow.shadowOffset = NSSize(width: 0, height: -6)
        self.shadow = shadow
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    func render() {
        let colors = Theme.colors
        appearance = colors.appearance
        layer?.backgroundColor = colors.solid.cgColor
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.borderColor = colors.fg.withAlphaComponent(0.12).cgColor
        field.textColor = colors.fg
        status.textColor = colors.fg3
        for button in [previous, next, close] { button.needsDisplay = true }
    }

    /// 欄にフォーカスを置き、入っている文字を選ぶ
    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    var isEditing: Bool {
        guard let editor = field.currentEditor() else { return false }
        return window?.firstResponder === editor
    }

    /// 次（または前）の一致へ移る
    func find(backwards: Bool) {
        let string = field.stringValue
        guard let webView, !string.isEmpty else {
            status.stringValue = ""
            updateButtons()
            return
        }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.caseSensitive = false
        configuration.wraps = true
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            let found = await withCheckedContinuation { continuation in
                webView.find(string, configuration: configuration) { continuation.resume(returning: $0.matchFound) }
            }
            guard let self, !Task.isCancelled, self.field.stringValue == string else { return }
            self.status.stringValue = found ? "" : "見つかりません"
            self.updateButtons()
        }
    }

    /// ページ上の選択（一致の強調）を外す
    func clearSelection() {
        searchTask?.cancel()
        webView?.evaluateJavaScript("window.getSelection().removeAllRanges()", in: nil, in: .defaultClient)
    }

    private func updateButtons() {
        let enabled = !field.stringValue.isEmpty && status.stringValue.isEmpty
        previous.isEnabled = enabled
        next.isEnabled = enabled
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        // 変換中（未確定の文字があるあいだ）は探さない
        if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() { return }
        find(backwards: false)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            find(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}
