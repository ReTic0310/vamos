import Foundation
import Testing
@testable import Vamos

struct SpaceThemeTests {
    @Test func 一色なら前と同じ地() {
        #expect(SpacePalette.make(colors: ["#e59bc0"], dark: true) == SpacePalette.make(base: "#e59bc0", dark: true))
    }

    @Test func 複数の色はその順のグラデーション() {
        let palette = SpacePalette.make(colors: ["#e59bc0", "#79b8de", "#6fe39a"], dark: false)
        #expect(palette.stops.count == 3)
        #expect(palette.locations == [0, 0.5, 1])
        #expect(palette.stops[0] == SpacePalette.make(base: "#e59bc0", dark: false).solid)
    }

    @Test func 前の版の状態は既定の配色で読める() throws {
        let state = BrowserState.initial()
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state.spaces[0])) as! [String: Any]
        json.removeValue(forKey: "theme")
        let space = try JSONDecoder().decode(Space.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(space.theme == nil)
        #expect(MainWindowController.isDark(space.theme ?? SpaceTheme(), systemDark: true))
        #expect(!MainWindowController.isDark(SpaceTheme(mode: .light), systemDark: true))
    }
}

struct CurrentTabSuggestionTests {
    @Test @MainActor func URLを押すと今のタブと最近のタブ() {
        let browser = Browser(state: .initial())
        let a = browser.openTab(url: URL(string: "https://a.example/")!, origin: .user, select: true)
        let b = browser.openTab(url: URL(string: "https://b.example/")!, origin: .user, select: true)
        let context = CommandBarModel.Context(state: browser.state, spaceID: browser.state.activeSpaceID, selectedTabID: b, actions: [])
        let rows = CommandBarModel.currentTab(context)
        #expect(rows.first?.kind == .showItem(b))
        #expect(rows.contains { $0.kind == .switchTab(a) })
    }
}

struct NestedFolderTests {
    @Test @MainActor func フォルダの中にフォルダ() {
        let browser = Browser(state: .initial())
        let outer = browser.createFolder()
        let inner = browser.createFolder(parent: outer)
        #expect(browser.activeSpace.pinned.folder(outer)?.children.contains { $0.id == inner } == true)
    }
}
