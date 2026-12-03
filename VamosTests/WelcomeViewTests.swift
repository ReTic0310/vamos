import AppKit
import Testing
import WebKit
@testable import Vamos

/// はじめの案内：「次へ」「戻る」を連打しても、いつも画面が 1 つだけ出ていて先へ進める
/// （守る不具合：古い「前の画面を隠す」予約が、あとから出した画面を隠してしまう）
@MainActor @Suite(.timeLimit(.minutes(1)))
struct WelcomeViewTests {
    /// 見えている画面の数と、その画面のボタンの見え方。
    /// 隠れた窓では WebKit が CSS のアニメーションを止めるので、終わらせてから調べる
    private static let check = """
        document.getAnimations().filter(a => a.effect?.getComputedTiming().iterations !== Infinity).forEach(a => a.finish());
        const shown = [...document.querySelectorAll('.step')].filter(s => !s.hidden);
        const s = shown[0];
        const b = s && s.querySelector('[data-next], [data-finish]');
        return JSON.stringify({ count: shown.length, step: s && s.dataset.step, body: document.body.dataset.step,
          opacity: b ? getComputedStyle(b).opacity : null, inert: s ? s.inert : null });
        """

    /// 案内の切り替えの予約（260ms）より後に置いた予約が来るまで待つ。タイマーは期限の順に動くので、
    /// これが来た時点で、それまでの予約はすべて済んでいる
    private static let settle = "await new Promise(r => setTimeout(r, 400));"

    private struct Result: Decodable {
        var count: Int
        var step: String?
        var body: String?
        var opacity: String?
        var inert: Bool?
    }

    private func state(_ web: WKWebView) async throws -> Result {
        let json = try #require(try await runJS(web, Self.settle + Self.check) as? String)
        return try JSONDecoder().decode(Result.self, from: Data(json.utf8))
    }

    @Test func 戻る次へを連打しても画面が1つ残る() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 780), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = WelcomeView(currentColor: "#e8664a", isDefaultBrowser: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        window.orderBack(nil)
        let web = try #require(view.subviews.compactMap { $0 as? WKWebView }.first)
        // 読み込みが済むまで待つ（ボタンに手が届く状態）
        let ready = await waitUntil(timeout: .seconds(15)) {
            (try? await web.evaluateJavaScript("document.readyState === 'complete' && !!document.querySelector('.back')") as? Bool) == true
        }
        try #require(ready)
        // 幕開けは requestAnimationFrame で始まり、ウィンドウが画面に見えていないと（別のデスクトップ、全画面のアプリの裏）
        // 描画が止まって来ない。試験ではここで幕を開けておく（同じクラスを付けるだけ）
        _ = try? await web.evaluateJavaScript("document.body.classList.add('opened'); true")

        // いろいろな速さで連打する（同期で一気に、少しずつ間を空けて）。間合いはページの中で取る
        let next = "document.querySelector('.step:not([hidden]) [data-next]')?.click();"
        let back = "document.querySelector('.back').click();"
        let gap = { (ms: Int) in "await new Promise(r => setTimeout(r, \(ms)));" }
        let scenario = [
            "for (let i = 0; i < 4; i++) \(next) for (let i = 0; i < 9; i++) \(back)",
            next, gap(100), back, gap(50), next, gap(150), back, gap(120), back, gap(270), back, gap(100), back, gap(1000),
            // 次へのすぐあとに戻る（古い「前の画面を隠す」予約が、戻った画面を隠してしまう間合い）
            next, gap(20), back,
            "return true;",
        ].joined(separator: "\n")
        _ = try await runJS(web, scenario, timeoutMS: 10_000)

        let result = try await state(web)
        #expect(result.count == 1, "\(result)")
        #expect(result.opacity == "1", "\(result)")
        #expect(result.inert == false, "\(result)")
        #expect(result.step == result.body, "\(result)")
        // 最初の画面から先へ進めること
        _ = try await runJS(web, next + "return true;")
        let after = try await state(web)
        #expect(after.count == 1 && after.opacity == "1", "\(after)")
        #expect(after.step != result.step, "\(after)")
    }
}
