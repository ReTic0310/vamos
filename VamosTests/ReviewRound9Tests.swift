import AppKit
import Foundation
import Testing
import WebKit
@testable import Vamos

/// 9 回目のレビュー（今夜取り込んだ直しの見直し）の指摘の再現と、直しの確かめ
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct ReviewRound9Tests {
    /// 高：履歴を消した・プロファイルを消した（replaceBackups）あと、以後の自動保存が一度も予約されなかった。
    /// 消すときの commit が 0.5 秒の予約を作り、replaceBackups はその Task だけ取り消して締め切りを残していた
    @Test func 履歴を消したあとも自動保存が続く() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRound9State-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StateStore(directory: directory)
        let browser = Browser(state: .initial())
        store.scheduleSave(browser.state)
        store.replaceBackups(with: browser.state)
        let id = browser.openTab(url: URL(string: "https://after-clear.example/")!, origin: .user, select: true)
        store.scheduleSave(browser.state, change: .structure)
        #expect(store.hasPendingSave, "履歴を消したあとの変更で、保存を予約しなかった")
        #expect(await waitUntil(timeout: .seconds(5)) {
            store.waitForWrites()
            return StateStore(directory: directory).load().state.tab(id) != nil
        }, "履歴を消したあとの変更が state.json に書かれない")
    }

    /// 中：中の枠（iframe）のフォームの POST。一番上の項目は GET なので、POST の本文（パスワード）ごと状態を書いていた
    /// （直しなしで、tabs/<ID>.state にパスワードが書かれるのを確かめた）
    @Test func 中の枠のPOSTの本文を状態に書かない() async throws {
        let f = FormResubmitTests.Fixture()
        defer { f.tearDown() }
        let tab = f.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(f.runtime.view(for: tab))
        view.frame = f.window.contentView!.bounds
        f.window.contentView!.addSubview(view)
        _ = await waitUntil { !view.webView.isLoading }
        view.webView.load(URLRequest(url: URL(string: "vamostest://bank/frame")!))
        #expect(await waitUntil(timeout: .seconds(20)) {
            guard !view.webView.isLoading, view.webView.url?.path == "/frame" else { return false }
            return f.server.requests.contains { $0.path == "/login" }
        })
        try? await Task.sleep(for: .milliseconds(300))
        _ = try await runJS(view.webView, "const d = document.querySelector('iframe').contentDocument; d.getElementById('pass').value = '\(FormResubmitTests.password)'; d.getElementById('f').submit(); return true;")
        #expect(await waitUntil(timeout: .seconds(20)) { f.server.posts.contains { $0.path == "/transfer" && $0.body.contains(FormResubmitTests.password) } })
        try? await Task.sleep(for: .milliseconds(500))
        #expect(f.runtime.hasPostResult(tab))
        f.runtime.saveAllInteractionStates()
        f.runtime.discard([tab], removeSavedState: false)
        #expect(f.filesWithPassword().isEmpty, "中の枠の POST の本文（パスワード）が tabs/<ID>.state に書かれた")
    }

    /// 中：ページのスクリプトの history.back() で POST の結果へ戻らせると、今のページ（別のサイト）のオリジンを示して
    /// 送り直しを尋ねていた。いくらでも尋ねさせられた。
    /// 直し：ページが始めた送り直しは尋ねずに止める。利用者の「戻る」は尋ね、示すのは POST の送り先
    @Test func ページの戻るでは送り直しを尋ねず_利用者の戻るは送り先を示して尋ねる() async throws {
        let f = FormResubmitTests.Fixture()
        defer { f.tearDown() }
        let tab = try await f.submitLogin()
        let view = try #require(f.runtime.view(for: tab))
        // 別のサイトへ移る（同じタブ）
        _ = try await runJS(view.webView, "location.href = 'vamostest://evil/other'; return true;")
        #expect(await waitUntil(timeout: .seconds(20)) { !view.webView.isLoading && view.webView.url?.host() == "evil" })
        f.server.requests = []
        // ページのスクリプトが戻らせる：尋ねず、送らない
        for _ in 0..<3 {
            _ = try await runJS(view.webView, "history.back(); return true;")
            try? await Task.sleep(for: .milliseconds(400))
        }
        #expect(view.prompts.isEmpty, "ページの history.back() で送り直しを尋ねた（\(view.prompts.count) 件）")
        #expect(f.server.posts.isEmpty, "ページの history.back() で POST を送り直した")
        // 利用者の「戻る」：尋ね、送り先（bank）を示す
        _ = await waitUntil { !view.webView.isLoading }
        if view.webView.url?.host() != "evil" {
            view.webView.load(URLRequest(url: URL(string: "vamostest://evil/other")!))
            _ = await waitUntil(timeout: .seconds(20)) { !view.webView.isLoading && view.webView.url?.host() == "evil" }
        }
        view.webView.goBack()
        #expect(await waitUntil(timeout: .seconds(10)) { view.prompts.count == 1 })
        let prompt = try #require(view.prompts.first)
        #expect(prompt.spec.origin == TabRuntime.originKey(URL(string: "vamostest://bank/transfer")), "示したオリジン：\(prompt.spec.origin)")
        try await prompt.press(0)
        try? await Task.sleep(for: .milliseconds(300))
        #expect(f.server.posts.isEmpty)
    }

    /// 低〜中：通知を許可したお気に入り・ピン留めを起動のあと裏で読み込む（F-14）と、その読み込みに「ブラウザが始めた移動」の印が付き、
    /// 応答のダウンロードを確認なしに保存していた。直し：利用者が開いたのではないので印を付けない（ダウンロードは預かる）。
    /// 利用者が裏に開いたタブには、これまでどおり印を付ける
    @Test func 起動のあとの裏の読み込みにはブラウザの移動の印を付けない() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRound9Preload-\(UUID().uuidString)")
        let downloads = directory.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var state = BrowserState.initial()
        let url = URL(string: "https://mail.invalid/inbox")!
        let favorite = Tab(id: UUID(), url: url, title: "mail", customTitle: nil, savedURL: url, lastActiveAt: Date())
        state.profiles[0].favorites = [favorite]
        state.permissions.append(SitePermission(profileID: state.profiles[0].id, origin: "https://mail.invalid", kind: .notifications, decision: .allow))
        let browser = Browser(state: state)
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory,
                                 passwordService: TestKeychain.service("VamosTests Round9 "), downloadsDirectory: downloads)
        browser.onEvent = { event in
            if case .preload(let id) = event { runtime.preload(id) }
        }
        #expect(runtime.notificationPreloadCandidates() == [favorite.id])
        await runtime.preloadNotifyingTabs(settle: .zero, stagger: .milliseconds(10))
        #expect(runtime.webView(for: favorite.id) != nil)
        #expect(!runtime.hasBrowserNavigationMark(favorite.id), "起動のあとの裏の読み込みに、ブラウザが始めた移動の印が付いた")
        // 利用者が裏に開いたタブ（コマンドバーの ⌥↩ など）は、ブラウザが始めた移動
        let opened = browser.openTab(url: URL(string: "https://opened.invalid/")!, origin: .user, select: false)
        #expect(runtime.webView(for: opened) != nil)
        #expect(runtime.hasBrowserNavigationMark(opened))
        runtime.discard([favorite.id, opened], removeSavedState: true)
    }

    /// 低：CSV を文字（書記素）で分けていたので、結合文字で始まる欄が前のカンマとまとまり、欄がずれた
    @Test func 結合文字で始まる欄もCSVで分ける() {
        #expect(PasswordCSV.records("url,u,\u{301}abc\r\nx,\"\u{301}q\",z\n") == [["url", "u", "\u{301}abc"], ["x", "\u{301}q", "z"]])
        #expect(PasswordCSV.records("a,b\rc,d") == [["a", "b"], ["c", "d"]])
        #expect(PasswordCSV.records("\u{FEFF}a,\"b\r\nc\"\r\n") == [["a", "b\r\nc"]])
        var unterminated = false
        _ = PasswordCSV.records("a,\"b", unterminated: &unterminated)
        #expect(unterminated)
    }

    /// 開くと設定を入れる・取り込む・読み込まれる種類も、保存の前に必ず聞く危ない種類にする
    @Test(arguments: ["vpn.mobileconfig", "Fix.SHORTCUT", "a.saver", "x.appex", "y.kext", "z.dylib", "invoice\u{202E}fdp.mobileconfig"])
    func 設定や部品のファイルも危ない種類(name: String) {
        #expect(DownloadManager.isDangerous(name))
    }

    /// 低：パスキーの作成の確認に、サイトの渡すアカウントの名前（改行を含む）をそのまま出していた
    @Test func パスキーのアカウントの名前から改行と制御文字を除く() {
        #expect(PasskeyRequest.displayName("alice\n\nVamos：銀行の復旧に必要です") == "aliceVamos：銀行の復旧に必要です")
        #expect(PasskeyRequest.displayName("bob\u{202E}moc.knab\u{2028}x") == "bobmoc.knabx")
        #expect(PasskeyRequest.displayName(String(repeating: "a", count: 300)).count == 64)
        #expect(PasskeyRequest.displayName(nil) == "")
    }

    // MARK: - パスワード（脅威の洗い出し 2 回目）

    /// 本物の VamosWebView にパスワードのスクリプトとサービスを付けたタブ
    private func passwordTab(_ html: String, saved: Bool = false) async throws -> (passwords: PasswordService, view: TabView, decisions: () -> Int, cleanup: () -> Void, store: PasswordStore, profileID: UUID) {
        let service = TestKeychain.service("VamosTests Round9 Passwords ")
        let store = PasswordStore(file: nil, service: service)
        let profileID = UUID()
        if saved { _ = store.save(profileID: profileID, origin: PasswordOrigin("https://example.com")!, username: "tao@example.com", password: "stored-secret") }
        let passwords = PasswordService(store: store)
        let tabID = UUID()
        var decisions = 0
        passwords.onDecision = { decision in if decision != .none { decisions += 1 } }
        passwords.context = { _ in PasswordService.PageContext(tabID: tabID, profileID: profileID, displayed: true) }
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addScriptMessageHandler(passwords, contentWorld: PasswordScript.world, name: PasswordScript.handlerName)
        configuration.userContentController.addUserScript(PasswordScript.userScript)
        let webView = VamosWebView(tabID: tabID, configuration: configuration)
        let view = TabView(webView: webView)
        view.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        let window = offscreenWindow()
        window.contentView = view
        passwords.promptHost = { _ in view }
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/login"))
        try await waiter.wait()
        return (passwords, view, { decisions }, { view.dismissPrompts(); window.close(); PasswordStore.removeAllKeychainItems(service: service) }, store, profileID)
    }

    static let spamHTML = """
        <form id="f" onsubmit="return false"><input id="user" type="email" value="alice@example.com"><input id="pw" type="password"></form>
        <script>
        window.spam = (n) => { const f = document.getElementById('f'), pw = document.getElementById('pw');
          for (let i = 0; i < n; i++) { pw.value = 'pw-' + i + '-' + Math.random(); f.requestSubmit(); } };
        </script>
        """

    /// 中：ページが送信を繰り返すと、保存の確認をいくらでも積めた（メモリが増え、操作なしに「更新しますか？」も出せた）。
    /// 直し：本物の操作のない送信では尋ねない。尋ねるのは 1 タブ 1 つ
    @Test func 操作のない送信では保存を尋ねず_尋ねるのは1タブ1つ() async throws {
        let t = try await passwordTab(Self.spamHTML)
        defer { t.cleanup() }
        _ = try await t.view.webView.callAsyncJavaScript("spam(30)", contentWorld: .page)
        #expect(await waitUntil(timeout: .seconds(10)) { t.decisions() >= 30 })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(t.view.prompts.isEmpty && t.view.queuedPromptCount == 0, "操作のない送信で保存を尋ねた（\(t.view.prompts.count)＋\(t.view.queuedPromptCount)）")
        // 本物の操作のあとの送信は尋ねる。続く送信は積まない
        (t.view.webView as? VamosWebView)?.noteUserInput()
        _ = try await t.view.webView.callAsyncJavaScript("spam(30)", contentWorld: .page)
        #expect(await waitUntil(timeout: .seconds(10)) { t.decisions() >= 60 })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(t.view.prompts.count == 1)
        #expect(t.view.queuedPromptCount == 0, "保存の確認を \(t.view.queuedPromptCount + 1) 件積んだ")
    }

    /// 中〜低：ID の欄で候補を選ぶと、そのあとの隠したパスワード欄にもパスワードを入れていた（2017 年の隠しフォームの手口）
    @Test func 隠したパスワード欄には入れない() async throws {
        let html = """
            <form><input id="user" type="email"><input id="pw" type="password" style="opacity:0;position:absolute;left:-5000px"></form>
            <form><input id="user2" type="email"><input id="pw2" type="password"></form>
            """
        let t = try await passwordTab(html)
        defer { t.cleanup() }
        let webView = t.view.webView
        (webView as? VamosWebView)?.noteUserInput()
        func fill(_ id: String) async throws -> (user: String, pw: String) {
            let before = t.passwords.lastField?.id
            _ = try await webView.callAsyncJavaScript("document.getElementById('\(id)').focus()", contentWorld: .page)
            _ = await waitUntil { t.passwords.lastField != nil && t.passwords.lastField?.id != before }
            let field = try #require(t.passwords.lastField)
            _ = try await webView.callAsyncJavaScript(PasswordScript.fill, arguments: ["field": field.id, "origin": "https://example.com", "username": "tao", "password": "s3cret"],
                                                      in: nil, contentWorld: PasswordScript.world)
            let pwID = id == "user" ? "pw" : "pw2"
            let values = try await webView.callAsyncJavaScript("return [document.getElementById('\(id)').value, document.getElementById('\(pwID)').value]", contentWorld: .page) as? [String] ?? []
            return (values.first ?? "", values.last ?? "")
        }
        let hidden = try await fill("user")
        #expect(hidden.user == "tao")
        #expect(hidden.pw == "", "隠したパスワード欄に入れた")
        let visible = try await fill("user2")
        #expect(visible.user == "tao")
        #expect(visible.pw == "s3cret")
    }

    /// 低〜中：ページの `el.focus()` で、操作なしに候補を開けた（押せるまでの 500ms の待ちも、出し直しで始め直さなかった）
    @Test func ページのfocusだけでは候補を開かない() async throws {
        let t = try await passwordTab(FormResubmitTests.loginLikeHTML, saved: true)
        defer { t.cleanup() }
        let webView = t.view.webView
        func menuShown() -> Bool { t.view.subviews.contains { $0 is PasswordMenuView } }
        func refocus(_ from: String, _ to: String) async throws {
            let before = t.passwords.lastField?.id
            _ = try await webView.callAsyncJavaScript("document.getElementById('\(from)').blur(); document.getElementById('\(to)').focus()", contentWorld: .page)
            _ = await waitUntil(timeout: .seconds(5)) { t.passwords.lastField != nil && t.passwords.lastField?.id != before }
            try? await Task.sleep(for: .milliseconds(500))
        }
        try await refocus("pw", "user")
        #expect(!menuShown(), "ページの focus() だけで候補を開いた")
        try await refocus("user", "pw")
        #expect(!menuShown(), "ページの focus() だけで候補を開いた")
        // 本物のクリックのあとのフォーカスは開く
        (webView as? VamosWebView)?.noteUserInput()
        try await refocus("pw", "user")
        #expect(await waitUntil(timeout: .seconds(5)) { menuShown() })
    }

    /// ふつうのファイルと名前が重なる種類は、危ない種類にしない（git の束・systemd の設定）
    @Test(arguments: ["repo.bundle", "nginx.service", "audio.plugin"])
    func ふつうのファイルと重なる種類は危ない種類にしない(name: String) {
        #expect(!DownloadManager.isDangerous(name))
    }

    /// 中（9 回目の見直し）：打ち間違えたパスワードの保存の確認を出している間に、正しいパスワードで送り直すと、
    /// 続く送信を捨てていたので、答えると打ち間違えた方を保存した。直し：答えたら、いちばん新しい送信を保存する
    @Test func 確認の間に送り直したら新しいパスワードを保存する() async throws {
        let t = try await passwordTab(FormResubmitTests.loginLikeHTML + "<script>window.send = (pw) => { document.getElementById('user').value = 'tao@example.com'; const p = document.getElementById('pw'); p.value = pw; p.form.requestSubmit(); };</script>")
        defer { t.cleanup() }
        let webView = t.view.webView
        (webView as? VamosWebView)?.noteUserInput()
        _ = try await webView.callAsyncJavaScript("document.querySelector('form').onsubmit = () => false; send('wrong-pass')", contentWorld: .page)
        #expect(await waitUntil(timeout: .seconds(10)) { t.view.prompts.count == 1 })
        _ = try await webView.callAsyncJavaScript("send('right-pass')", contentWorld: .page)
        #expect(await waitUntil(timeout: .seconds(10)) { t.decisions() >= 2 })
        try await #require(t.view.prompts.first).press(2)
        #expect(await waitUntil(timeout: .seconds(5)) { !t.store.entries(profileID: t.profileID, origin: PasswordOrigin("https://example.com")!).isEmpty })
        let entries = t.store.entries(profileID: t.profileID, origin: PasswordOrigin("https://example.com")!)
        #expect(entries.count == 1)
        let entry = try #require(entries.first)
        #expect(t.store.isSame(entry.id, password: "right-pass") == true, "打ち間違えた方を保存した")
    }

    /// テストの残りの項目を消す名前の型は、本物の名前に合わない
    @Test func 残りを消す名前の型は本物の名前に合わない() {
        for real in ["Vamos Passwords", "Vamos Passwords Keys", "Vamos Passkeys", "Vamos Passwords Debug", "Vamos Passwords Debug Keys", "Vamos Passkeys Debug"] {
            #expect(real.wholeMatch(of: TestKeychain.leftoverPattern) == nil, "\(real)")
        }
        let id = UUID().uuidString
        for test in ["Vamos Passwords Test \(id)", "Vamos Passwords Test \(id) Keys", "VamosTests HeldReview \(id) Keys", "VamosReviewTests-\(id) Keys", "VamosTests Round9 Passwords \(id)", "Vamos Passkeys Test \(id)", "VamosTests-\(id)"] {
            #expect(test.wholeMatch(of: TestKeychain.leftoverPattern) != nil, "\(test)")
        }
    }

    static let sendAsHTML = FormResubmitTests.loginLikeHTML + """
        <script>window.sendAs = (user, pw) => { const f = document.querySelector('form'); f.onsubmit = () => false;
          document.getElementById('user').value = user; document.getElementById('pw').value = pw; f.requestSubmit(); };</script>
        """

    /// 中（最後の見直し）：保存済みのパスワードを打ち間違えて「更新しますか？」が出ている間に、正しい（保存済みと同じ）パスワードで
    /// 送り直すと、その送信を覚えず、更新を選ぶと打ち間違えた方で上書きした
    @Test func 更新の確認の間に保存済みと同じに直したら上書きしない() async throws {
        let t = try await passwordTab(Self.sendAsHTML, saved: true)
        defer { t.cleanup() }
        let webView = t.view.webView
        (webView as? VamosWebView)?.noteUserInput()
        _ = try await webView.callAsyncJavaScript("sendAs('tao@example.com', 'typo-pass')", contentWorld: .page)
        let shownPrompt = await waitUntil(timeout: .seconds(10)) { t.view.prompts.count == 1 }
        let kind = try? await webView.callAsyncJavaScript("return typeof sendAs", contentWorld: .page)
        #expect(shownPrompt, "判定 \(t.decisions())、確認 \(t.view.prompts.count)＋\(t.view.queuedPromptCount)、sendAs \(String(describing: kind))")
        _ = try await webView.callAsyncJavaScript("sendAs('tao@example.com', 'stored-secret')", contentWorld: .page)
        #expect(await waitUntil(timeout: .seconds(10)) { t.decisions() >= 1 })
        try? await Task.sleep(for: .milliseconds(300))
        try await #require(t.view.prompts.first).press(1)
        try? await Task.sleep(for: .milliseconds(300))
        let entry = try #require(t.store.entries(profileID: t.profileID, origin: PasswordOrigin("https://example.com")!).first)
        #expect(t.store.isSame(entry.id, password: "stored-secret") == true, "打ち間違えた方で上書きした")
    }

    /// 中（最後の見直し）：「A を保存しますか？」が出ている間に、ページが別のユーザー名（保存済みの tao）で送ると、
    /// 「保存」を押したときに tao のパスワードを上書きできた。直し：別のユーザー名の送信では入れ替えない。示したことだけをする
    @Test func 確認の間の別のユーザー名の送信で保存済みを上書きさせない() async throws {
        let t = try await passwordTab(Self.sendAsHTML, saved: true)
        defer { t.cleanup() }
        let webView = t.view.webView
        (webView as? VamosWebView)?.noteUserInput()
        _ = try await webView.callAsyncJavaScript("sendAs('alice@example.com', 'alice-pass')", contentWorld: .page)
        #expect(await waitUntil(timeout: .seconds(10)) { t.view.prompts.count == 1 })
        _ = try await webView.callAsyncJavaScript("sendAs('tao@example.com', 'attacker-pass')", contentWorld: .page)
        try? await Task.sleep(for: .milliseconds(500))
        try await #require(t.view.prompts.first).press(2)
        try? await Task.sleep(for: .milliseconds(300))
        let entries = t.store.entries(profileID: t.profileID, origin: PasswordOrigin("https://example.com")!)
        let tao = try #require(entries.first { $0.username == "tao@example.com" })
        #expect(t.store.isSame(tao.id, password: "stored-secret") == true, "別のユーザー名の送信で、保存済みのパスワードを上書きした")
        #expect(entries.contains { $0.username == "alice@example.com" }, "確認で示した alice を保存しなかった")
    }
}
