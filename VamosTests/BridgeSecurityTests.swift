import Foundation
import Testing
import UserNotifications
import WebKit
@testable import Vamos

/// ページからアプリへの橋渡しの規則（6.6、N-03、N-07）。ページから届く内容はすべて攻撃者が作れるものとして試す。
/// 確認の画面は答えずに取り下げるので、Touch ID の画面や鍵の作成には進まない

/// 表示中のタブと裏のタブ。どちらにも Web 表示を作っておき、「表示がないから断った」にならないようにする
@MainActor
private struct Tabs {
    let browser = Browser(state: .initial())
    let shown: UUID
    let background: UUID
    var views: [UUID: TabView] = [:]
    /// 確認の画面は窓に入ってから押せるようになる（N-07 の待ち時間）。表示しない窓に置く
    let window = offscreenWindow()

    init() {
        shown = browser.openTab(url: URL(string: "https://example.com/")!, origin: .user, select: true)
        background = browser.openTab(url: URL(string: "https://example.com/")!, origin: .user, select: false)
        for id in [shown, background] {
            views[id] = TabView(webView: VamosWebView(tabID: id, configuration: WKWebViewConfiguration()))
        }
        window.contentView = views[shown]
    }
}

// MARK: - パスキー（9.6、N-03）

@MainActor @Suite(.timeLimit(.minutes(1)))
struct PasskeyBridgeTests {
    private func createBody(rpID: String? = nil) -> [String: Any] {
        var publicKey: [String: Any] = [
            "challenge": Base64URL.encode(Data(repeating: 9, count: 32)),
            "user": ["id": Base64URL.encode(Data([1, 2, 3])), "name": "tao@example.com", "displayName": "Tao"],
            "pubKeyCredParams": [["type": "public-key", "alg": -7]],
        ]
        if let rpID { publicKey["rp"] = ["id": rpID, "name": "Example"] }
        return ["type": "create", "publicKey": publicKey]
    }

    private func make() -> (Tabs, PasskeyService) {
        let tabs = Tabs()
        let service = PasskeyService(browser: tabs.browser, store: PasskeyStore(file: nil, keychainService: TestKeychain.service("VamosTests-")))
        let views = tabs.views
        service.promptHost = { views[$0] }
        return (tabs, service)
    }

    private static func error(_ reply: [String: Any]) -> String? { reply["error"] as? String }
    private func error(_ reply: [String: Any]) -> String? { Self.error(reply) }

    /// 確認の画面まで進むこと（取り下げて、ページには NotAllowedError が返る）。出た確認の画面を返す
    private func reachesPrompt(_ service: PasskeyService, _ view: TabView, body: [String: Any], tabID: UUID,
                               scheme: String = "https", host: String = "example.com", port: Int = 0) async throws -> PromptView.Spec {
        let task = Task { Self.error(await service.handle(PasskeyRequest(body), isMainFrame: true, tabID: tabID, scheme: scheme, host: host, port: port)) }
        #expect(await waitUntil { view.prompts.count == 1 })
        let spec = try #require(view.prompts.first?.spec)
        view.dismissPrompts()
        #expect(await task.value == "NotAllowedError")
        return spec
    }

    @Test func iframeからの依頼は断る() async {
        let (tabs, service) = make()
        let reply = await service.handle(PasskeyRequest(createBody()), isMainFrame: false, tabID: tabs.shown, scheme: "https", host: "example.com", port: 0)
        #expect(error(reply) == "SecurityError")
        #expect(tabs.views[tabs.shown]!.prompts.isEmpty)
    }

    @Test func httpsとlocalhost以外からの依頼は断る() async throws {
        let (tabs, service) = make()
        let view = tabs.views[tabs.shown]!
        for (scheme, host) in [("http", "example.com"), ("file", ""), ("data", ""), ("http", "localhost.evil.com"), ("ftp", "example.com")] {
            let reply = await service.handle(PasskeyRequest(createBody()), isMainFrame: true, tabID: tabs.shown, scheme: scheme, host: host, port: 0)
            #expect(error(reply) == "SecurityError", "\(scheme)://\(host)")
        }
        #expect(view.prompts.isEmpty)
        // localhost は http でも受け付ける（確認の画面まで進む）
        let spec = try await reachesPrompt(service, view, body: createBody(), tabID: tabs.shown, scheme: "http", host: "localhost", port: 3000)
        #expect(spec.origin == "http://localhost:3000")
    }

    @Test func 表示中でないタブと知らないタブからの依頼は断る() async {
        let (tabs, service) = make()
        let reply = await service.handle(PasskeyRequest(createBody()), isMainFrame: true, tabID: tabs.background, scheme: "https", host: "example.com", port: 0)
        #expect(error(reply) == "NotAllowedError")
        #expect(tabs.views.values.allSatisfy { $0.prompts.isEmpty })
        let unknown = await service.handle(PasskeyRequest(createBody()), isMainFrame: true, tabID: UUID(), scheme: "https", host: "example.com", port: 0)
        #expect(error(unknown) != nil)
        let none = await service.handle(PasskeyRequest(createBody()), isMainFrame: true, tabID: nil, scheme: "https", host: "example.com", port: 0)
        #expect(error(none) == "SecurityError")
    }

    @Test func 壊れた依頼は確認を出さずに断る() async {
        let (tabs, service) = make()
        let reply = await service.handle(PasskeyRequest(["type": "create"]), isMainFrame: true, tabID: tabs.shown, scheme: "https", host: "example.com", port: 0)
        #expect(error(reply) == "NotAllowedError")
        #expect(tabs.views[tabs.shown]!.prompts.isEmpty)
    }

    /// 1 つのタブで同時に受け付けるのは 1 件まで。終われば次を受け付ける
    @Test func 同時に受け付ける依頼は1件まで() async throws {
        let (tabs, service) = make()
        let view = tabs.views[tabs.shown]!
        let first = Task { Self.error(await service.handle(PasskeyRequest(createBody()), isMainFrame: true, tabID: tabs.shown, scheme: "https", host: "example.com", port: 0)) }
        #expect(await waitUntil { view.prompts.count == 1 })
        // 1 件目が確認を待っているあいだの 2 件目は、確認を重ねずにすぐ断る
        for _ in 0..<3 {
            let second = await service.handle(PasskeyRequest(createBody()), isMainFrame: true, tabID: tabs.shown, scheme: "https", host: "example.com", port: 0)
            #expect(error(second) == "NotAllowedError")
        }
        #expect(view.prompts.count == 1)
        view.dismissPrompts()
        #expect(await first.value == "NotAllowedError")
        // 終わったら、また受け付ける
        _ = try await reachesPrompt(service, view, body: createBody(), tabID: tabs.shown)
    }

    /// rpID はページのホスト名と同じかその親で、公開サフィックスそのものではないこと
    @Test func rpIDは登録できるドメインの親だけ() async throws {
        let (tabs, service) = make()
        let view = tabs.views[tabs.shown]!
        let cases: [(rpID: String, host: String)] = [
            ("evil.com", "example.com"), ("com", "example.com"), ("co.jp", "example.co.jp"), ("ample.com", "example.com"),
            ("login.example.com", "example.com"), ("example.com.evil.com", "example.com"), ("other.example.com", "login.example.com"),
        ]
        for (rpID, host) in cases {
            let reply = await service.handle(PasskeyRequest(createBody(rpID: rpID)), isMainFrame: true, tabID: tabs.shown, scheme: "https", host: host, port: 0)
            #expect(error(reply) == "SecurityError", "\(rpID) on \(host)")
            let get: [String: Any] = ["type": "get", "publicKey": ["challenge": "AQID", "rpId": rpID]]
            let getReply = await service.handle(PasskeyRequest(get), isMainFrame: true, tabID: tabs.shown, scheme: "https", host: host, port: 0)
            #expect(error(getReply) == "SecurityError", "get \(rpID) on \(host)")
        }
        #expect(view.prompts.isEmpty)
        // 親のドメインは使える。確認の画面には rpID とページのオリジンを示す
        let spec = try await reachesPrompt(service, view, body: createBody(rpID: "example.co.jp"), tabID: tabs.shown, host: "login.example.co.jp")
        #expect(spec.origin == "https://login.example.co.jp")
        #expect(spec.message.contains("example.co.jp 用のパスキー"))
    }

    /// 本物の WKWebView から：送り元は WebKit の枠の情報で決まり、iframe から呼んでも一番上の枠のふりはできない
    @Test func 本物のページのiframeからは断る() async throws {
        let tabs = Tabs()
        let service = PasskeyService(browser: tabs.browser, store: PasskeyStore(file: nil, keychainService: TestKeychain.service("VamosTests-")))
        let configuration = WebViewSettings.configuration(dataStore: .nonPersistent(), passkeys: service)
        let view = TabView(webView: VamosWebView(tabID: tabs.shown, configuration: configuration))
        service.promptHost = { $0 == tabs.shown ? view : nil }
        let waiter = LoadWaiter()
        view.webView.navigationDelegate = waiter
        view.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
        try await waiter.wait()

        let body = String(decoding: try JSONSerialization.data(withJSONObject: createBody()), as: UTF8.self)
        let fromFrame = try await runJS(view.webView, """
            const got = new Promise((r) => addEventListener('message', (e) => r(e.data)));
            const f = document.createElement('iframe');
            f.srcdoc = '<script>webkit.messageHandlers.vamosPasskey.postMessage(\(body)).then((r) => parent.postMessage(r.error, "*"))<\\/script>';
            document.body.append(f);
            return await got;
            """) as? String
        #expect(fromFrame == "SecurityError")
        #expect(view.prompts.isEmpty)
        // 一番上の枠からなら確認の画面まで進む（経路そのものは生きている）
        let fromTop = Task { try await runJS(view.webView, "return (await webkit.messageHandlers.vamosPasskey.postMessage(\(body))).error") as? String }
        #expect(await waitUntil { view.prompts.count == 1 })
        #expect(view.prompts.first?.spec.origin == "https://example.com")
        view.dismissPrompts()
        #expect(try await fromTop.value == "NotAllowedError")
    }
}

// MARK: - 通知（9.8、N-03）

@MainActor @Suite(.timeLimit(.minutes(1)))
struct NotificationBridgeTests {
    private let origin = "https://chat.example.com"

    private func make() -> (Tabs, NotificationService, FakeNotificationCenter) {
        let tabs = Tabs()
        let center = FakeNotificationCenter()
        let service = NotificationService(browser: tabs.browser, center: center)
        let views = tabs.views
        service.promptHost = { views[$0] }
        return (tabs, service, center)
    }

    private func show(_ service: NotificationService, tab: UUID, origin: String? = nil, isMainFrame: Bool = true, id: String = "n1") async -> Bool {
        await service.handle(["type": "show", "id": id, "title": "新着", "body": "本文"], isMainFrame: isMainFrame, tabID: tab,
                             origin: origin ?? self.origin, host: "chat.example.com") as? Bool ?? false
    }

    private func profile(_ tabs: Tabs) -> UUID { tabs.browser.state.profileID(ofTab: tabs.shown)! }

    @Test func 許可していないサイトの通知は出さない() async {
        let (tabs, service, center) = make()
        // 決めていない
        #expect(await show(service, tab: tabs.shown) == false)
        // 断った
        tabs.browser.setPermission(profileID: profile(tabs), origin: origin, kinds: [.notifications], decision: .deny)
        #expect(await show(service, tab: tabs.shown) == false)
        #expect(await service.handle(["type": "request"], isMainFrame: true, tabID: tabs.shown, origin: origin, host: "chat.example.com") as? String == "denied")
        #expect(center.posted.isEmpty)
        #expect(center.authorizeCalls == 0)
        #expect(tabs.views[tabs.shown]!.prompts.isEmpty)
        // 許可すると出る。副題はサイトのホスト名（N-04）
        tabs.browser.setPermission(profileID: profile(tabs), origin: origin, kinds: [.notifications], decision: .allow)
        #expect(await show(service, tab: tabs.shown))
        #expect(center.posted.map(\.content.subtitle) == ["chat.example.com"])
    }

    @Test func iframeからの依頼は断る() async {
        let (tabs, service, center) = make()
        tabs.browser.setPermission(profileID: profile(tabs), origin: origin, kinds: [.notifications], decision: .allow)
        #expect(await show(service, tab: tabs.shown, isMainFrame: false) == false)
        for type in ["state", "request", "close"] {
            let reply = await service.handle(["type": type, "id": "n1"], isMainFrame: false, tabID: tabs.shown, origin: origin, host: "chat.example.com")
            #expect(reply as? String == "denied", "\(type)")
        }
        #expect(center.posted.isEmpty)
        #expect(tabs.views[tabs.shown]!.prompts.isEmpty)
    }

    /// 1 つのタブにつき 10 秒に 5 件まで。ほかのタブの分は数えない
    @Test func 続けて出せるのは10秒に5件まで() async {
        let (tabs, service, center) = make()
        tabs.browser.setPermission(profileID: profile(tabs), origin: origin, kinds: [.notifications], decision: .allow)
        var clock = Date(timeIntervalSince1970: 1_000_000)
        service.now = { clock }
        var results: [Bool] = []
        for i in 0..<6 {
            results.append(await show(service, tab: tabs.shown, id: "n\(i)"))
            clock += 1
        }
        #expect(results == [true, true, true, true, true, false])
        #expect(center.posted.count == 5)
        // 同じプロファイルの別のタブは別に数える
        #expect(await show(service, tab: tabs.background, id: "other"))
        // 断った分は数えない。最初の 1 件から 10 秒たてば 1 件出せる
        clock = Date(timeIntervalSince1970: 1_000_000 + 10)
        #expect(await show(service, tab: tabs.shown, id: "late"))
        #expect(await show(service, tab: tabs.shown, id: "late2") == false)
        #expect(center.posted.count == 7)
    }

    /// 許可は表示中のタブでだけ聞き、プロファイルとオリジンの組ごとに保存する
    @Test func 許可はプロファイルとオリジンごとに保存する() async throws {
        let (tabs, service, center) = make()
        let view = tabs.views[tabs.shown]!
        // 裏のタブからは聞かない・保存しない
        let fromBackground = await service.handle(["type": "request"], isMainFrame: true, tabID: tabs.background, origin: origin, host: "chat.example.com")
        #expect(fromBackground as? String == "default")
        #expect(tabs.views.values.allSatisfy { $0.prompts.isEmpty })
        #expect(tabs.browser.state.permissions.isEmpty)

        let request = Task { await service.handle(["type": "request"], isMainFrame: true, tabID: tabs.shown, origin: origin, host: "chat.example.com") as? String }
        #expect(await waitUntil { view.prompts.count == 1 })
        let prompt = try #require(view.prompts.first)
        #expect(prompt.spec.origin == origin)
        try await prompt.press(1)
        #expect(await request.value == "granted")
        #expect(tabs.browser.permission(profileID: profile(tabs), origin: origin, kinds: [.notifications]) == .allow)
        #expect(await show(service, tab: tabs.shown))

        // 同じプロファイルでもポート・スキーム・サブドメインが違えば別のサイト
        for other in ["https://chat.example.com:8443", "https://example.com", "https://evil.chat.example.com"] {
            #expect(await show(service, tab: tabs.shown, origin: other) == false, "\(other)")
        }
        // 別のプロファイルのタブには持ち越さない
        let work = tabs.browser.createProfile(name: "仕事")
        let space = tabs.browser.createSpace(name: "仕事", color: "#3478f6", profileID: work)
        tabs.browser.switchSpace(space)
        let workTab = tabs.browser.openTab(url: URL(string: origin)!, origin: .user, select: true)
        #expect(await show(service, tab: workTab) == false)
        #expect(await service.handle(["type": "state"], isMainFrame: true, tabID: workTab, origin: origin, host: "chat.example.com") as? String == "default")
        #expect(center.posted.count == 1)
    }

    @Test func httpsとlocalhost以外のオリジンは受け付けない() {
        #expect(NotificationService.originText(scheme: "https", host: "example.com", port: 0) == "https://example.com")
        #expect(NotificationService.originText(scheme: "https", host: "example.com", port: 8443) == "https://example.com:8443")
        #expect(NotificationService.originText(scheme: "http", host: "localhost", port: 3000) == "http://localhost:3000")
        #expect(NotificationService.originText(scheme: "http", host: "example.com", port: 0) == nil)
        #expect(NotificationService.originText(scheme: "http", host: "localhost.evil.com", port: 0) == nil)
        #expect(NotificationService.originText(scheme: "file", host: "", port: 0) == nil)
        #expect(NotificationService.originText(scheme: "https", host: "", port: 0) == nil)
    }

    /// 本物の WKWebView から：iframe と http のページは、許可済みでも通知を出せない
    @Test func 本物のページのiframeとhttpからは出せない() async throws {
        let browser = Browser(state: .initial())
        let tab = browser.openTab(url: URL(string: "https://example.com/")!, origin: .user, select: true)
        let center = FakeNotificationCenter()
        let service = NotificationService(browser: browser, center: center)
        let profile = browser.state.profileID(ofTab: tab)!
        for site in ["https://example.com", "http://example.com"] {
            browser.setPermission(profileID: profile, origin: site, kinds: [.notifications], decision: .allow)
        }
        func page(_ base: String) async throws -> WKWebView {
            let webView = VamosWebView(tabID: tab, configuration: WebViewSettings.configuration(dataStore: .nonPersistent(), notifications: service))
            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            webView.loadHTMLString("<p>x</p>", baseURL: URL(string: base))
            try await waiter.wait()
            return webView
        }
        let post = #"webkit.messageHandlers.vamosNotify.postMessage({ type: "show", id: "x", title: "t" })"#
        let https = try await page("https://example.com/")
        let fromFrame = try await runJS(https, """
            const got = new Promise((r) => addEventListener('message', (e) => r(e.data)));
            const f = document.createElement('iframe');
            f.srcdoc = '<script>\(post).then((r) => parent.postMessage(r, "*"))<\\/script>';
            document.body.append(f);
            return await got;
            """) as? Bool
        #expect(fromFrame == false)
        #expect(center.posted.isEmpty)
        // 一番上の枠の https からなら出る（経路そのものは生きている）
        #expect(try await runJS(https, "return await \(post)") as? Bool == true)
        #expect(center.posted.count == 1)
        // http のページは、保存した許可があっても出せない（N-03 (2)）
        let http = try await page("http://example.com/")
        #expect(try await runJS(http, "return await \(post)") as? Bool == false)
        #expect(try await runJS(http, "return await webkit.messageHandlers.vamosNotify.postMessage({ type: 'state' })") as? String == "denied")
        #expect(center.posted.count == 1)
    }
}

// MARK: - 移動の判定（N-07）

@MainActor @Suite(.timeLimit(.minutes(1)))
struct NavigationPolicyTests {
    private struct Setup {
        let tabs: Tabs
        let runtime: TabRuntime
        let directory: URL
        let shownView: TabView
        let backgroundView: TabView
        let main: WKFrameInfo
        let sub: WKFrameInfo
        let frameHost: WKWebView
    }

    private final class Opened { var urls: [URL] = [] }

    private func make(opened: Opened, hasApp: Bool = true) async throws -> Setup {
        let tabs = Tabs()
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosPolicy-\(UUID().uuidString)")
        let runtime = TabRuntime(browser: tabs.browser, directory: directory, dataStores: .memory)
        runtime.appForExternalURL = { _ in hasApp ? URL(fileURLWithPath: "/System/Applications/Mail.app") : nil }
        runtime.openExternalURL = { opened.urls.append($0) }
        let shownView = try #require(runtime.view(for: tabs.shown))
        tabs.window.contentView = shownView
        let backgroundView = try #require(runtime.view(for: tabs.background))
        let frames = try await FrameCollector.collect(origin: "https://example.com/")
        return Setup(tabs: tabs, runtime: runtime, directory: directory, shownView: shownView, backgroundView: backgroundView,
                     main: frames.main, sub: frames.sub, frameHost: frames.webView)
    }

    private func decide(_ s: Setup, _ url: String, view: TabView? = nil, target: WKFrameInfo?, source: WKFrameInfo? = nil) async -> WKNavigationActionPolicy {
        let action = FakeNavigationAction(url: URL(string: url)!, target: target, source: source ?? s.main)
        return await s.runtime.webView((view ?? s.shownView).webView, decidePolicyFor: action)
    }

    /// 確認を出さずに決まるはずの判定。確認が出たら取り下げて nil を返す（待ち続けてテストが止まらないように）
    private func quick(_ s: Setup, _ url: String, view: TabView? = nil, target: WKFrameInfo?, source: WKFrameInfo? = nil) async -> WKNavigationActionPolicy? {
        let task = Task { await decide(s, url, view: view, target: target, source: source) }
        var finished = false
        Task { _ = await task.value; finished = true }
        _ = await waitUntil(timeout: .seconds(5)) { finished || !s.shownView.prompts.isEmpty || !s.backgroundView.prompts.isEmpty }
        if !finished {
            s.shownView.dismissPrompts()
            s.backgroundView.dismissPrompts()
            _ = await task.value
            return nil
        }
        return await task.value
    }

    @Test func 一番上の枠のdataとページからのfileは断る() async throws {
        let opened = Opened()
        let s = try await make(opened: opened)
        defer { try? FileManager.default.removeItem(at: s.directory) }
        #expect(await quick(s, "data:text/html,<script>alert(1)</script>", target: s.main) == .cancel)
        #expect(await quick(s, "DATA:text/html,x", target: s.main) == .cancel)
        // 新しい窓（target がない）も一番上の枠として扱う
        #expect(await quick(s, "data:text/html,x", target: nil) == .cancel)
        // iframe の中の data: は通す（画像やフォントの埋め込みで使われる）
        #expect(await quick(s, "data:text/html,x", target: s.sub, source: s.sub) == .allow)
        for target in [s.main, s.sub] {
            #expect(await quick(s, "file:///etc/passwd", target: target) == .cancel)
        }
        #expect(await quick(s, "https://example.com/next", target: s.main) == .allow)
        #expect(opened.urls.isEmpty)
        #expect(s.shownView.prompts.isEmpty)
    }

    @Test func javascriptは外へ渡さない() async throws {
        let opened = Opened()
        let s = try await make(opened: opened)
        defer { try? FileManager.default.removeItem(at: s.directory) }
        #expect(await quick(s, "javascript:alert(document.cookie)", target: s.main) == .cancel)
        #expect(await quick(s, "JavaScript:alert(1)", target: s.sub, source: s.sub) == .cancel)
        #expect(s.shownView.prompts.isEmpty)
        #expect(opened.urls.isEmpty)
    }

    /// 裏のタブからの外部アプリへの受け渡しは、確認を出さずに断る（黙って開かない）
    @Test func 裏のタブからは外部アプリを開かない() async throws {
        let opened = Opened()
        let s = try await make(opened: opened)
        defer { try? FileManager.default.removeItem(at: s.directory) }
        for url in ["mailto:a@example.com", "zoommtg://zoom.us/join?confno=1", "tel:0000"] {
            #expect(await quick(s, url, view: s.backgroundView, target: s.main) == .cancel)
        }
        #expect(s.backgroundView.prompts.isEmpty && s.shownView.prompts.isEmpty)
        #expect(opened.urls.isEmpty)
    }

    /// 表示中のタブでは、要求元と渡す先のアプリを示して確認する。「開く」を押したときだけ開く
    @Test func 表示中のタブでは確認してから開く() async throws {
        let opened = Opened()
        let s = try await make(opened: opened)
        defer { try? FileManager.default.removeItem(at: s.directory) }
        let view = s.shownView
        // タブの最初の読み込みが後から確定すると、出ている確認を取り下げる（9.0）。先に終わらせる（全体の実行で、確定が遅れて確認が消えていた。
        // 以前は取り下げられた確認のボタンも 500ms 後に押せるようになったので、押しても何も起きないまま通っていた）
        view.webView.stopLoading()
        _ = await waitUntil(timeout: .seconds(10)) { !view.webView.isLoading }
        // 外のアプリの確認は利用者の操作のすぐあとだけ出す（ThreatHuntWebTests）。利用者がページをクリックしたことにする
        view.webView.noteUserInput()
        // キャンセル
        let cancelled = Task { await decide(s, "mailto:a@example.com", target: s.main) }
        #expect(await waitUntil { view.prompts.count == 1 })
        let first = try #require(view.prompts.first)
        #expect(first.spec.origin == "https://example.com")
        let appName = FileManager.default.displayName(atPath: "/System/Applications/Mail.app")
        #expect(first.spec.message.contains("「\(appName)」"))
        try await first.press(0)
        #expect(await cancelled.value == .cancel)
        #expect(opened.urls.isEmpty)
        // iframe からなら、埋め込みであることも示す。取り下げても開かない
        view.webView.noteUserInput()
        let dismissed = Task { await decide(s, "zoommtg://zoom.us/join", target: s.sub, source: s.sub) }
        #expect(await waitUntil { view.prompts.count == 1 })
        view.dismissPrompts()
        #expect(await dismissed.value == .cancel)
        #expect(opened.urls.isEmpty)
        // 開く
        view.webView.noteUserInput()
        let accepted = Task { await decide(s, "zoommtg://zoom.us/join?confno=1", target: s.main) }
        #expect(await waitUntil { view.prompts.count == 1 })
        try await view.prompts[0].press(1)
        // WebKit の移動そのものは取り消し、アプリに渡すだけ
        #expect(await accepted.value == .cancel)
        #expect(opened.urls == [URL(string: "zoommtg://zoom.us/join?confno=1")!])
    }

    @Test func 渡す先のアプリがなければ何もしない() async throws {
        let opened = Opened()
        let s = try await make(opened: opened, hasApp: false)
        defer { try? FileManager.default.removeItem(at: s.directory) }
        #expect(await quick(s, "zoommtg://zoom.us/join", target: s.main) == .cancel)
        #expect(s.shownView.prompts.isEmpty)
        #expect(opened.urls.isEmpty)
    }
}
