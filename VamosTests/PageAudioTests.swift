import Testing
import WebKit
@testable import Vamos

/// タブの音（非公開の API を、型を照合してから使う）
@MainActor
struct PageAudioTests {
    /// 今の macOS では使える。使えなくなったら、このテストが落ちて気づける（アプリは印を出さないだけで動く）
    @Test func 今のmacOSで使える() {
        #expect(PageAudio.isAvailable)
    }

    @Test func 消すと戻す() {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        #expect(PageAudio.state(of: webView) == .silent)
        PageAudio.setMuted(true, webView)
        #expect(PageAudio.state(of: webView) == .muted)
        PageAudio.setMuted(false, webView)
        #expect(PageAudio.state(of: webView) == .silent)
    }

    /// 観察を付けて外す（捨てる順序が逆でも落ちない）
    @Test func 観察の付け外し() {
        var webView: WKWebView? = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        var observer: KeyObserver? = KeyObserver(webView!, key: PageAudio.observedKey) {}
        webView = nil
        observer = nil
        #expect(observer == nil && webView == nil)
    }
}

/// Web インスペクタ（⌥⌘I だけ非公開の開き方を使う）
@MainActor
struct WebInspectorTests {
    @Test func 今のmacOSで直接開ける() {
        #expect(WebInspector.canShowDirectly)
    }

    /// 設定で切っているときは開かない
    @Test func 切っているときは開かない() {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        #expect(!webView.isInspectable)
        #expect(!WebInspector.show(webView))
    }
}
