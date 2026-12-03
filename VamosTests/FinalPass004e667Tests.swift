import Foundation
import Testing
import WebKit
@testable import Vamos

/// 004e667 のあとの最終確認。ページが開いた窓のスクリプトの置き場・開いた元の守り（回帰テスト）
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct FinalPass004e667Tests {
    let passwordService = TestKeychain.service("VamosTests FinalPass ")

    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "VamosFinalPass-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func show(_ html: String, at url: String, in view: TabView) async {
        view.webView.loadHTMLString(html, baseURL: URL(string: url)!)
        _ = await waitUntil(timeout: .seconds(45)) { !view.webView.isLoading && view.webView.url?.absoluteString == url }
    }

    /// ページが開いた窓は、開いた元と別の WKUserContentController を持つ（共有すると、窓の applyBlocker が
    /// 開いた元の広告ブロックの付け外しも変える）。差し込むスクリプトはふだんのタブと同じ
    @Test func ページが開いた窓は開いた元とスクリプトの置き場を共有しない() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let opener = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: opener))
        await show("<p>app</p>", at: "https://bank.example/", in: view)
        _ = try await runJS(view.webView, "window.open('about:blank'); return true")
        let popup = try #require(await waitUntil { session.browser.selectedTabID != opener } ? session.browser.selectedTabID : nil)
        let popupView = try #require(session.runtime.view(for: popup))
        #expect(popupView.webView.configuration.userContentController !== view.webView.configuration.userContentController,
                "開いた窓と開いた元が同じ userContentController を持つ（広告ブロックの例外の付け外しが互いに効く）")
        // 差し込むスクリプト（広告ブロックのものを除く）は、ふだんのタブと同じ数・同じ中身（足し忘れも、二重もない）。
        // 細いスクロールバーのものは作った時点のスクロールバーの型で中身が変わるので、数だけ比べる
        let isScrollbar = { (script: WKUserScript) in script.source.contains("__vamos_sb") }
        let sources = { (c: WKUserContentController) in c.userScripts.filter { !AdScriptlets.isOurs($0) }.map { isScrollbar($0) ? "scrollbar" : $0.source } }
        #expect(sources(popupView.webView.configuration.userContentController) == sources(view.webView.configuration.userContentController))
    }

    /// 窓の置き場にも、ふだんのタブと同じ受け口がある（送っていない入力の印が、窓でも立つ）
    @Test func ページが開いた窓でも送っていない入力の受け口が働く() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let opener = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: opener))
        await show("<p>app</p>", at: "https://app.example/", in: view)
        _ = try await runJS(view.webView, "window.open('about:blank'); return true")
        let popup = try #require(await waitUntil { session.browser.selectedTabID != opener } ? session.browser.selectedTabID : nil)
        let popupView = try #require(session.runtime.view(for: popup))
        await show("<input id=q>", at: "https://accounts.example/signin", in: popupView)
        popupView.webView.noteUserInput()
        _ = try await runJS(popupView.webView, "const q=document.getElementById('q'); q.focus(); document.execCommand('insertText', false, 'x'); return true")
        #expect(await waitUntil(timeout: .seconds(10)) { popupView.webView.hasUnsavedInput }, "窓の置き場に UnsavedInput の受け口がない")
        #expect(!view.webView.hasUnsavedInput, "開いた元には印が立たない")
    }

    /// target=_blank のリンクで窓を開いても、開いた元の「確定前の移動先のオリジン」を残さない（開いた元は移らない）
    @Test func 新しい窓を開くリンクで開いた元に確定前のオリジンを残さない() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let opener = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: opener))
        await show("<a id=a href='https://popup.invalid/x' target=_blank>go</a>", at: "https://app.example/", in: view)
        #expect(session.runtime.pendingMainOrigin(of: opener) == nil)
        _ = try await runJS(view.webView, "document.getElementById('a').click(); return true")
        let popup = try #require(await waitUntil { session.browser.selectedTabID != opener } ? session.browser.selectedTabID : nil)
        #expect(popup != opener)
        #expect(session.runtime.pendingMainOrigin(of: opener) == nil, "開いた元に窓の移動先のオリジンが残った")
    }

    /// 読み込み済みの窓の開いた元はアンロードしない（critical でも）。窓のタブを閉じたら守らない。⌘ クリックで開いたタブの開いた元は守らない
    @Test func 読み込み済みの窓の開いた元はアンロードから守る() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let opener = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: opener))
        await show("<p>app</p>", at: "https://app.example/", in: view)
        // ⌘ クリックで開いたタブ（WebKit の窓ではない）は、開いた元を守らない
        let child = session.browser.openTab(url: URL(string: "about:blank")!, origin: .page(opener: opener), select: false)
        _ = session.runtime.view(for: child)
        #expect(session.runtime.livePopupOpeners.isEmpty)
        _ = try await runJS(view.webView, "window.open('about:blank'); return true")
        let popup = try #require(await waitUntil { session.browser.selectedTabID != opener && session.browser.selectedTabID != child } ? session.browser.selectedTabID : nil)
        #expect(session.runtime.livePopupOpeners == [opener])
        #expect(await session.runtime.protectedTabs(critical: true).contains(opener), "critical でも窓の開いた元を守る")
        session.browser.closeTab(popup)
        #expect(await waitUntil { !session.runtime.loadedTabIDs.contains(popup) })
        #expect(session.runtime.livePopupOpeners.isEmpty, "窓のタブを閉じたら守らない")
    }

    /// Google のログインの窓の形：開いた窓が window.opener.postMessage で開いた元へ返す
    @Test func 開いた窓からopenerへpostMessageが届く() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let opener = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: opener))
        await show("<script>window.got=null;addEventListener('message',e=>{window.got=e.origin+'|'+e.data})</script>", at: "https://app.example/", in: view)
        _ = try await runJS(view.webView, "window.w = window.open('about:blank'); return true")
        let popup = try #require(await waitUntil { session.browser.selectedTabID != opener } ? session.browser.selectedTabID : nil)
        let popupView = try #require(session.runtime.view(for: popup))
        await show("<p>signin</p>", at: "https://accounts.example/signin", in: popupView)
        _ = try await runJS(popupView.webView, "window.opener.postMessage('token', 'https://app.example'); window.close(); return true")
        #expect(await waitUntil { (try? await runJS(view.webView, "return window.got")) as? String == "https://accounts.example|token" })
        #expect(await waitUntil { session.browser.state.tab(popup) == nil }, "window.close() で窓のタブが閉じる")
    }

    /// 受け入れた挙動を記録する：本物の操作（クリック・キー）の 3 秒以内なら、ページのスクリプトの execCommand でも
    /// 「送っていない入力」の印が立つ（M1 の残り）。打った入力とページのスクリプトの入力を、この窓の中では区別しない。
    /// 印はアンロードを止めるだけで、立ちすぎても失うものはない（立たないと打った文字を失う）ので、この形で受け入れる
    @Test func 受け入れた挙動_本物のクリックの直後はページのスクリプトでも印が立つ() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = await f.openLoaded()
        let webView = try #require(f.runtime.webView(for: id))
        let waiter = LoadWaiter()
        let previous = webView.navigationDelegate
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<input id=q style='position:absolute;left:-9999px'>", baseURL: URL(string: "https://example.com/"))
        try await waiter.wait()
        webView.navigationDelegate = previous
        webView.noteUserInput()
        _ = try await runJS(webView, "const q=document.getElementById('q'); q.focus(); document.execCommand('insertText', false, 'x'); return true")
        #expect(await waitUntil(timeout: .seconds(3)) { webView.hasUnsavedInput }, "クリックの直後なら、ページのスクリプトだけで印が立つ（受け入れた挙動）")
    }

    /// 広告ブロックの例外にした銀行のページが、別のサイトの窓を開いても、開いた元に広告ブロックが戻らない。
    /// 窓の側には、窓のサイトに合わせて付く
    @Test func 例外のサイトが開いた窓の移動で開いた元に広告ブロックが戻らない() async throws {
        let rules = FileManager.default.temporaryDirectory.appending(path: "VamosFinalPassRules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rules) }
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        await session.runtime.blocker.load(store: WKContentRuleListStore(url: rules))
        #expect(!session.runtime.blocker.ruleLists.isEmpty)
        session.browser.toggleBlockerException(host: "bank.example")
        let opener = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: opener))
        await show("<p>bank</p>", at: "https://bank.example/", in: view)
        let controller = view.webView.configuration.userContentController
        #expect(!session.runtime.blocker.isApplied(to: controller), "例外のサイトでは広告ブロックを外す")
        _ = try await runJS(view.webView, "window.open('about:blank'); return true")
        let popup = try #require(await waitUntil { session.browser.selectedTabID != opener } ? session.browser.selectedTabID : nil)
        let popupView = try #require(session.runtime.view(for: popup))
        await show("<p>3ds</p>", at: "https://pay.example/3ds", in: popupView)
        #expect(!session.runtime.blocker.isApplied(to: controller), "開いた元（例外の銀行）に広告ブロックが戻った")
        #expect(session.runtime.blocker.isApplied(to: popupView.webView.configuration.userContentController), "窓（例外でないサイト）には広告ブロックが付く")
    }
}
