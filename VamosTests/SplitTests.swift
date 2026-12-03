import AppKit
import Testing
@testable import Vamos

/// 分割（F-20、9.13）
@MainActor
struct SplitTests {
    let url = URL(string: "https://example.com/")!

    private func makeBrowser() -> Browser {
        let browser = Browser(state: .initial())
        var t = Date(timeIntervalSince1970: 1_800_000_000)
        browser.now = { t += 1; return t }
        return browser
    }

    @Test func 並べると右が対象になり表示される() {
        let browser = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        #expect(browser.makeSplit(left: a, right: b))
        let split = try! #require(browser.displayedSplit)
        #expect(split.leftTabID == a && split.rightTabID == b)
        #expect(split.activeSide == .right)
        #expect(browser.selectedTabID == b)
        // 同じタブどうしは並べない
        #expect(!browser.makeSplit(left: a, right: a))
    }

    @Test func 片方を選ぶとその側が対象になる() {
        let browser = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        let c = browser.openTab(url: url, origin: .user, select: true)
        browser.makeSplit(left: a, right: b)
        browser.selectTab(a)
        #expect(browser.displayedSplit?.activeSide == .left)
        // 組の外のタブを選ぶと 1 枚の表示に戻る（組は残る）
        browser.selectTab(c)
        #expect(browser.displayedSplit == nil)
        #expect(browser.activeSpace.split != nil)
        browser.selectTab(b)
        #expect(browser.displayedSplit?.activeSide == .right)
    }

    @Test func 直前に見ていたタブと並べる() {
        let browser = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        #expect(browser.splitWithPrevious())
        #expect(browser.activeSpace.split?.leftTabID == a)
        #expect(browser.activeSpace.split?.rightTabID == b)
    }

    @Test func 対象の側を閉じると残った側を全幅で出す() {
        let browser = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        _ = browser.openTab(url: url, origin: .user, select: true)
        browser.makeSplit(left: a, right: b)
        browser.closeTab(b)
        #expect(browser.activeSpace.split == nil)
        #expect(browser.selectedTabID == a)
    }

    @Test func 解くと両方残る() {
        let browser = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        browser.makeSplit(left: a, right: b)
        browser.unsplit()
        #expect(browser.activeSpace.split == nil)
        #expect(Set(browser.activeSpace.tabs.map(\.id)) == [a, b])
        #expect(browser.selectedTabID == b)
    }

    @Test func 別のSpaceへ移すと解ける() {
        let browser = makeBrowser()
        let home = browser.state.activeSpaceID
        let other = browser.createSpace(name: "仕事", color: "#3366FF", profileID: browser.state.profiles[0].id)
        browser.switchSpace(home)
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        browser.makeSplit(left: a, right: b)
        browser.move(a, to: .space(other))
        #expect(browser.activeSpace.split == nil)
    }

    @Test func 比率は端に寄りすぎない() {
        let browser = makeBrowser()
        let a = browser.openTab(url: url, origin: .user, select: true)
        let b = browser.openTab(url: url, origin: .user, select: true)
        browser.makeSplit(left: a, right: b)
        browser.setSplitRatio(0.05)
        #expect(browser.activeSpace.split?.ratio == 0.2)
        browser.setSplitRatio(0.6)
        #expect(browser.activeSpace.split?.ratio == 0.6)
    }

    /// 1 枚で出していたタブを分割の板へ載せ替えたあと、板の外し忘れで消さない（右の板が空になっていた）
    @Test func 一枚から分割へ移っても中身が残る() {
        let container = WebContainerView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let left = NSView(), right = NSView()
        container.show(right)
        let split = SplitContentView(left: left, right: right)
        container.show(split)
        #expect(right.superview != nil && right.isDescendant(of: split))
        #expect(left.isDescendant(of: split))
        // 分割を解いて 1 枚へ戻す
        container.show(right)
        #expect(right.superview != nil && !right.isDescendant(of: split))
        #expect(split.superview == nil)
    }
}
