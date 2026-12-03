import XCTest
import WebKit
@testable import Vamos

@MainActor
/// はじめの案内：「次へ」「戻る」を連打しても、いつも画面が 1 つだけ出ていて先へ進める
final class WelcomeViewTests: XCTestCase {
    func testWelcomeRapidBack() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 780), styleMask: [.borderless], backing: .buffered, defer: false)
        let view = WelcomeView(currentColor: "#e8664a", isDefaultBrowser: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        window.orderBack(nil)
        let web = view.subviews.compactMap { $0 as? WKWebView }.first!
        try await Task.sleep(for: .seconds(3))
        let check = """
        (() => {
          document.getAnimations().filter(a => a.effect?.getComputedTiming().iterations !== Infinity).forEach(a => a.finish());
          const shown = [...document.querySelectorAll('.step')].filter(s => !s.hidden);
          const s = shown[0];
          const b = s && s.querySelector('[data-next], [data-finish]');
          return JSON.stringify({ count: shown.length, step: s && s.dataset.step, body: document.body.dataset.step,
            opacity: b ? getComputedStyle(b).opacity : null, inert: s ? s.inert : null });
        })()
        """
        // いろいろな速さで連打する（同期で一気に、少しずつ間を空けて）
        let scenarios: [(String, Double)] = [
            ("for (let i=0;i<4;i++) document.querySelector('.step:not([hidden]) [data-next]')?.click(); for (let i=0;i<9;i++) document.querySelector('.back').click();", 0),
            ("document.querySelector('.step:not([hidden]) [data-next]').click()", 0.1),
            ("document.querySelector('.back').click()", 0.05),
            ("document.querySelector('.step:not([hidden]) [data-next]')?.click()", 0.15),
            ("document.querySelector('.back').click()", 0.12),
            ("document.querySelector('.back').click()", 0.27),
            ("document.querySelector('.back').click()", 0.1),
            ("document.querySelector('.back').click()", 1.0),
            // 次へのすぐあとに戻る（古い「前の画面を隠す」予約が、戻った画面を隠してしまう間合い）
            ("document.querySelector('.step:not([hidden]) [data-next]').click()", 0.02),
            ("document.querySelector('.back').click()", 0),
        ]
        for (script, delay) in scenarios {
            _ = try? await web.evaluateJavaScript(script)
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        }
        try await Task.sleep(for: .seconds(1.5))
        let result = try await web.evaluateJavaScript(check) as? String ?? ""
        
        XCTAssertTrue(result.contains("\"count\":1"), result)
        XCTAssertTrue(result.contains("\"opacity\":\"1\""), result)
        // 最初の画面から先へ進めること
        _ = try? await web.evaluateJavaScript("document.querySelector('.step:not([hidden]) [data-next]').click()")
        try await Task.sleep(for: .seconds(1.2))
        let after = try await web.evaluateJavaScript(check) as? String ?? ""
        
        XCTAssertTrue(after.contains("\"count\":1") && after.contains("\"opacity\":\"1\""), after)
        window.close()
    }
}
