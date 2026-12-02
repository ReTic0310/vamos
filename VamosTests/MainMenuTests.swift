import AppKit
import Testing
@testable import Vamos

/// メニューの動作は文字列のセレクタで書くので、名前を違えてもコンパイルは通り、項目がいつも灰色になるだけになる。
/// どの項目も、レスポンダチェーンのどこかに受け手がいることを確かめる。
@MainActor
struct MainMenuTests {
    /// 動作を受け取る相手（レスポンダチェーンに並ぶもの）
    private let responders: [NSObject.Type] = [
        AppDelegate.self, MainWindowController.self, NSApplication.self, NSWindow.self,
        NSTextView.self, VamosWebView.self, TabView.self,
    ]

    private func items(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in [item] + (item.submenu.map(items) ?? []) }
    }

    @Test func どの項目にも受け手がいる() {
        let menu = MainMenu.make()
        // サブメニューの見出しには AppKit が submenuAction: を付けるので除く
        let actions = items(menu).filter { $0.submenu == nil }.compactMap(\.action)
        #expect(actions.count > 30)
        let orphans = actions.filter { action in !responders.contains { $0.instancesRespond(to: action) } }
        #expect(orphans.map(NSStringFromSelector).isEmpty)
    }

    @Test func ショートカットが重ならない() {
        let keys = items(MainMenu.make())
            .filter { !$0.keyEquivalent.isEmpty }
            .map { "\($0.keyEquivalentModifierMask.rawValue)-\($0.keyEquivalent)" }
        #expect(Set(keys).count == keys.count)
    }
}
