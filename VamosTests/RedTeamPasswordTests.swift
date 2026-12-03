import Foundation
import Security
import Testing
import WebKit
@testable import Vamos

/// 外部のセキュリティ診断（レッドチーム）。保存した website パスワードを、攻撃者が制御するページへ
/// 引き出せるか／OS レベルで鍵がどこまで守られているかを、本物の WKWebView と本物のサービスで確かめる。
/// テストが「成功（PASS）」すれば、その弱点が存在することを示す。
@MainActor
final class RedTeamPasswordTests {
    let service = "Vamos Passwords RedTeam \(UUID().uuidString)"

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

    // MARK: - 発見 1：登録可能ドメイン単位の自動入力で、別サブドメインの攻撃者ページへパスワードが渡る

    /// 攻撃者の前提：利用者がパスワードを保存したサイト（例 `https://blog.victim.com`）と同じ登録可能ドメインの、
    /// 別のサブドメイン（例 `https://login.victim.com`）を攻撃者が制御している（共有ホスティング、利用者投稿の
    /// サブドメイン、サブドメイン乗っ取りなど）。利用者はその攻撃者ページを開き、候補からそのアカウントを選び、
    /// Touch ID を通す。
    ///
    /// 影響：Vamos の自動入力はオリジンではなく「同じサイト（登録可能ドメインが同じでスキームとポートが一致）」で
    /// 候補を出し・入れるため、`blog.victim.com` 用に保存したパスワードが攻撃者の `login.victim.com` のフォームに
    /// 入る。入った値はそのページの world の JavaScript がそのまま読めるので、攻撃者のサーバへ送れる。
    ///
    /// このテストが PASS すれば、保存したパスワードが攻撃者の制御するオリジンへ渡ることを示す。
    @Test func 別サブドメインの攻撃者ページに保存済みパスワードが入り_ページのJSが読める() async throws {
        let profile = UUID()
        let store = PasswordStore(file: nil, service: service)
        let passwords = PasswordService(store: store)
        var authentications = 0
        passwords.authenticate = { _ in authentications += 1; return true } // 本人確認は通ったことにする
        passwords.context = { _ in PasswordService.PageContext(tabID: nil, profileID: profile, displayed: true) }

        // 利用者は本物の銀行サイトのサブドメインでパスワードを保存している
        let victim = try #require(store.save(profileID: profile, origin: PasswordOrigin("vamostest://blog.victim.com")!,
                                             username: "tao", password: "victim-secret-123"))

        // 同じ登録可能ドメイン（victim.com）の別サブドメインを攻撃者が制御している
        let pages = Pages()
        pages.html = [
            "login.victim.com/": "<form><input id=user type=text name=user><input id=pw type=password name=pw></form>",
        ]
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(pages, forURLScheme: "vamostest")
        configuration.userContentController.addScriptMessageHandler(passwords, contentWorld: PasswordScript.world, name: PasswordScript.handlerName)
        configuration.userContentController.addUserScript(PasswordScript.userScript)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.load(URLRequest(url: URL(string: "vamostest://login.victim.com/")!))
        try await waiter.wait()

        // 攻撃者ページの world から見れば、保管庫のスクリプトも受け口も見えない（隔離は効いている）
        #expect(try await webView.callAsyncJavaScript("return typeof window.__vamosPasswords", contentWorld: .page) as? String == "undefined")

        // 利用者が攻撃者ページのパスワード欄にフォーカスを当てる
        try await webView.callAsyncJavaScript("document.getElementById('pw').dispatchEvent(new FocusEvent('focusin', { bubbles: true }))", contentWorld: .page)

        // ここが弱点：別サブドメイン（別オリジン）なのに、victim.com の保存済み候補が出る
        #expect(await wait { passwords.menu != nil }, "別サブドメインなのに候補が出ない（弱点なし）なら、この行で失敗する")
        let field = try #require(passwords.lastField)
        #expect(field.frame.isMainFrame)
        #expect(field.origin.description == "vamostest://login.victim.com")
        #expect(passwords.menu?.entries.map(\.id) == [victim.id], "攻撃者オリジンで victim の記録が候補に出ている")

        // 利用者が候補を選び、Touch ID を通したことにする → 攻撃者ページのフォームに入る
        #expect(await passwords.fill(victim, into: field), "別オリジンでも fill が成功している")
        #expect(authentications == 1)

        // 攻撃者ページの JavaScript が、入った平文のパスワードをそのまま読める
        let stolen = try await webView.callAsyncJavaScript("return document.getElementById('pw').value", contentWorld: .page) as? String
        #expect(stolen == "victim-secret-123", "攻撃者の world が被害者のパスワードを読めた：\(stolen ?? "nil")")
    }

    // MARK: - 発見 2：保存したパスワードのキーチェーン項目に SecAccessControl（本人確認）が付いていない

    /// パスキーの秘密鍵は Secure Enclave + `.userPresence`（OS が本人確認を強制）で守られるのに対し、
    /// website パスワードは `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` だけで保存され、SecAccessControl は付かない。
    /// つまり本人確認の壁はアプリのコード（PasswordService.authenticate）だけにあり、OS（キーチェーン）は
    /// 端末のロックが解けていれば LAContext なしで平文を返す。
    ///
    /// このテストは、保存直後に LAContext を一切使わず素の SecItemCopyMatching で平文を取り出せることを示す。
    /// （本エンゲージメントの脅威モデルではアプリへのコード実行は範囲外なので、これは「多層防御の欠如」＝強化提案。
    /// アプリのプロセスに入り込めた攻撃者、あるいはアプリの別経路のバグがあれば、本人確認を経ずに全パスワードを読める。）
    @Test func 保存したパスワードは本人確認なしでキーチェーンから平文で読める() throws {
        let store = PasswordStore(file: nil, service: service)
        let profile = UUID()
        let saved = try #require(store.save(profileID: profile, origin: PasswordOrigin("https://example.com")!,
                                            username: "tao", password: "no-userpresence-secret"))

        // LAContext も kSecUseAuthenticationContext も使わない素のクエリ
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: saved.id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        #expect(status == errSecSuccess, "本人確認なしの読み出しが成功した（OSS/status=\(status)）")
        let plaintext = (result as? Data).flatMap { String(data: $0, encoding: .utf8) }
        #expect(plaintext == "no-userpresence-secret", "OS レベルの本人確認なしで平文を取得できた")
    }
}
