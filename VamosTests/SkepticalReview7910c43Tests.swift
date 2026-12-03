import Foundation
import Testing
import WebKit
@testable import Vamos

/// 7910c43 の独立レビューで見つかったことの退行テスト
@MainActor
final class DecisionRecorder: NSObject, WKNavigationDelegate, WKUIDelegate {
    struct Decision { let webView: ObjectIdentifier; let url: String; let newWindow: Bool; let policy: WKNavigationActionPolicy }
    let target: TabRuntime
    private(set) var decisions: [Decision] = []
    private(set) var popups: [WKWebView] = []
    init(_ target: TabRuntime) { self.target = target }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || target.responds(to: aSelector)
    }
    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? { target }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = action.request.url?.absoluteString ?? ""
        let newWindow = action.targetFrame == nil
        let policy = await target.webView(webView, decidePolicyFor: action)
        decisions.append(Decision(webView: ObjectIdentifier(webView), url: url, newWindow: newWindow, policy: policy))
        return policy
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let new = target.webView(webView, createWebViewWith: configuration, for: action, windowFeatures: windowFeatures) else { return nil }
        new.navigationDelegate = self
        new.uiDelegate = self
        popups.append(new)
        return new
    }

    func decisions(in webView: WKWebView) -> [Decision] { decisions.filter { $0.webView == ObjectIdentifier(webView) } }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(5)))
struct SkepticalReview7910c43Tests {
    let passwordService = TestKeychain.service("VamosTests SR7910 ")

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "VamosSR7910-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func show(_ html: String, at url: String, in webView: WKWebView) async {
        webView.loadHTMLString(html, baseURL: URL(string: url)!)
        _ = await waitUntil(timeout: .seconds(45)) { !webView.isLoading && webView.url?.absoluteString == url }
    }

    private func jsIn(_ webView: WKWebView, _ body: String, world: WKContentWorld) async throws -> Any? {
        try await webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: world)
    }

    /// 開いた元の WebView に記録係を挟んだ状態を作る
    private func setUp(_ session: AppSession, html: String, at url: String = "https://app.example/") async throws -> (UUID, TabView, DecisionRecorder) {
        let opener = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: opener))
        await show(html, at: url, in: view.webView)
        let recorder = DecisionRecorder(session.runtime)
        view.webView.navigationDelegate = recorder
        view.webView.uiDelegate = recorder
        return (opener, view, recorder)
    }

    enum Kind: String, CaseIterable { case windowOpen, link, form, blankThenLocation, noopenerOpen, noreferrerLink }

    /// どの形の窓も、窓の側で自分の移動の判定（targetFrame あり）を受ける
    @Test(arguments: Kind.allCases)
    func 窓の最初の移動は窓の側でもう一度判定される(kind: Kind) async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let target = "https://popup.invalid/\(kind.rawValue)"
        let html = """
            <a id=a href='\(target)' target=_blank>a</a>
            <a id=n href='\(target)' target=_blank rel=noreferrer>n</a>
            <form id=f action='\(target)' target=_blank method=get><input name=q value=1></form>
            """
        let (_, view, recorder) = try await setUp(session, html: html)
        let script: String
        switch kind {
        case .windowOpen: script = "window.open('\(target)'); return 1"
        case .link: script = "document.getElementById('a').click(); return 1"
        case .form: script = "document.getElementById('f').submit(); return 1"
        case .blankThenLocation: script = "const w = window.open(''); setTimeout(() => { w.location = '\(target)' }, 200); return 1"
        case .noopenerOpen: script = "window.open('\(target)', '_blank', 'noopener'); return 1"
        case .noreferrerLink: script = "document.getElementById('n').click(); return 1"
        }
        _ = try await runJS(view.webView, script)
        #expect(await waitUntil(timeout: .seconds(10)) { !recorder.popups.isEmpty }, "\(kind): 窓が作られない")
        let popup = try #require(recorder.popups.first)
        #expect(await waitUntil(timeout: .seconds(10)) { recorder.decisions(in: popup).contains { $0.url.hasPrefix(target) && !$0.newWindow } },
                "\(kind): 窓の側の判定が来ない。opener: \(recorder.decisions(in: view.webView).map { ($0.url, $0.newWindow) }) popup: \(recorder.decisions(in: popup).map { ($0.url, $0.newWindow) })")
    }

    /// 同じタブで断る URL（data:・file:・ほかのアプリ）は、窓を使っても読み込めない
    @Test(arguments: ["data:text/html,<p>x</p>", "file:///etc/hosts", "vamos-review-ext://x"])
    func 同じタブで断るURLは窓でも断る(url: String) async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        var opened: [URL] = []
        session.runtime.appForExternalURL = { _ in URL(fileURLWithPath: "/System/Applications/Calculator.app") }
        session.runtime.openExternalURL = { opened.append($0) }
        let html = """
            <a id=a href='\(url)' target=_blank>a</a>
            <form id=f action='\(url)' target=_blank method=get></form>
            """
        let (_, view, recorder) = try await setUp(session, html: html)
        for script in ["window.open('\(url)')", "document.getElementById('a').click()", "document.getElementById('f').submit()",
                       "const w = window.open(''); setTimeout(() => { w.location = '\(url)' }, 200)"] {
            _ = try await runJS(view.webView, script + "; return 1")
            try? await Task.sleep(for: .seconds(1))
        }
        try? await Task.sleep(for: .seconds(2))
        for popup in recorder.popups {
            let u = popup.url?.absoluteString ?? ""
            #expect(!u.hasPrefix(url.prefix(5)), "窓が \(u) を読み込んだ")
        }
        // ほかのアプリは確認を出すだけで、開かない（確認の画面は押していない）
        #expect(opened.isEmpty)
    }

    /// 開いた元がまだ確定していない about:blank の窓（中身は元のページが書く）から開いた about:blank の窓には、
    /// 広告ブロックが付かない（7910c43 以前は置き場を共有していたので付いていた）
    @Test func 空の窓から開いた空の窓にも広告ブロックが付く() async throws {
        let rules = FileManager.default.temporaryDirectory.appending(path: "VamosSR7910Rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rules) }
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        await session.runtime.blocker.load(store: WKContentRuleListStore(url: rules))
        #expect(!session.runtime.blocker.ruleLists.isEmpty)
        let (_, view, recorder) = try await setUp(session, html: "<p>news</p>", at: "https://news.example/")
        #expect(session.runtime.blocker.isApplied(to: view.webView.configuration.userContentController))
        _ = try await runJS(view.webView, "window.a = window.open('about:blank'); return 1")
        #expect(await waitUntil(timeout: .seconds(10)) { recorder.popups.count == 1 })
        let a = recorder.popups[0]
        #expect(session.runtime.blocker.isApplied(to: a.configuration.userContentController), "1 段目の窓には付く")
        // 1 段目の窓（URL は about:blank のまま）で利用者がクリックし、さらに窓を開く
        _ = try await runJS(a, "window.b = window.open('about:blank'); return 1")
        #expect(await waitUntil(timeout: .seconds(10)) { recorder.popups.count == 2 })
        let b = recorder.popups[1]
        #expect(session.runtime.blocker.isApplied(to: b.configuration.userContentController),
                "2 段目の空の窓に広告ブロックが付かない（a.url=\(a.url?.absoluteString ?? "nil")）")
    }

    /// 受け入れた挙動：target=_blank のリンク（WebKit は rel=noopener とみなす）と noopener の窓は window.opener を持たないが、
    /// 表示中の窓の開いた元は守る（window.opener の有無は調べない）。守るのは表示中の窓の開いた元だけなので、枚数はウィンドウごとに数枚まで
    @Test func 受け入れた挙動_表示中のnoopenerの窓の開いた元も守る() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let (opener, view, recorder) = try await setUp(session, html: "<a id=a href='https://popup.invalid/' target=_blank>a</a>")
        _ = try await runJS(view.webView, "document.getElementById('a').click(); return 1")
        #expect(await waitUntil(timeout: .seconds(10)) { recorder.popups.count == 1 })
        let popup = recorder.popups[0]
        let popupID = try #require((popup as? VamosWebView)?.tabID)
        await show("<p>other</p>", at: "https://other.example/", in: popup)
        let hasOpener = try await runJS(popup, "return window.opener !== null") as? Bool
        #expect(hasOpener == false, "target=_blank のリンクの窓に window.opener がある")
        // 利用者は窓のタブを見ている。開いた元（window.opener の関係はない）は critical でも守られる
        session.browser.selectTab(popupID)
        let kept = await session.runtime.protectedTabs(critical: true)
        #expect(kept.contains(opener))
        // 窓が裏に回れば、開いた元は守らない
        _ = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        #expect(!session.browser.isDisplayed(popupID))
        let keptAfter = await session.runtime.protectedTabs(critical: true)
        #expect(!keptAfter.contains(opener))
    }

    /// 窓が窓を開く鎖：一番先の窓を見ているだけで、鎖のすべてのタブが critical でもアンロードされない
    @Test func 窓の鎖でも守るのは表示中の窓の開いた元だけ() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let (opener, view, recorder) = try await setUp(session, html: "<p>a</p>")
        var current: WKWebView = view.webView
        var ids = [opener]
        for i in 0..<4 {
            _ = try await runJS(current, "window.open('about:blank'); return 1")
            #expect(await waitUntil(timeout: .seconds(10)) { recorder.popups.count == i + 1 })
            current = recorder.popups[i]
            await show("<p>\(i)</p>", at: "https://p\(i).example/", in: current)
            ids.append(try #require((current as? VamosWebView)?.tabID))
        }
        session.browser.selectTab(ids.last!)
        let kept = await session.runtime.protectedTabs(critical: true)
        let pinned = ids.dropLast().filter(kept.contains)
        #expect(pinned.count <= 1, "critical でも守られる、表示していないタブ：\(pinned.count) 枚")
    }

    /// 窓の置き場の受け口：パスワード・パスキー・通知（ふだん）。プライベートでは、パスキーと通知を入れず、データストアはメモリだけ
    @Test(arguments: [false, true])
    func 窓の受け口とデータストア(isPrivate: Bool) async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let privateSession = isPrivate ? PrivateSession(main: session.runtime, iconDirectory: directory, passwordProfileID: { nil }) : nil
        defer { privateSession?.close() }
        let browser = privateSession?.browser ?? session.browser
        let runtime = privateSession?.runtime ?? session.runtime
        let opener = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(runtime.view(for: opener))
        await show("<p>app</p>", at: "https://app.example/", in: view.webView)
        _ = try await runJS(view.webView, "window.open('about:blank'); return 1")
        let popup = try #require(await waitUntil { browser.selectedTabID != opener } ? browser.selectedTabID : nil)
        let popupView = try #require(runtime.view(for: popup))
        await show("<p>signin</p>", at: "https://accounts.example/", in: popupView.webView)
        let pageHandlers = try await runJS(popupView.webView, "const h = window.webkit && window.webkit.messageHandlers || {}; return [!!h.\(PasskeyService.handlerName), !!h.\(NotificationScript.handlerName)].join(',')") as? String
        let openerHandlers = try await runJS(view.webView, "const h = window.webkit && window.webkit.messageHandlers || {}; return [!!h.\(PasskeyService.handlerName), !!h.\(NotificationScript.handlerName)].join(',')") as? String
        #expect(pageHandlers == openerHandlers, "窓と開いた元でページの世界の受け口が違う")
        #expect(pageHandlers == (isPrivate ? "false,false" : "true,true"))
        let password = try await jsIn(popupView.webView, "return !!(window.webkit && window.webkit.messageHandlers.\(PasswordScript.handlerName))", world: PasswordScript.world) as? Bool
        #expect(password == true, "窓にパスワードの受け口がない")
        #expect(popupView.webView.configuration.websiteDataStore.isPersistent == view.webView.configuration.websiteDataStore.isPersistent)
        #expect(popupView.webView.configuration.websiteDataStore === view.webView.configuration.websiteDataStore)
        if isPrivate { #expect(!popupView.webView.configuration.websiteDataStore.isPersistent) }
    }
    /// 例外の銀行が about:blank の窓を開き、開いた元がその窓を別のサイトへ移す：窓の判定で付け直す。逆も
    @Test(arguments: [true, false])
    func 開いた元が空の窓を移すと窓の広告ブロックを付け直す(openerIsException: Bool) async throws {
        let rules = FileManager.default.temporaryDirectory.appending(path: "VamosSR7910Rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rules) }
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        await session.runtime.blocker.load(store: WKContentRuleListStore(url: rules))
        session.browser.toggleBlockerException(host: "bank.example")
        let (openerURL, popupURL) = openerIsException ? ("https://bank.example/", "https://ads.example/") : ("https://ads.example/", "https://bank.example/")
        let (_, view, recorder) = try await setUp(session, html: "<p>x</p>", at: openerURL)
        let openerController = view.webView.configuration.userContentController
        let before = session.runtime.blocker.isApplied(to: openerController)
        _ = try await runJS(view.webView, "window.w = window.open('about:blank'); return 1")
        #expect(await waitUntil(timeout: .seconds(10)) { recorder.popups.count == 1 })
        let popup = recorder.popups[0]
        #expect(session.runtime.blocker.isApplied(to: popup.configuration.userContentController) == !openerIsException)
        _ = try await runJS(view.webView, "window.w.location = '\(popupURL)'; return 1")
        #expect(await waitUntil(timeout: .seconds(10)) { recorder.decisions(in: popup).contains { $0.url == popupURL } })
        #expect(session.runtime.blocker.isApplied(to: popup.configuration.userContentController) == openerIsException)
        #expect(session.runtime.blocker.isApplied(to: openerController) == before, "開いた元の広告ブロックが変わった")
    }
}
