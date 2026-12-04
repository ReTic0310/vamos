import AppKit
import Testing
import WebKit
@testable import Vamos

/// 初めての起動で、空の枠を先に見せず、案内を描き終えてから窓ごと出す
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct WelcomeLaunchTests {
    @Test func 描き終えた知らせで_溶け込ませずにすぐ見せる() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.alphaValue = 0
        window.orderBack(nil)
        // 待ちきりで出たのではなく、透明な窓の中でもページが描けて知らせが来たことを確かめる（混んでいても揺れないように延ばす）
        WelcomeView.fallbackDelay = 60
        defer { WelcomeView.fallbackDelay = 2 }
        let view = WelcomeView(currentColor: "#3f8ee0", isDefaultBrowser: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        view.appearsAtOnce = true
        var calls = 0
        view.onReady = { calls += 1; window.alphaValue = 1 }
        #expect(view.alphaValue == 0, "描く前から見えている")
        let ready = await waitUntil(timeout: .seconds(20)) { calls > 0 }
        #expect(ready, "描き終えた知らせが来ない")
        #expect(view.readyFromPage)
        #expect(view.alphaValue == 1)
        view.userContentController(WKUserContentController(), didReceive: FakeMessage(["type": "ready"]))
        #expect(calls == 1, "二度呼んだ")
    }
}

/// ページからの知らせの代わり
private final class FakeMessage: WKScriptMessage {
    private let payload: Any
    init(_ payload: Any) { self.payload = payload; super.init() }
    override var body: Any { payload }
}
