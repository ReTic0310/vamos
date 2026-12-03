import AppKit
import CryptoKit
import LocalAuthentication
import WebKit
import os

/// アプリ内のパスキー認証器（F-07、9.6）。ページ側のスクリプトから `vamosPasskey` で依頼を受ける。
/// 守る規則は N-03：送り元は枠の情報から得る、一番上の枠の https だけ、表示中のタブだけ、1 タブに 1 件まで、
/// 利用者の確認と本人確認（Touch ID かパスワード）なしに鍵を作らない・署名しない
@MainActor
final class PasskeyService: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "vamosPasskey"

    let store: PasskeyStore
    private let browser: Browser
    /// 確認の画面を出す相手（表示中のタブの Web 表示）
    var promptHost: ((UUID) -> TabView?)?
    private var busy: Set<UUID> = []
    private let logger = Logger(subsystem: "Vamos", category: "Passkeys")

    init(browser: Browser, store: PasskeyStore) {
        self.browser = browser
        self.store = store
    }

    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                           replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
        MainActor.assumeIsolated {
            let frame = message.frameInfo
            let webView = message.webView as? VamosWebView
            let origin = frame.securityOrigin
            let body = message.body as? [String: Any]
            let request = PasskeyRequest(body)
            Task { @MainActor in
                let reply = await self.handle(request, isMainFrame: frame.isMainFrame, tabID: webView?.tabID,
                                              scheme: origin.protocol, host: origin.host, port: origin.port)
                replyHandler(reply, nil)
            }
        }
    }

    func handle(_ request: PasskeyRequest?, isMainFrame: Bool, tabID: UUID?, scheme: String, host: String, port: Int) async -> [String: Any] {
        // 一番上の枠の https（または localhost）だけ（N-03 (1)(2)）
        guard isMainFrame, let tabID, let origin = WebAuthn.origin(scheme: scheme, host: host, port: port) else {
            return PasskeyFailure.security.reply
        }
        // 表示中のタブだけ、1 タブに同時に 1 件まで（N-03 (5)(6)）
        guard browser.isDisplayed(tabID), !busy.contains(tabID), let view = promptHost?(tabID),
              let profileID = browser.state.profileID(ofTab: tabID), let request else {
            return PasskeyFailure.notAllowed.reply
        }
        busy.insert(tabID)
        defer { busy.remove(tabID) }
        switch request.kind {
        case .create: return await create(request, origin: origin, host: host, profileID: profileID, view: view)
        case .get: return await get(request, origin: origin, host: host, profileID: profileID, view: view)
        }
    }

    // MARK: 作成

    private func create(_ request: PasskeyRequest, origin: String, host: String, profileID: UUID, view: TabView) async -> [String: Any] {
        let rpID: String
        // 除外の一覧は、確認で同意を得てから調べる（下）
        switch PasskeyCeremony.validateCreate(request, host: host, existing: []) {
        case .failure(let failure): return failure.reply
        case .success(let value): rpID = value
        }
        let account = request.userName.isEmpty ? request.userDisplayName : request.userName
        let answer = await view.ask(.init(
            origin: origin,
            message: String(localized: "\(rpID) 用のパスキーを作成します。\nアカウント：\(account.isEmpty ? String(localized: "（名前なし）") : account)\n鍵はこの Mac に保存され、ほかの端末では使えません。"),
            buttons: [String(localized: "キャンセル"), String(localized: "作成")],
            cancelIndex: 0
        ))
        guard answer.button == 1 else { return PasskeyFailure.notAllowed.reply }
        // 同意のあとで、手持ちの資格情報が除外の一覧にあれば作らない（サイトはこの端末で登録済みと知る）
        if PasskeyCeremony.isExcluded(request, rpID: rpID, existing: store.records(profileID: profileID)) {
            return PasskeyFailure.invalidState.reply
        }
        let context = LAContext()
        guard await authenticate(context, reason: String(localized: "\(rpID) のパスキーを作成")) else { return PasskeyFailure.notAllowed.reply }

        var credentialID = Data(count: 16)
        _ = credentialID.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        do {
            let (storage, publicKey) = try PasskeyStore.makeKey(credentialID: credentialID, context: context, service: store.keychainService)
            let saved = store.add(PasskeyRecord(id: credentialID, profileID: profileID, rpID: rpID, userHandle: request.userID ?? Data(),
                                                userName: request.userName, userDisplayName: request.userDisplayName, createdAt: Date(),
                                                publicKey: publicKey.x963Representation, storage: storage))
            // 記録を書けなかった（ディスクが一杯など）：鍵を捨て、サイトには失敗を返す。成功を返すと、サイトに公開鍵だけが
            // 登録され、終了で鍵を失ってログインできなくなる
            guard saved else {
                PasskeyStore.discardKey(credentialID, storage: storage, service: store.keychainService)
                logger.error("パスキーの記録を書けないため、作成を取りやめた")
                _ = await view.ask(.init(
                    origin: origin,
                    message: String(localized: "パスキーを保存できなかったため、作成を取りやめました。\nディスクの空きを確かめてから、もう一度試してください。"),
                    buttons: [String(localized: "閉じる")],
                    cancelIndex: 0
                ))
                return PasskeyFailure.notAllowed.reply
            }
            return PasskeyCeremony.registrationReply(rpID: rpID, origin: origin, challenge: request.challenge, credentialID: credentialID, publicKey: publicKey)
        } catch {
            logger.error("パスキーを作れない：\(String(describing: error), privacy: .public)")
            return PasskeyFailure.notAllowed.reply
        }
    }

    // MARK: 認証

    private func get(_ request: PasskeyRequest, origin: String, host: String, profileID: UUID, view: TabView) async -> [String: Any] {
        let rpID: String
        let found: [PasskeyRecord]
        switch PasskeyCeremony.candidates(request, host: host, records: store.records(profileID: profileID)) {
        case .failure(.notAllowed):
            // 手持ちがないことを、すぐの失敗でページに悟らせない。利用者にも理由を伝える（9.6）
            _ = await view.ask(.init(
                origin: origin,
                message: String(localized: "\(request.rpID ?? host) で使える Vamos のパスキーはありません。\nほかの方法でログインしてください。"),
                buttons: [String(localized: "閉じる")],
                cancelIndex: 0
            ))
            return PasskeyFailure.notAllowed.reply
        case .failure(let failure): return failure.reply
        case .success(let value): (rpID, found) = value
        }
        // 複数あれば、確認の画面で選ばせる（ボタンは 4 件まで。新しい順）
        let choices = Array(found.sorted { $0.createdAt > $1.createdAt }.prefix(4))
        let names = choices.map { $0.userName.isEmpty ? ($0.userDisplayName.isEmpty ? String(localized: "（名前なし）") : $0.userDisplayName) : $0.userName }
        let answer = await view.ask(.init(
            origin: origin,
            message: choices.count == 1
                ? String(localized: "\(rpID) にパスキーでログインします。\nアカウント：\(names[0])")
                : String(localized: "\(rpID) にパスキーでログインします。\n使うアカウントを選んでください。"),
            buttons: [String(localized: "キャンセル")] + (choices.count == 1 ? [String(localized: "ログイン")] : names),
            cancelIndex: 0
        ))
        guard let button = answer.button, button >= 1, button <= choices.count else { return PasskeyFailure.notAllowed.reply }
        let record = choices[button - 1]
        let context = LAContext()
        guard await authenticate(context, reason: String(localized: "\(rpID) にログイン")) else { return PasskeyFailure.notAllowed.reply }
        let service = store.keychainService
        do {
            return try PasskeyCeremony.assertionReply(rpID: rpID, origin: origin, challenge: request.challenge, record: record) { data in
                try PasskeyStore.sign(data, with: record, context: context, service: service)
            }
        } catch {
            logger.error("署名できない：\(String(describing: error), privacy: .public)")
            return PasskeyFailure.notAllowed.reply
        }
    }

    /// Touch ID かパスワードでの本人確認
    private func authenticate(_ context: LAContext, reason: String) async -> Bool {
        context.localizedCancelTitle = String(localized: "キャンセル")
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }
}
