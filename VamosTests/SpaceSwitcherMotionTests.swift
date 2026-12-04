import AppKit
import Testing
@testable import Vamos

/// サイドバーの最下部の印も、上の中身が滑るのと同じ長さで滑らかに移る
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct SpaceSwitcherMotionTests {
    @Test func 切り替えると印の濃さと大きさが滑らかに移る() async throws {
        let browser = Browser(state: .initial())
        let first = browser.state.activeSpaceID
        let second = browser.createSpace(name: "Two", color: "#e8664a", profileID: browser.state.profiles[0].id)
        browser.switchSpace(first)
        let view = browser.windowView
        let switcher = SpaceSwitcher(browser: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 46), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        switcher.frame = window.contentView!.bounds
        window.contentView!.addSubview(switcher)
        window.orderBack(nil)
        switcher.render()
        #expect(switcher.emphases == [1, 0], "初めて置いたときに動いた")

        browser.switchSpace(second)
        switcher.render()
        if !Theme.reduceMotion {
            // 一度に変わらず、出発点から 0.32 秒かけて移る（時刻を渡して進める。混んでいても揺れない）
            #expect(switcher.emphases == [1, 0], "一度に変わった")
            let start = CACurrentMediaTime() + 100
            switcher.advanceAnimations(to: start)
            #expect(switcher.emphases == [1, 0])
            switcher.advanceAnimations(to: start + 0.08)
            let middle = switcher.emphases
            #expect(middle[0] > 0 && middle[0] < 1 && middle[1] > 0 && middle[1] < 1, "途中の値がない：\(middle)")
            #expect(middle[1] > 0.5, "初めに速く動かない（上の中身の滑りと同じ速さの変化）：\(middle)")
            switcher.advanceAnimations(to: start + 0.33)
        }
        #expect(switcher.emphases == [0, 1], "終わりの値に落ち着かない：\(switcher.emphases)")

        // 並びが変わって別の Space の印になったときは動かさない
        browser.deleteSpace(first)
        switcher.render()
        #expect(switcher.emphases == [1])
    }

    @Test func 速さの変化は端で0と1() {
        #expect(abs(SpaceSwitcherEase.value(0)) < 1e-6)
        #expect(abs(SpaceSwitcherEase.value(1) - 1) < 1e-6)
        #expect(SpaceSwitcherEase.value(0.3) > 0.6, "初めに速く動き、終わりにゆっくりになる")
    }

    @Test func 今のSpaceの印はいつも真ん中() throws {
        let browser = Browser(state: .initial())
        let first = browser.state.activeSpaceID
        let profile = browser.state.profiles[0].id
        let ids = [first] + (1..<12).map { browser.createSpace(name: "S\($0)", color: "#e8664a", profileID: profile) }
        browser.switchSpace(first)
        let switcher = SpaceSwitcher(browser: browser.windowView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 46), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        switcher.frame = window.contentView!.bounds
        window.contentView!.addSubview(switcher)
        for id in [first, ids[1], ids[6], ids[11], first] {
            browser.switchSpace(id)
            switcher.render()
            let offset = try #require(switcher.activeOffset)
            #expect(abs(offset) <= 1, "今の Space の印が真ん中にない：\(offset)")
        }
        browser.switchSpace(ids[6])
        switcher.render()
        window.appearance = NSAppearance(named: .aqua)
        ExtensionsUITests.render(switcher, "switcher-centered")
        // 窓の幅が変わっても真ん中のまま
        switcher.frame.size.width = 320
        switcher.layoutSubtreeIfNeeded()
        #expect(abs(try #require(switcher.activeOffset)) <= 1)
    }
}
