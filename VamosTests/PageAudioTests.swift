import Testing
import WebKit
@testable import Vamos

/// タブの音（非公開の API を、型を照合してから使う）
@MainActor
struct PageAudioTests {
    /// 環境の見張り：今の macOS では非公開の API が使える。使えなくなったら、このテストが落ちて気づける（アプリは印を出さないだけで動く）
    @Test func 環境_今のmacOSで使える() {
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

    /// 観察は、キーが変わるたびに知らせ、外したあとは知らせない。
    /// （本物の WKWebView で音を鳴らす試験は、隠れたページでは WebKit が音声を読み込まないため、画面に窓を出さずにはできない）
    @Test func 観察は変化を知らせ外すと止まる() async {
        final class Source: NSObject {
            @objc dynamic var level = 0
        }
        let source = Source()
        var changes = 0
        var observer: KeyObserver? = KeyObserver(source, key: "level") { changes += 1 }
        source.level = 1
        #expect(await waitUntil(timeout: .seconds(3)) { changes == 1 })
        source.level = 2
        #expect(await waitUntil(timeout: .seconds(3)) { changes == 2 })
        observer = nil
        _ = observer
        // 外したあとに変えても落ちない（外し忘れていれば、捨てた観察へ KVO が届いて落ちる）。知らせも来ない
        source.level = 3
        await Task.yield()
        #expect(changes == 2)
    }

    /// WebView より観察を長く持っても、観察が WebView を持っているので落ちない
    @Test func 観察はWebViewより後に捨てても落ちない() {
        var webView: WKWebView? = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        weak let weakWebView = webView
        var observer: KeyObserver? = KeyObserver(webView!, key: PageAudio.observedKey) {}
        webView = nil
        // 観察が強く持つので、まだ生きている（先に解放されて KVO が壊れない）
        #expect(weakWebView != nil)
        observer = nil
        _ = observer
    }
}

/// Web インスペクタ（⌥⌘I だけ非公開の開き方を使う）
@MainActor
struct WebInspectorTests {
    /// 環境の見張り：非公開の開き方が今の macOS にある
    @Test func 環境_今のmacOSで直接開ける() {
        #expect(WebInspector.canShowDirectly)
    }

    /// 設定で切っているときは開かない
    @Test func 切っているときは開かない() {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        #expect(!webView.isInspectable)
        #expect(!WebInspector.show(webView))
    }
}

