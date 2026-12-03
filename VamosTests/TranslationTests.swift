import Testing
import Translation
import WebKit
@testable import Vamos

/// 翻訳（F-21、9.14）
@MainActor
struct TranslationTests {
    @Test func 言語の判定() {
        #expect(PageTranslator.detect("This is an English sentence about web browsers and tabs.") == .english)
        #expect(PageTranslator.detect("これは日本語の文です。ブラウザのタブについて書いています。") == .japanese)
        #expect(PageTranslator.detect("  ") == nil)
    }

    @Test func ページから受け取る組() {
        let items = PageTranslator.items([[0, "Hello"], [NSNumber(value: 3), "World"], [1, ""], ["x", "y"], "junk"])
        #expect(items.map(\.index) == [0, 3])
        #expect(items.map(\.text) == ["Hello", "World"])
    }

    @Test func 言語の名前() {
        #expect(PageTranslator.languageName(Locale.Language(identifier: "en")) == "英語")
    }

    /// ページ側：集める対象・書き戻し・原文に戻す・後から増えた文
    @Test func ページの文を集めて書き戻す() async throws {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("""
            <h1> Hello world </h1><p>Good <b>morning</b></p><code>let x</code><pre>keep</pre>
            <p translate="no">Brand</p><textarea>typed</textarea><p>123 456</p><script>var a = 'script text';</script>
            """, baseURL: URL(string: "https://example.com/"))
        try await waiter.wait()
        let world = TranslationScript.world
        func run(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: world)
        }
        _ = try await run(TranslationScript.install)
        // ページの世界からは見えない
        let leaked = try await webView.callAsyncJavaScript("return typeof window.__vamosTranslate", contentWorld: .page) as? String
        #expect(leaked == "undefined")
        _ = try await run("window.__vamosTranslate.start(); return true")
        let items = PageTranslator.items(try await run("return window.__vamosTranslate.collect(100)"))
        #expect(items.map(\.text) == ["Hello world", "Good", "morning"])
        _ = try await run("window.__vamosTranslate.apply(pairs); return true", ["pairs": items.map { [$0.index, "[\($0.text)]"] }])
        let translated = try await webView.callAsyncJavaScript("return document.body.innerText", contentWorld: .page) as? String ?? ""
        #expect(translated.contains("[Hello world]"))
        #expect(translated.contains("[Good] [morning]"))
        #expect(translated.contains("let x") && translated.contains("Brand"))
        // 2 回目は同じものを集めない。後から増えた文だけ
        _ = try await webView.callAsyncJavaScript("document.body.insertAdjacentHTML('beforeend', '<p>New text</p>')", contentWorld: .page)
        let more = PageTranslator.items(try await run("return window.__vamosTranslate.collect(100)"))
        #expect(more.map(\.text) == ["New text"])
        // 原文に戻す
        _ = try await run("window.__vamosTranslate.restore(); return true")
        let restored = try await webView.callAsyncJavaScript("return document.querySelector('h1').textContent", contentWorld: .page) as? String
        #expect(restored == " Hello world ")
        #expect(try await run("return window.__vamosTranslate.isActive()") as? Bool == false)
        // 戻したあと、もう一度訳せる
        _ = try await run("window.__vamosTranslate.start(); return true")
        let again = PageTranslator.items(try await run("return window.__vamosTranslate.collect(100)"))
        #expect(again.count == 4)
    }

    /// 端末に英語→日本語が入っていれば、実際に訳せる（入っていなければ「飛ばした」と報告する。通ったことにはしない）
    @Test(.enabled("英語→日本語の言語データが端末にあるときだけ") {
        await LanguageAvailability().status(from: Locale.Language(identifier: "en"), to: PageTranslator.target) == .installed
    })
    func 端末内で訳す() async throws {
        let en = Locale.Language(identifier: "en")
        let session = TranslationSession(installedSource: en, target: PageTranslator.target)
        let response = try await session.translate("Good morning")
        #expect(!response.targetText.isEmpty && response.targetText != "Good morning")
    }
}
