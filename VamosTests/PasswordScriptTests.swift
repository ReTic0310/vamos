import Foundation
import Testing
import LocalAuthentication
import WebKit
@testable import Vamos

/// パスワードのページ側（PasswordScript）を本物の WKWebView で動かす（9.7）
@MainActor
final class PasswordScriptTests {
    /// アプリの代わりの受け口。隔離した世界にだけ置く
    final class Stub: NSObject, WKScriptMessageHandlerWithReply {
        var messages: [[String: Any]] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void) {
            messages.append(message.body as? [String: Any] ?? [:])
            replyHandler(nil, nil)
        }
        func of(_ type: String) -> [[String: Any]] { messages.filter { $0["type"] as? String == type } }
    }

    /// 期限つきで条件を待つ（決まった時間は待たない）
    private func wait(_ timeout: Duration = .seconds(10), until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private func page(_ html: String, stub: Stub) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addScriptMessageHandler(stub, contentWorld: PasswordScript.world, name: PasswordScript.handlerName)
        configuration.userContentController.addUserScript(PasswordScript.userScript)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/login"))
        try await waiter.wait()
        return webView
    }

    @discardableResult
    private func js(_ webView: WKWebView, _ body: String) async throws -> Any? {
        try await webView.callAsyncJavaScript(body, contentWorld: .page)
    }

    /// 欄にフォーカスを当てたことにする（ウィンドウのないビューでも確実に届くよう、focusin を送る）
    private func focus(_ webView: WKWebView, _ id: String) async throws {
        try await js(webView, "document.getElementById('\(id)').dispatchEvent(new FocusEvent('focusin', { bubbles: true }))")
    }

    static let loginHTML = """
        <form id="login" action="/done">
          <input id="user" type="email" name="email">
          <input id="pw" type="password" name="password">
          <button id="go">ログイン</button>
          <button id="eye" type="button"></button>
        </form>
        <form id="step"><input id="id" type="text" autocomplete="username"></form>
        <form id="search"><input id="q" type="text" name="q"></form>
        """

    @Test func ログインの欄とIDだけの欄を見つける() async throws {
        let stub = Stub()
        let webView = try await page(Self.loginHTML, stub: stub)
        // 検索の欄は対象外。最後の欄の知らせが届けば、その前の欄の分も届いている（順番どおりに届く）
        for id in ["q", "pw", "user", "id"] { try await focus(webView, id) }
        #expect(await wait { stub.of("focus").count >= 3 })
        let focus = stub.of("focus")
        #expect(focus.map { $0["kind"] as? String } == ["password", "username", "username"])
        #expect(focus.map { $0["hasPassword"] as? Bool } == [true, true, false])
        let rect = try #require(focus.first?["rect"] as? [String: Any])
        #expect(((rect["width"] as? NSNumber)?.doubleValue ?? 0) > 0)
        // 値は送らない
        #expect(focus.allSatisfy { $0["password"] == nil && $0["username"] == nil })
    }

    @Test func 送信は一度だけ送る() async throws {
        let stub = Stub()
        let webView = try await page(Self.loginHTML, stub: stub)
        try await js(webView, """
            document.getElementById('login').addEventListener('submit', (e) => e.preventDefault());
            document.getElementById('user').value = 'tao@example.com';
            document.getElementById('pw').value = 'p@ss';
            document.getElementById('pw').dispatchEvent(new Event('input', { bubbles: true }));
            """)
        // 目のボタン（type=button）は送信ではない
        try await js(webView, "document.getElementById('eye').click()")
        // Enter・送信ボタン・フォームの送信・欄が消える、をすべて起こす
        try await js(webView, """
            document.getElementById('pw').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
            document.getElementById('go').click();
            document.getElementById('login').requestSubmit();
            document.getElementById('login').remove();
            """)
        // 印：このあとの知らせが届けば、それより前の送信の知らせも届いている
        try await focus(webView, "id")
        #expect(await wait { !stub.of("focus").isEmpty })
        let submits = stub.of("submit")
        #expect(submits.count == 1)
        #expect(submits.first?["username"] as? String == "tao@example.com")
        #expect(submits.first?["password"] as? String == "p@ss")
        #expect(submits.first?["origin"] as? String == "https://example.com")
    }

    /// 画面を書き換えるログイン：値の入ったパスワード欄が消えたら送信とみなす（DOM の見張りは値が入ってから始める）
    @Test func 値の入ったパスワード欄が消えたら送信を送る() async throws {
        let stub = Stub()
        let webView = try await page(Self.loginHTML, stub: stub)
        // 値が入る前の書き換えでは何も送らない
        try await js(webView, "document.getElementById('search').remove()")
        try await js(webView, """
            document.getElementById('user').value = 'tao@example.com';
            document.getElementById('pw').value = 'p@ss';
            document.getElementById('pw').dispatchEvent(new Event('input', { bubbles: true }));
            """)
        try await js(webView, "document.getElementById('login').remove()")
        #expect(await wait { !stub.of("submit").isEmpty })
        #expect(stub.of("submit").count == 1)
        #expect(stub.of("submit").first?["password"] as? String == "p@ss")
    }

    @Test func IDだけの画面の送信はIDを送る() async throws {
        let stub = Stub()
        let webView = try await page(Self.loginHTML, stub: stub)
        try await js(webView, """
            document.getElementById('step').addEventListener('submit', (e) => e.preventDefault());
            document.getElementById('id').value = 'tao';
            document.getElementById('step').requestSubmit();
            """)
        #expect(await wait { !stub.of("username").isEmpty })
        #expect(stub.of("username").first?["username"] as? String == "tao")
        #expect(stub.of("submit").isEmpty)
    }

    @Test func 入れると値が入り_ページのイベントが届く() async throws {
        let stub = Stub()
        let webView = try await page(Self.loginHTML, stub: stub)
        try await js(webView, """
            window.__events = [];
            for (const id of ['user', 'pw']) {
              const el = document.getElementById(id);
              el.addEventListener('input', (e) => __events.push('input:' + id + ':' + e.target.value));
              el.addEventListener('change', () => __events.push('change:' + id));
            }
            """)
        try await focus(webView, "pw")
        #expect(await wait { !stub.of("focus").isEmpty })
        let field = try #require(stub.of("focus").first?["field"] as? NSNumber)
        func fill(origin: String) async throws -> Bool {
            try await webView.callAsyncJavaScript(PasswordScript.fill, arguments: ["field": field, "origin": origin, "username": "tao", "password": "s3cret"],
                                                  in: nil, contentWorld: PasswordScript.world) as? Bool ?? false
        }
        // オリジンが違えば入れない
        #expect(try await fill(origin: "https://evil.example") == false)
        #expect(try await js(webView, "return document.getElementById('pw').value") as? String == "")
        #expect(try await fill(origin: "https://example.com"))
        #expect(try await js(webView, "return document.getElementById('user').value") as? String == "tao")
        #expect(try await js(webView, "return document.getElementById('pw').value") as? String == "s3cret")
        let events = try await js(webView, "return __events") as? [String] ?? []
        #expect(events == ["input:user:tao", "change:user", "input:pw:s3cret", "change:pw"])
    }

    @Test func ページの世界からは関数も受け口も見えない() async throws {
        let stub = Stub()
        let webView = try await page(Self.loginHTML, stub: stub)
        #expect(try await js(webView, "return typeof window.__vamosPasswords") as? String == "undefined")
        let handler = try await js(webView, "return typeof (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vamosPassword)") as? String
        #expect(handler == "undefined")
        // ページが同じ名前のものを置いても、隔離した世界の関数は替わらない
        try await js(webView, "window.__vamosPasswords = { fill: () => 'hijacked' }")
        let inWorld = try await webView.callAsyncJavaScript("return typeof window.__vamosPasswords.frameRect", in: nil, contentWorld: PasswordScript.world) as? String
        #expect(inWorld == "function")
    }
}

/// アプリ側（PasswordService）を本物の WKWebView でつなぐ。別サイトの iframe を作るため、自前のスキームで 2 つのホストを出す
@MainActor
final class PasswordServiceTests {
    let service = TestKeychain.service("Vamos Passwords Test ")

    deinit { PasswordStore.removeAllKeychainItems(service: service) }

    /// `vamostest://<ホスト>/<パス>` に決まった HTML を返す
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

    @Test func 一番上の枠には入れ_別サイトの枠には候補も入力も出さない() async throws {
        let profile = UUID()
        let store = PasswordStore(file: nil, service: service)
        let passwords = PasswordService(store: store)
        var authentications = 0
        passwords.authenticate = { _, _ in authentications += 1; return LAContext() }
        passwords.context = { _ in PasswordService.PageContext(tabID: nil, profileID: profile, displayed: true) }
        let mainEntry = try #require(store.save(profileID: profile, origin: PasswordOrigin("vamostest://a.example")!, username: "tao", password: "main-pw"))
        let frameEntry = try #require(store.save(profileID: profile, origin: PasswordOrigin("vamostest://b.test")!, username: "evil", password: "frame-pw"))

        let pages = Pages()
        pages.html = [
            "a.example/": "<input id=user type=text><input id=pw type=password><iframe src='vamostest://b.test/frame'></iframe>",
            "b.test/frame": """
                <form><input id=u type=text><input id=p type=password></form>
                <script>addEventListener('message', () => document.getElementById('p').dispatchEvent(new FocusEvent('focusin', { bubbles: true })))</script>
                """,
            "c.example/": "<input id=user type=text><input id=pw type=password>",
        ]
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(pages, forURLScheme: "vamostest")
        configuration.userContentController.addScriptMessageHandler(passwords, contentWorld: PasswordScript.world, name: PasswordScript.handlerName)
        configuration.userContentController.addUserScript(PasswordScript.userScript)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.load(URLRequest(url: URL(string: "vamostest://a.example/")!))
        try await waiter.wait()

        // 読み込んだだけでは何も入れない
        #expect(try await webView.callAsyncJavaScript("return document.getElementById('pw').value", contentWorld: .page) as? String == "")
        // 一番上の枠：同じオリジンの候補だけが出て、選ぶと入る
        _ = try await webView.callAsyncJavaScript("document.getElementById('pw').dispatchEvent(new FocusEvent('focusin', { bubbles: true }))", contentWorld: .page)
        #expect(await wait { passwords.menu != nil })
        let main = try #require(passwords.lastField)
        #expect(main.frame.isMainFrame)
        #expect(passwords.menu?.entries.map(\.id) == [mainEntry.id])
        #expect(await passwords.fill(frameEntry, into: main) == false) // 別サイトの記録は入れない
        #expect(authentications == 0)
        #expect(await passwords.fill(mainEntry, into: main))
        #expect(authentications == 1)
        #expect(try await webView.callAsyncJavaScript("return document.getElementById('pw').value", contentWorld: .page) as? String == "main-pw")
        #expect(store.entry(mainEntry.id)?.lastUsedAt != nil)

        // 別サイトの iframe：候補を出さず、入れもしない
        passwords.hideMenu(notifyPage: false)
        // 一番上のページから iframe に頼み、iframe の中の欄にフォーカスを当てさせる
        _ = try await webView.callAsyncJavaScript("document.querySelector('iframe').contentWindow.postMessage('focus', '*')", contentWorld: .page)
        #expect(await wait { passwords.lastField.map { !$0.frame.isMainFrame } == true })
        let inFrame = try #require(passwords.lastField)
        let child = inFrame.frame
        #expect(inFrame.origin.description == "vamostest://b.test")
        #expect(passwords.suggestions(for: inFrame).isEmpty)
        #expect(passwords.menu == nil)
        #expect(await passwords.fill(frameEntry, into: inFrame) == false)
        #expect(try await webView.callAsyncJavaScript("return document.getElementById('p').value", in: child, contentWorld: .page) as? String == "")

        // 入れる前にページが移ったら入れない（記録した欄の枠は、もう別のオリジン）
        webView.load(URLRequest(url: URL(string: "vamostest://c.example/")!))
        #expect(await wait { webView.url?.host() == "c.example" && !webView.isLoading })
        #expect(await passwords.fill(mainEntry, into: main) == false)
        #expect(try await webView.callAsyncJavaScript("return document.getElementById('pw').value", contentWorld: .page) as? String == "")
    }

    /// 送信の知らせから、枠のオリジンで保存を尋ねるかを決める（ページが送ったオリジンは使わない）
    @Test func 送信から保存の判定まで() async throws {
        let profile = UUID()
        let store = PasswordStore(file: nil, service: service)
        let passwords = PasswordService(store: store)
        passwords.context = { _ in PasswordService.PageContext(tabID: nil, profileID: profile, displayed: true) }
        var decisions: [PasswordSaveDecision] = []
        passwords.onDecision = { decisions.append($0) }
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addScriptMessageHandler(passwords, contentWorld: PasswordScript.world, name: PasswordScript.handlerName)
        configuration.userContentController.addUserScript(PasswordScript.userScript)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(PasswordScriptTests.loginHTML, baseURL: URL(string: "https://example.com/login"))
        try await waiter.wait()
        func submit(_ password: String) async throws {
            _ = try await webView.callAsyncJavaScript("""
                document.getElementById('user').value = 'tao';
                document.getElementById('pw').value = pw;
                document.getElementById('pw').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
                """, arguments: ["pw": password], contentWorld: .page)
        }
        try await submit("one")
        #expect(await wait { decisions.count == 1 })
        #expect(decisions == [.save])
        let saved = try #require(store.save(profileID: profile, origin: PasswordOrigin("https://example.com")!, username: "tao", password: "one"))
        try await submit("two")
        #expect(await wait { decisions.count == 2 })
        #expect(decisions.last == .update(saved.id))
        store.update(saved.id, password: "three")
        try await submit("three")
        #expect(await wait { decisions.count == 3 })
        #expect(decisions.last == PasswordSaveDecision.none)
    }
    /// プライベートウィンドウ（9.17）：送信しても保存を尋ねない。同じ受け口をふだんに戻すと尋ねる（知らせ自体は届いている）
    @Test func プライベートでは保存を尋ねない() async throws {
        let profile = UUID()
        let store = PasswordStore(file: nil, service: service)
        let passwords = PasswordService(store: store)
        passwords.isPrivate = true
        passwords.context = { _ in PasswordService.PageContext(tabID: nil, profileID: profile, displayed: true) }
        var decisions: [PasswordSaveDecision] = []
        passwords.onDecision = { decisions.append($0) }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addScriptMessageHandler(passwords, contentWorld: PasswordScript.world, name: PasswordScript.handlerName)
        configuration.userContentController.addUserScript(PasswordScript.userScript)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(PasswordScriptTests.loginHTML, baseURL: URL(string: "https://example.com/login"))
        try await waiter.wait()
        func submit(_ password: String) async throws {
            _ = try await webView.callAsyncJavaScript("""
                document.getElementById('user').value = 'tao';
                document.getElementById('pw').value = pw;
                document.getElementById('pw').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
                """, arguments: ["pw": password], contentWorld: .page)
        }
        try await submit("private")
        // 届いた知らせを捌き終えるまでの間に、尋ねが出ないこと
        #expect(await !wait(.seconds(1)) { !decisions.isEmpty })
        passwords.isPrivate = false
        try await submit("normal")
        #expect(await wait { decisions.count >= 1 })
        #expect(decisions == [.save])
        #expect(store.entries.isEmpty)
    }
}
