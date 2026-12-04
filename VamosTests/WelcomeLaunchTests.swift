import AppKit
import Testing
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
        let view = WelcomeView(currentColor: "#3f8ee0", isDefaultBrowser: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        view.appearsAtOnce = true
        var calls = 0
        let started = ContinuousClock.now
        view.onReady = { calls += 1; window.alphaValue = 1 }
        #expect(view.alphaValue == 0, "描く前から見えている")
        let ready = await waitUntil(timeout: .seconds(10)) { calls > 0 }
        #expect(ready)
        // 透明な窓の中でも描けて、待ちきり（2 秒）より前に知らせが来る
        #expect(ContinuousClock.now - started < .seconds(1.9), "描き終えた知らせが来ず、待ちきりで出した")
        #expect(view.alphaValue == 1)
        try? await Task.sleep(for: .seconds(2.3))
        #expect(calls == 1, "二度呼んだ")
    }
}
