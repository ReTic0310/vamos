import AppKit

/// タブの Web 表示の上端中央に重ねて出す確認の画面（9.0、9.9、N-04、N-07）。
/// JS のダイアログ、Basic 認証、外部アプリへの受け渡しの確認に使う。
/// - 先頭に要求元のオリジンを示す
/// - 既定のボタンを置かない。出してから 500ms は入力を受け付けない
/// - Esc は「キャンセル」の役のボタンと同じ
@MainActor
final class PromptView: CardView {
    struct Spec {
        struct Field {
            var placeholder: String
            var secure = false
            var initial = ""
        }

        /// 要求元のオリジン（表示用）。長ければ先頭から省き、末尾の登録可能なドメインを残す
        var origin: String
        /// オリジンの下の行に出す補足（埋め込みの枠からの依頼の「<枠のサイト> の埋め込みページ」。9.0、N-04）
        var note: String? = nil
        var message: String
        var fields: [Field] = []
        /// 左から順。`cancelIndex` は Esc と同じ役
        var buttons: [String]
        var cancelIndex: Int?
        /// ページが移っても残すか。アプリからの問い（パスワードの保存、翻訳のデータ）だけ true。
        /// ページの依頼（ダイアログ・外部アプリ・認証・カメラ・パスキー・通知）は、移ったら取り下げる（前のページの依頼を新しいページの上で通さない）
        var keepsAcrossNavigation = false
    }

    struct Answer {
        /// 押したボタンの番号。nil は取り下げ（タブが閉じたなど）
        var button: Int?
        var values: [String]
    }

    static let inputDelay: Duration = .milliseconds(500)

    let spec: Spec
    private var fields: [NSTextField] = []
    private var buttons: [NSButton] = []
    private var completion: ((Answer) -> Void)?
    /// 出てから `inputDelay` たったらボタンを押せるようにする待ち。見えるようになるたびに止めて始め直す
    private var enableTask: Task<Void, Never>?

    init(spec: Spec, completion: @escaping (Answer) -> Void) {
        self.spec = spec
        self.completion = completion
        super.init(frame: .zero)
        radius = 14
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let contentWidth: CGFloat = 360

    private func build() {
        // 要求元：鍵か地球の印と、オリジン（なりすましを見分ける手がかりなので、本文より先に置く）
        let secure = spec.origin.hasPrefix("https://")
        let icon = NSImageView(image: NSImage(systemSymbolName: secure ? "lock.fill" : "globe", accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        icon.contentTintColor = .secondaryLabelColor
        let origin = NSTextField(labelWithString: spec.origin)
        origin.font = .systemFont(ofSize: 12, weight: .semibold)
        origin.textColor = .secondaryLabelColor
        // 先頭から省く（`https://bank.example.…attacker.com` の形で中ほどを省くと、末尾の本当のサイトが消える。Chrome の ElideHost と同じく、
        // 登録可能なドメインを残す）
        origin.lineBreakMode = .byTruncatingHead
        origin.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [icon, origin])
        header.orientation = .horizontal
        header.spacing = 5

        let message = NSTextField(wrappingLabelWithString: spec.message)
        message.font = .systemFont(ofSize: 13)
        message.textColor = .labelColor
        message.preferredMaxLayoutWidth = Self.contentWidth
        message.isSelectable = true

        var rows: [NSView] = [header]
        if let text = spec.note {
            let note = NSTextField(labelWithString: text)
            note.font = .systemFont(ofSize: 12, weight: .semibold)
            note.textColor = .secondaryLabelColor
            note.lineBreakMode = .byTruncatingHead
            note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            rows.append(note)
        }
        if !spec.message.isEmpty { rows.append(message) }

        for field in spec.fields {
            let input = field.secure ? NSSecureTextField() : NSTextField()
            input.placeholderString = field.placeholder
            input.stringValue = field.initial
            input.bezelStyle = .roundedBezel
            input.controlSize = .large
            input.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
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
            button.controlSize = .large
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
        stack.setCustomSpacing(6, after: header)
        if spec.note != nil { stack.setCustomSpacing(6, after: rows[1]) }
        if let last = rows.dropLast().last { stack.setCustomSpacing(14, after: last) }
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 14, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36).isActive = true
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: Self.contentWidth + 36),
        ])
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 外れたとき・付いたときのどちらも、前の待ちを止める（前の待ちの続きで、戻ってすぐ押せるようにしない）
        enableTask?.cancel()
        enableTask = nil
        buttons.forEach { $0.isEnabled = false }
        guard window != nil else { return }
        // 入力欄がなければ確認そのものが受けて、Esc を「キャンセル」にする
        window?.makeFirstResponder(fields.first ?? self)
        // タブを切り替えて戻ったときも、出たばかりのときと同じく少し待つ（N-07）
        enableTask = Task { [weak self] in
            try? await Task.sleep(for: Self.inputDelay)
            guard !Task.isCancelled else { return }
            self?.buttons.forEach { $0.isEnabled = true }
        }
    }

    override var acceptsFirstResponder: Bool { fields.isEmpty }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) } else { super.keyDown(with: event) }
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
        enableTask?.cancel()
        let values = fields.map(\.stringValue)
        // 確認がフォーカスを持っていたら、閉じたあとはページへ戻す
        let hadFocus = (window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false
        let host = superview as? TabView
        removeFromSuperview()
        if hadFocus, let host { host.window?.makeFirstResponder(host.webView) }
        completion(Answer(button: button, values: values))
    }
}
