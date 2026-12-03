import CryptoKit
import Foundation
import LocalAuthentication
import Security
import Testing
import WebKit
@testable import Vamos

/// 外部のセキュリティ診断（レッドチーム）で見つかった弱点が、直ったままであることを確かめる。
/// 攻撃の手順は診断のときのまま、本物の WKWebView と本物のサービスで再現し、防げていることを確かめる
@MainActor
final class RedTeamPasswordTests {
    let service = TestKeychain.service("Vamos Passwords RedTeam ")

    deinit { PasswordStore.removeAllKeychainItems(service: service) }

    /// `vamostest://<ホスト>/<パス>` に決まった HTML を返す（別オリジンのページを本物の枠で作るため）
    final class Pages: NSObject, WKURLSchemeHandler {
        var html: [String: String] = [:]
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            let url = task.request.url!
            let body = Data((html["\(url.host() ?? "")\(url.path())"] ?? "").utf8)
            task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: body.count, textEncodingName: "utf-8"))
            task.didReceive(body)
            task.didFinish()
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    private func wait(_ timeout: Duration = .seconds(10), until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    // MARK: - 発見 1：別サブドメインの攻撃者ページへ、保存したパスワードが渡る

    /// 攻撃者は、利用者がパスワードを保存したサイト（blog.victim.com）と同じ登録可能ドメインの、別のサブドメイン
    /// （login.victim.com）を持っている（共有ホスティング、サブドメインの乗っ取りなど）。利用者がそこで候補を選ぶ。
    /// 直したあと：別のサブドメインへは、利用者がはっきり「入れる」を選ばない限り入れない。選んでも本人確認は毎回
    @Test func 別サブドメインへは確かめずに入れない() async throws {
        let profile = UUID()
        let store = PasswordStore(file: nil, service: service)
        let passwords = PasswordService(store: store)
        var scopes: [String?] = []
        passwords.authenticate = { _, scope in scopes.append(scope); return LAContext() }
        var confirmations = 0
        passwords.confirmOtherHost = { _, _ in confirmations += 1; return false }
        passwords.context = { _ in PasswordService.PageContext(tabID: nil, profileID: profile, displayed: true) }

        let victim = try #require(store.save(profileID: profile, origin: PasswordOrigin("vamostest://blog.victim.com")!,
                                             username: "tao", password: "victim-secret-123"))
        let pages = Pages()
        pages.html = ["login.victim.com/": "<form><input id=user type=text name=user><input id=pw type=password name=pw></form>"]
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(pages, forURLScheme: "vamostest")
        configuration.userContentController.addScriptMessageHandler(passwords, contentWorld: PasswordScript.world, name: PasswordScript.handlerName)
        configuration.userContentController.addUserScript(PasswordScript.userScript)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.load(URLRequest(url: URL(string: "vamostest://login.victim.com/")!))
        try await waiter.wait()
        _ = try await webView.callAsyncJavaScript("document.getElementById('pw').dispatchEvent(new FocusEvent('focusin', { bubbles: true }))", contentWorld: .page)
        #expect(await wait { passwords.lastField != nil })
        let field = try #require(passwords.lastField)

        // 利用者が「入れない」：入らず、本人確認も求めない
        #expect(await !passwords.fill(victim, into: field))
        #expect(confirmations == 1 && scopes.isEmpty)
        let empty = try await webView.callAsyncJavaScript("return document.getElementById('pw').value", contentWorld: .page) as? String
        #expect(empty == "")

        // 利用者がはっきり「入れる」を選んだときだけ入る。本人確認は 5 分の猶予を使わない（scope が nil）
        passwords.confirmOtherHost = { _, _ in confirmations += 1; return true }
        #expect(await passwords.fill(victim, into: field))
        #expect(scopes == [nil])
    }

    /// 聞き直さない 5 分は、同じオリジンへの入力に限る。別のオリジンや、scope のない確認（設定・別サブドメイン）では毎回聞く
    @Test func 本人確認の猶予はオリジンごと() async {
        let authenticator = PasswordAuthenticator()
        var asked = 0
        var clock = Date()
        authenticator.now = { clock }
        authenticator.evaluate = { _, _ in asked += 1; return true }
        _ = await authenticator.authenticate(reason: "", scope: "https://a.example")
        _ = await authenticator.authenticate(reason: "", scope: "https://a.example")
        #expect(asked == 1)
        _ = await authenticator.authenticate(reason: "", scope: "https://b.example")
        #expect(asked == 2)
        _ = await authenticator.authenticate(reason: "", scope: nil)
        _ = await authenticator.authenticate(reason: "", scope: nil)
        #expect(asked == 4)
        // 最後に聞いたのは b なので、a はもう一度聞く
        _ = await authenticator.authenticate(reason: "", scope: "https://a.example")
        #expect(asked == 5)
        clock += PasswordAuthenticator.grace + 1
        _ = await authenticator.authenticate(reason: "", scope: "https://a.example")
        #expect(asked == 6)
        // 断られたら覚えない
        authenticator.evaluate = { _, _ in asked += 1; return false }
        #expect(await authenticator.authenticate(reason: "", scope: "https://c.example") == nil)
    }

    // MARK: - 発見 2：キーチェーンからパスワードが平文で読める

    /// 直したあと：キーチェーンに置くのは暗号文だけ。本人確認なしに素の SecItemCopyMatching で読んでも、平文は出ない
    @Test func キーチェーンには暗号文だけを置く() throws {
        let store = PasswordStore(file: nil, service: service)
        let saved = try #require(store.save(profileID: UUID(), origin: PasswordOrigin("https://example.com")!,
                                            username: "tao", password: "no-userpresence-secret"))
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: saved.id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let raw = try #require(result as? Data)
        // 中身は手がかりと暗号文の包み（7.4）。パスワードの部分は暗号文
        #expect(KeychainEnvelope.unwrap(raw).hint != nil)
        #expect(PasswordSealer.isSealed(KeychainEnvelope.unwrap(raw).secret))
        #expect(raw.range(of: Data("no-userpresence-secret".utf8)) == nil)
        // 同じパスワードかは、復号せずに比べられる（保存を尋ねるかの判定で、本人確認を求めない）
        #expect(store.isSame(saved.id, password: "no-userpresence-secret") == true)
        #expect(store.isSame(saved.id, password: "other") == false)
    }

    /// Secure Enclave の鍵で閉じたものは、本人確認を通した LAContext がないと開けない（チップが守る）
    @Test(.enabled(if: SecureEnclave.isAvailable)) func Secure_Enclave_の鍵は本人確認なしでは開けない() throws {
        defer { PasswordSealer.removeKeys(service: service) }
        let sealer = PasswordSealer(service: service, mode: .secureEnclave)
        let sealed = try sealer.seal("enclave-secret")
        #expect(PasswordSealer.isSealed(sealed))
        #expect(throws: (any Error).self) { try sealer.open(sealed, context: nil) }
    }

    /// 以前の形式（平文）の項目は、読んだときに暗号文へ置き換わる
    @Test func 以前の平文の項目は読んだときに暗号化する() throws {
        let store = PasswordStore(file: nil, service: service)
        let entry = try #require(store.save(profileID: UUID(), origin: PasswordOrigin("https://example.com")!, username: "a", password: "x"))
        // 平文の項目に差し替える（暗号化する前の版で保存したもの）
        let match: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: entry.id.uuidString]
        #expect(SecItemUpdate(match as CFDictionary, [kSecValueData as String: Data("legacy-plain".utf8)] as CFDictionary) == errSecSuccess)
        #expect(store.password(of: entry.id) == "legacy-plain")
        var query = match
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        #expect(SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess)
        let raw = try #require(result as? Data)
        #expect(PasswordSealer.isSealed(KeychainEnvelope.unwrap(raw).secret))
        #expect(raw.range(of: Data("legacy-plain".utf8)) == nil)
        #expect(store.isSame(entry.id, password: "legacy-plain") == true)
    }
}
