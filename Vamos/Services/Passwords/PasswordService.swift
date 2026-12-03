import AppKit
import LocalAuthentication
import WebKit
import os

/// 本人確認（Touch ID かパスワード）（9.7）。通した LAContext で、Secure Enclave の鍵を使ってパスワードを開く。
/// 聞き直さない 5 分は、同じオリジンへの入力に限る（`scope`）。設定での表示・コピーと、別のサブドメインへの入力は毎回聞く（`scope` が nil）
@MainActor
final class PasswordAuthenticator {
    static let grace: TimeInterval = 300
    private var cached: (context: LAContext, scope: String, at: Date)?
    /// 猶予を測る時計。ふだんは単調な時計（眠っていたあいだも進み、壁時計を合わせ直しても戻らない）を Date の形にしたもの。
    /// テストでは差し替える
    var now: () -> Date = PasswordAuthenticator.monotonicNow

    private nonisolated static let origin = ContinuousClock.now

    /// 単調な時計の今（起動からの経過を Date の形にしたもの。壁時計の日時としては使わない）
    nonisolated static func monotonicNow() -> Date {
        let elapsed = ContinuousClock.now - origin
        return Date(timeIntervalSinceReferenceDate: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
    }
    /// 本人確認そのもの（テストでは差し替える。本物は Touch ID かパスワードの画面を出す）
    var evaluate: @MainActor (LAContext, String) async throws -> Bool = { context, reason in
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }

    func authenticate(reason: String, scope: String?) async -> LAContext? {
        // 経過が負（時計が戻った）なら切れたものとみなす
        if let scope, let cached, cached.scope == scope {
            let elapsed = now().timeIntervalSince(cached.at)
            if elapsed >= 0, elapsed < Self.grace { return cached.context }
        }
        let context = LAContext()
        context.localizedCancelTitle = String(localized: "キャンセル")
        do {
            guard try await evaluate(context, reason) else { return nil }
            if let scope { cached = (context, scope, now()) }
            return context
        } catch {
            return nil
        }
    }
}

/// パスワードの保存と自動入力（F-08、9.7）。ページ側（PasswordScript）から `vamosPassword` で知らせを受ける。
/// 守る規則：
/// - 受け口は専用の隔離した世界にだけ置き、ほかの世界からの知らせは捨てる
/// - 送り元のオリジンは WebKit の枠の情報から得る（ページが送った値は使わない）
/// - 一番上の枠か、一番上のページと同じサイトの枠だけ。読み込んだだけでは入れず、利用者が候補を選び、本人確認を通したときだけ入れる
/// - 入れる直前に、枠のオリジンと保存したオリジンをもう一度突き合わせる（ページが移っていたら入れない）
/// - 保存を尋ねるのは https（と localhost）だけ
@MainActor
final class PasswordService: NSObject, WKScriptMessageHandlerWithReply {
    let store: PasswordStore
    let authenticator = PasswordAuthenticator()
    /// 本人確認（理由、聞き直さない範囲）。通れば LAContext。テストでは差し替える
    lazy var authenticate: @MainActor (String, String?) async -> LAContext? = { [authenticator] reason, scope in
        await authenticator.authenticate(reason: reason, scope: scope)
    }
    /// 別のサブドメインで保存したパスワードを入れてよいか、利用者に確かめる（9.7）。テストでは差し替える
    lazy var confirmOtherHost: @MainActor (Field, PasswordEntry) async -> Bool = { [weak self] field, entry in
        guard let tabID = field.tabID, let view = self?.promptHost?(tabID) else { return false }
        let answer = await view.ask(.init(
            origin: field.origin.description,
            message: String(localized: "\(entry.host) で保存したパスワードを、\(field.origin.host) に入れますか？\n別のサブドメインです。同じ会社のログイン画面だと分かっているときだけ入れてください。"),
            buttons: [String(localized: "入れない"), String(localized: "入れる")],
            cancelIndex: 0
        ))
        return answer.button == 1
    }
    /// Web 表示がどのタブ・プロファイルのものか、表示中か
    var context: ((WKWebView) -> PageContext?)?
    /// 候補と確認を出すタブの表示
    var promptHost: ((UUID) -> TabView?)?
    /// 「パスワードを管理…」（設定を開く）
    var onManage: (() -> Void)?
    /// 保存を尋ねるかの判定（テスト用）
    var onDecision: ((PasswordSaveDecision) -> Void)?
    var now: () -> Date = Date.init
    /// プライベートウィンドウ（9.17）：保存を尋ねず、入力しても「最後に使った日時」を書かない（何もディスクに残さない）
    var isPrivate = false

    struct PageContext {
        var tabID: UUID?
        var profileID: UUID
        var displayed: Bool
    }

    /// フォーカスの来たログインの欄
    struct Field {
        weak var webView: WKWebView?
        var frame: WKFrameInfo
        var id: Int
        var hasPassword: Bool
        var origin: PasswordOrigin
        var profileID: UUID
        var tabID: UUID?
        /// 一番上の枠のビューポートでの位置（CSS の px）
        var rect: CGRect
    }

    /// 出している候補
    struct Menu {
        var field: Field
        var entries: [PasswordEntry]
        var selected: Int?
    }

    private(set) var menu: Menu?
    /// 最後にフォーカスの来た欄（候補がなくても。テストで使う）
    private(set) var lastField: Field?
    private weak var menuView: PasswordMenuView?
    /// ID だけを先に送る画面で送った ID（次の画面のパスワードと組にする）。Web 表示ごと
    private var recentUsername: [ObjectIdentifier: (site: String, username: String, at: Date)] = [:]
    /// 保存・更新の確認を出しているタブの Web 表示。1 つのタブで 1 度に 1 つ（ページが送信を繰り返して確認を積ませない）
    private var pendingSavePrompts: [ObjectIdentifier: Submission] = [:]
    /// 保存・更新を尋ねるのは、ページの中の本物の操作（クリック・キー）からこの秒数のうちの送信だけ（9.12）
    static let saveGestureWindow: TimeInterval = 120
    /// 候補を新しく開いてよい、本物の操作からの秒数
    static let menuGestureWindow: TimeInterval = 2
    private let logger = Logger(subsystem: "Vamos", category: "Passwords")

    init(store: PasswordStore) {
        self.store = store
    }

    // MARK: - ページからの知らせ

    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                           replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            // 専用の世界からの知らせだけ
            guard message.world.name == PasswordScript.world.name, let webView = message.webView,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else {
                replyHandler(nil, nil)
                return
            }
            let frame = message.frameInfo
            Task { @MainActor in
                let reply = await self.handle(type, body: body, frame: frame, webView: webView)
                replyHandler(reply, nil)
            }
        }
    }

    private func handle(_ type: String, body: [String: Any], frame: WKFrameInfo, webView: WKWebView) async -> Any? {
        switch type {
        case "focus":
            return await focus(body, frame: frame, webView: webView)
        case "blur":
            if menu?.field.webView === webView { hideMenu(notifyPage: false) }
            return nil
        case "key":
            return key(body["key"] as? String ?? "", webView: webView)
        case "submit":
            await submitted(username: Self.text(body["username"]), password: Self.text(body["password"]), frame: frame, webView: webView)
            return nil
        case "username":
            let username = Self.text(body["username"])
            if !isPrivate, let origin = Self.origin(of: frame), !username.isEmpty {
                recentUsername[ObjectIdentifier(webView)] = (origin.site(), username, now())
            }
            return nil
        default:
            return nil
        }
    }

    private static func text(_ value: Any?) -> String {
        String((value as? String ?? "").prefix(4096))
    }

    static func origin(of frame: WKFrameInfo) -> PasswordOrigin? {
        let origin = frame.securityOrigin
        return PasswordOrigin(scheme: origin.protocol, host: origin.host, port: origin.port)
    }

    // MARK: - 候補

    /// 欄に入れてよい候補。別サイトの枠、オリジンの分からない枠では空
    func suggestions(for field: Field) -> [PasswordEntry] {
        guard let webView = field.webView,
              PasswordMatching.frameAllowed(frame: field.origin, isMainFrame: field.frame.isMainFrame, main: webView.url.flatMap(PasswordOrigin.init(url:)))
        else { return [] }
        return PasswordMatching.candidates(store.entries(profileID: field.profileID), for: field.origin)
    }

    private func focus(_ body: [String: Any], frame: WKFrameInfo, webView: WKWebView) async -> Bool {
        guard let id = (body["field"] as? NSNumber)?.intValue, let origin = Self.origin(of: frame),
              let context = context?(webView) else { return false }
        let rectBody = body["rect"] as? [String: Any] ?? [:]
        func number(_ key: String) -> CGFloat { CGFloat((rectBody[key] as? NSNumber)?.doubleValue ?? 0) }
        var rect = CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height"))
        let field = Field(webView: webView, frame: frame, id: id, hasPassword: body["hasPassword"] as? Bool ?? true, origin: origin,
                          profileID: context.profileID, tabID: context.tabID, rect: rect)
        lastField = field
        let entries = suggestions(for: field)
        // 新しく開くのは、本物のクリック・キー（Tab）のすぐあとのフォーカスだけ。ページの `el.focus()` は本物のフォーカスとして
        // 届くので、操作なしに開かせない（開いている同じ欄の位置の知らせ直しは通す）
        let reopening = menu.map { $0.field.webView === webView && $0.field.id == id } ?? false
        let recentInput = (webView as? VamosWebView)?.lastUserInput.map { Date().timeIntervalSince($0) <= Self.menuGestureWindow } ?? false
        guard context.displayed, !entries.isEmpty, reopening || recentInput else {
            if menu?.field.webView === webView { hideMenu(notifyPage: false) }
            return false
        }
        // 別オリジンの枠の中の欄は、一番上の枠で iframe の位置を探して足す
        if !frame.isMainFrame, body["offsetKnown"] as? Bool != true,
           let offset = try? await webView.callAsyncJavaScript(PasswordScript.frameRect, arguments: ["origin": origin.description],
                                                               in: nil, contentWorld: PasswordScript.world) as? [String: Any] {
            rect.origin.x += CGFloat((offset["x"] as? NSNumber)?.doubleValue ?? 0)
            rect.origin.y += CGFloat((offset["y"] as? NSNumber)?.doubleValue ?? 0)
        }
        var placed = field
        placed.rect = rect
        let keep = menu.flatMap { $0.field.webView === webView && $0.field.id == id && $0.entries == entries ? $0.selected : nil }
        menu = Menu(field: placed, entries: entries, selected: keep)
        render()
        return true
    }

    /// 矢印で選び、Enter で入れ、Esc で閉じる。ページはフォーカスを持ったまま
    private func key(_ key: String, webView: WKWebView) -> [String: Any] {
        guard var current = menu, current.field.webView === webView else { return ["open": false] }
        let count = current.entries.count
        switch key {
        case "ArrowDown":
            current.selected = current.selected.map { ($0 + 1) % count } ?? 0
        case "ArrowUp":
            current.selected = current.selected.map { ($0 + count - 1) % count } ?? count - 1
        case "Enter":
            if let index = current.selected { choose(index) }
            return ["open": false]
        default:
            hideMenu(notifyPage: false)
            return ["open": false]
        }
        menu = current
        menuView?.selected = current.selected
        return ["open": true, "selected": current.selected != nil]
    }

    /// 候補を選んだ
    func choose(_ index: Int) {
        guard let current = menu, current.entries.indices.contains(index) else { return }
        let entry = current.entries[index]
        hideMenu(notifyPage: true)
        Task { await fill(entry, into: current.field) }
    }

    /// 選んだ候補を、その枠の欄に入れる。本人確認を通したときだけ
    @discardableResult
    func fill(_ entry: PasswordEntry, into field: Field) async -> Bool {
        guard let webView = field.webView, field.profileID == entry.profileID, let saved = PasswordOrigin(entry.origin),
              let rank = PasswordMatching.rank(entry: saved, target: field.origin),
              PasswordMatching.frameAllowed(frame: field.origin, isMainFrame: field.frame.isMainFrame, main: webView.url.flatMap(PasswordOrigin.init(url:)))
        else {
            logger.notice("入れる先のオリジンが合わないので入れない")
            return false
        }
        // 別のサブドメインで保存したもの：攻撃者が同じドメインの別のホストを持っていると、そこへ渡ってしまう。
        // 明示して確かめ、本人確認も毎回にする
        if rank == .sameSite, await !confirmOtherHost(field, entry) { return false }
        let scope = rank == .exact ? field.origin.description : nil
        guard let context = await authenticate(String(localized: "\(field.origin.host) のパスワードを入力"), scope),
              let password = store.password(of: entry.id, context: context) else { return false }
        // 本人確認の間にページが移っていないか、もう一度（枠の中では、スクリプトがその時点のオリジンと比べる）
        guard webView.url.flatMap(PasswordOrigin.init(url:)).map({ PasswordMatching.frameAllowed(frame: field.origin, isMainFrame: field.frame.isMainFrame, main: $0) }) == true
        else { return false }
        let arguments: [String: Any] = [
            "field": field.id,
            "origin": field.origin.description,
            "username": entry.username,
            "password": field.hasPassword ? password : "",
        ]
        let done = (try? await webView.callAsyncJavaScript(PasswordScript.fill, arguments: arguments, in: field.frame, contentWorld: PasswordScript.world)) as? Bool == true
        if done, !isPrivate { store.markUsed(entry.id, at: now()) }
        return done
    }

    // MARK: - 候補の画面

    private func render() {
        guard let current = menu, let tabID = current.field.tabID, let host = promptHost?(tabID), let webView = current.field.webView,
              webView === host.webView else { return }
        let view = menuView ?? PasswordMenuView()
        view.rows = current.entries.prefix(PasswordMenuView.maxRows).map { .init(title: $0.username.isEmpty ? String(localized: "（ユーザー名なし）") : $0.username, detail: $0.host) }
        view.selected = current.selected
        view.onChoose = { [weak self] in self?.choose($0) }
        view.onManage = { [weak self] in
            self?.hideMenu(notifyPage: true)
            self?.onManage?()
        }
        view.onDismiss = { [weak self] in self?.hideMenu(notifyPage: true) }
        menuView = view
        host.showPasswordMenu(view, fieldRect: current.field.rect)
    }

    /// 候補を閉じる。`notifyPage` ならページ側にも知らせる（キーの横取りをやめる）
    func hideMenu(notifyPage: Bool) {
        let closing = menu
        menu = nil
        if let view = menuView {
            view.onDismiss = nil
            view.removeFromSuperview()
        }
        menuView = nil
        guard notifyPage, let field = closing?.field, let webView = field.webView else { return }
        webView.callAsyncJavaScript(PasswordScript.menuClosed, arguments: [:], in: field.frame, in: PasswordScript.world, completionHandler: nil)
    }

    /// 一番上の枠でページが変わった・タブを閉じた
    func pageChanged(_ webView: WKWebView) {
        if menu?.field.webView === webView || menu?.field.webView == nil { hideMenu(notifyPage: false) }
    }

    /// タブの Web 表示を破棄した
    func webViewClosed(_ webView: WKWebView) {
        pageChanged(webView)
        recentUsername[ObjectIdentifier(webView)] = nil
    }

    // MARK: - 保存

    /// 尋ねている間に届いた、いちばん新しい送信（答えたら、これを保存・更新する）
    private struct Submission {
        var origin: PasswordOrigin
        var isMainFrame: Bool
        var main: PasswordOrigin?
        var username: String
        var password: String
        var profileID: UUID
    }

    private func decide(_ s: Submission) -> PasswordSaveDecision {
        PasswordSaveDecision.decide(
            frame: s.origin, isMainFrame: s.isMainFrame, main: s.main,
            username: s.username, password: s.password,
            existing: store.entries(profileID: s.profileID, origin: s.origin),
            neverSave: store.isNeverSave(profileID: s.profileID, origin: s.origin),
            sameAsStored: { [store] entry, given in store.isSame(entry.id, password: given) })
    }

    /// 利用者が保存・更新を選んだ：いちばん新しい送信の中身（同じユーザー名のもの）で、確認で示したのと同じことだけをする
    /// （打ち間違えたパスワードの確認を出している間に、正しいパスワードで送り直したら、正しい方を残す。保存済みと同じに
    /// 直したら何もしない。ページが送り直しで、確認と別の項目の更新や新しい保存にすり替えることはできない）
    private func keep(_ s: Submission, promised: PasswordSaveDecision) {
        switch (promised, decide(s)) {
        case (.save, .save):
            store.save(profileID: s.profileID, origin: s.origin, username: s.username, password: s.password, now: now())
        case (.update(let shown), .update(let id)) where shown == id:
            store.update(id, password: s.password)
        default:
            logger.notice("確認のあとの送信で判定が変わったので、保存も更新もしない")
        }
    }

    private func submitted(username: String, password: String, frame: WKFrameInfo, webView: WKWebView) async {
        guard !isPrivate, let origin = Self.origin(of: frame), let context = context?(webView), !password.isEmpty else { return }
        var username = username
        if username.isEmpty, let recent = recentUsername[ObjectIdentifier(webView)], recent.site == origin.site(),
           now().timeIntervalSince(recent.at) < 600 {
            username = recent.username
        }
        let submission = Submission(origin: origin, isMainFrame: frame.isMainFrame, main: webView.url.flatMap(PasswordOrigin.init(url:)),
                                    username: username, password: password, profileID: context.profileID)
        let decision = decide(submission)
        onDecision?(decision)
        // 1 つのタブで尋ねるのは 1 度に 1 つ。尋ねている間の送信は尋ねず、同じサイト・プロファイル・ユーザー名なら中身だけを新しくする
        // （保存済みと同じパスワードに直した送信も覚える。答えたときに keep が判定し直す）
        let key = ObjectIdentifier(webView)
        if let pending = pendingSavePrompts[key] {
            if pending.origin == origin, pending.profileID == submission.profileID, pending.username == submission.username {
                pendingSavePrompts[key] = submission
            }
            logger.notice("保存の確認を出しているので、続く送信は尋ねない")
            return
        }
        guard decision != .none, let tabID = context.tabID, let view = promptHost?(tabID) else { return }
        // 操作のないページが送信を作って、保存・更新（保存してあるパスワードの置き換え）を尋ねさせない
        guard let input = (webView as? VamosWebView)?.lastUserInput, Date().timeIntervalSince(input) <= Self.saveGestureWindow else {
            logger.notice("利用者の操作なしの送信なので、パスワードの保存を尋ねない")
            return
        }
        pendingSavePrompts[key] = submission
        defer { pendingSavePrompts[key] = nil }
        let account = username.isEmpty ? String(localized: "（ユーザー名なし）") : username
        switch decision {
        case .none:
            return
        case .save:
            let answer = await view.ask(.init(
                origin: origin.description,
                message: String(localized: "\(origin.host) のパスワードを保存しますか？\nユーザー名：\(account)\nパスワードはこの Mac のキーチェーンに保存します。"),
                buttons: [String(localized: "このサイトでは保存しない"), String(localized: "今回はしない"), String(localized: "保存する")],
                cancelIndex: 1,
                keepsAcrossNavigation: true
            ))
            switch answer.button {
            case 0: store.addNeverSave(profileID: submission.profileID, origin: origin)
            case 2: keep(pendingSavePrompts[key] ?? submission, promised: decision)
            default: break
            }
        case .update:
            let answer = await view.ask(.init(
                origin: origin.description,
                message: String(localized: "パスワードを更新しますか？\n\(origin.host)・ユーザー名：\(account)"),
                buttons: [String(localized: "今回はしない"), String(localized: "更新する")],
                cancelIndex: 0,
                keepsAcrossNavigation: true
            ))
            if answer.button == 1 { keep(pendingSavePrompts[key] ?? submission, promised: decision) }
        }
    }
}
