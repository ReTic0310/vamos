import AppKit

/// タブの Web 表示の上端中央に重ねて出す確認の画面（9.0、9.9、N-04、N-07）。
/// JS のダイアログ、Basic 認証、外部アプリへの受け渡しの確認に使う。
/// - 先頭に要求元のオリジンを示す
/// - 既定のボタンを置かない。出してから 500ms は入力を受け付けない
/// - Esc は「キャンセル」の役のボタンと同じ
@MainActor
final class PromptView: NSVisualEffectView {
    struct Spec {
        struct Field {
            var placeholder: String
            var secure = false
            var initial = ""
        }

        /// 要求元のオリジン（表示用）
        var origin: String
        var message: String
        var fields: [Field] = []
        /// 左から順。`cancelIndex` は Esc と同じ役
        var buttons: [String]
        var cancelIndex: Int?
    }

    struct Answer {
        /// 押したボタンの番号。nil は取り下げ（タブが閉じたなど）
        var button: Int?
        var values: [String]
    }

    static let inputDelay: Duration = .milliseconds(500)

    private let spec: Spec
    private var fields: [NSTextField] = []
    private var buttons: [NSButton] = []
    private var completion: ((Answer) -> Void)?

    init(spec: Spec, completion: @escaping (Answer) -> Void) {
        self.spec = spec
        self.completion = completion
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        let origin = NSTextField(labelWithString: spec.origin)
        origin.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        origin.lineBreakMode = .byTruncatingMiddle
        origin.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let message = NSTextField(wrappingLabelWithString: spec.message)
        message.preferredMaxLayoutWidth = 380
        message.isSelectable = true

        var rows: [NSView] = [origin]
        if !spec.message.isEmpty { rows.append(message) }

        for field in spec.fields {
            let input = field.secure ? NSSecureTextField() : NSTextField()
            input.placeholderString = field.placeholder
            input.stringValue = field.initial
            input.widthAnchor.constraint(equalToConstant: 380).isActive = true
            fields.append(input)
            rows.append(input)
        }

        let buttonRow = NSStackView()
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 8
        buttonRow.addView(NSView(), in: .leading)
        for (index, title) in spec.buttons.enumerated() {
            let button = NSButton(title: title, target: self, action: #selector(pressed(_:)))
            button.tag = index
            button.bezelStyle = .push
            button.keyEquivalent = "" // 既定のボタンを置かない
            button.isEnabled = false
            buttons.append(button)
            buttonRow.addView(button, in: .trailing)
        }
        rows.append(buttonRow)

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: 412),
        ])
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        if let first = fields.first { window?.makeFirstResponder(first) }
        Task { [weak self] in
            try? await Task.sleep(for: Self.inputDelay)
            self?.buttons.forEach { $0.isEnabled = true }
        }
    }

    override func cancelOperation(_ sender: Any?) {
        guard let cancel = spec.cancelIndex, buttons.first?.isEnabled == true else { return }
        finish(button: cancel)
    }

    @objc private func pressed(_ sender: NSButton) {
        finish(button: sender.tag)
    }

    /// 答えずに取り下げる（タブを閉じたときなど）
    func dismiss() {
        finish(button: nil)
    }

    private func finish(button: Int?) {
        guard let completion else { return }
        self.completion = nil
        let values = fields.map(\.stringValue)
        removeFromSuperview()
        completion(Answer(button: button, values: values))
    }
}
