import AppKit
import Testing
import WebKit
@testable import Vamos

/// dc89950 の独立レビューで見つかったことの退行テスト
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct SkepticalReviewDc89950Tests {
    private func loadPage(_ webView: WKWebView, _ html: String, base: String = "https://example.com/") async throws {
        let waiter = LoadWaiter()
        let previous = webView.navigationDelegate
        webView.navigationDelegate = waiter
        defer { webView.navigationDelegate = previous }
        webView.loadHTMLString(html, baseURL: URL(string: base))
        try await waiter.wait()
    }

    /// ページ自身のスクリプトが、利用者の入力なしに（裏のタブで、読み込んだだけで）「送っていない入力」の印を立て、
    /// critical のメモリ逼迫でもアンロードされないようにできる。execCommand が起こす input イベントは isTrusted が真
    @Test func ページのスクリプトだけで送っていない入力の印を立て_criticalでもアンロードされない() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = await f.openLoaded()
        let webView = try #require(f.runtime.webView(for: id))
        #expect(!f.browser.isDisplayed(id))
        try await loadPage(webView, """
            <input id=q style="position:absolute;left:-9999px">
            <script>
              const q = document.getElementById('q'); q.focus(); document.execCommand('insertText', false, 'x');
            </script>
            """)
        f.clock = Date().addingTimeInterval(3600)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(webView.hasUnsavedInput == false, "ページのスクリプトだけで印が立った")
        #expect(!(await f.runtime.protectedTabs(critical: true)).contains(id), "利用者が何も打っていない裏のタブが critical でも守られる")
    }

    /// 枠（iframe）のスクリプトが、一番上のページのタブ全体の印を立てる。一番上の枠からしか消せない。
    /// （sandbox で不透明なオリジンにした srcdoc の枠では立たなかった。http(s) の別オリジンの枠はこの宿主では読み込めず未確認）
    @Test func 枠のスクリプトがタブの印を立てる() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = await f.openLoaded()
        let webView = try #require(f.runtime.webView(for: id))
        try await loadPage(webView, """
            <p>top</p>
            <iframe sandbox="allow-scripts allow-same-origin" srcdoc="<div id=e contenteditable></div><script>const e=document.getElementById('e');e.focus();document.execCommand('insertText',false,'ad');</script>"></iframe>
            """)
        f.clock = Date().addingTimeInterval(3600)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(webView.hasUnsavedInput == false, "枠のスクリプトでタブの印が立った")
        #expect(!(await f.runtime.protectedTabs(critical: true)).contains(id))
    }

}
