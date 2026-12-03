import Foundation
import Testing
@testable import Vamos

/// 合成した `StorableSidebar.json`（実際の利用者のデータは使わない）
private let fixture = """
{
  "sidebar": {
    "containers": [
      { "global": {} },
      {
        "spaces": [
          {
            "id": "S1", "title": "仕事",
            "profile": { "default": {} },
            "containerIDs": ["unpinned", "U1", "pinned", "P1"],
            "customInfo": {
              "iconType": { "icon": "planet" },
              "windowTheme": { "background": { "single": { "_0": {
                "contentOverBackgroundAppearance": "dark", "isVibrant": true,
                "style": { "color": { "_0": {
                  "blendedSingleColor": { "_0": { "color": { "red": 1, "green": 0.5, "blue": 0, "alpha": 1 },
                    "modifiers": { "intensityFactor": 0.4, "noiseFactor": 0.7, "overlay": "plusLighter" } } }
                } } }
              } } } }
            }
          },
          {
            "id": "S2", "title": "趣味",
            "profile": { "custom": { "_0": { "directoryBasename": "Profile 1" } } },
            "containerIDs": ["pinned", "P2", "unpinned", "U2"],
            "customInfo": {
              "iconType": { "emoji_v2": "🎸", "emoji": 127928 },
              "windowTheme": { "background": { "single": { "_0": {
                "contentOverBackgroundAppearance": "light",
                "style": { "color": { "_0": {
                  "blendedGradient": { "_0": {
                    "baseColors": [ { "red": 0, "green": 0, "blue": 1 }, { "red": 1.2, "green": 1, "blue": 1 }, { "red": 0, "green": 1, "blue": 0 }, { "red": 1, "green": 0, "blue": 0 } ],
                    "overlayColors": [], "modifiers": { "intensityFactor": 2, "noiseFactor": -1 } } }
                } } }
              } } } }
            }
          },
          { "id": "S3", "title": "", "containerIDs": ["pinned", "P3"], "customInfo": { "iconType": { "icon": "no-such-symbol-x" } } },
          "壊れた値"
        ],
        "items": [
          "S1",
          { "id": "P1", "childrenIds": ["T1", "F1", "SV1", "BAD"] },
          { "id": "T1", "title": "メール", "childrenIds": [], "data": { "tab": { "savedURL": "https://mail.example.com/", "savedTitle": "Inbox" } } },
          { "id": "F1", "title": "資料", "childrenIds": ["T2", "F2"], "data": { "list": {} } },
          { "id": "T2", "title": null, "childrenIds": [], "data": { "tab": { "savedURL": "https://docs.example.com/a", "savedTitle": "A" } } },
          { "id": "F2", "title": "", "childrenIds": ["T3"], "data": { "list": {} } },
          { "id": "T3", "childrenIds": [], "data": { "tab": { "savedURL": "https://docs.example.com/b", "savedTitle": "" } } },
          { "id": "SV1", "childrenIds": ["T4", "T5"], "data": { "splitView": {} } },
          { "id": "T4", "childrenIds": [], "data": { "tab": { "savedURL": "https://left.example.com/", "savedTitle": "L" } } },
          { "id": "T5", "childrenIds": [], "data": { "tab": { "savedURL": "not a url", "savedTitle": "壊れた URL" } } },
          { "id": "U1", "childrenIds": ["T6"] },
          { "id": "T6", "childrenIds": [], "data": { "tab": { "savedURL": "https://unpinned.example.com/", "savedTitle": "今日のタブ" } } },
          { "id": "P2", "childrenIds": ["T7"] },
          { "id": "T7", "childrenIds": [], "data": { "tab": { "savedURL": "https://hobby.example.com/", "savedTitle": "Hobby" } } },
          { "id": "U2", "childrenIds": ["UF"] },
          { "id": "UF", "title": "今日のフォルダ", "childrenIds": ["T10"], "data": { "list": {} } },
          { "id": "T10", "childrenIds": [], "data": { "tab": { "savedURL": "https://today2.example.com/", "savedTitle": "T2" } } },
          { "id": "P3", "childrenIds": [] },
          { "id": "TOP1", "childrenIds": ["T8", "F3"] },
          { "id": "T8", "childrenIds": [], "data": { "tab": { "savedURL": "https://fav.example.com/", "savedTitle": "Fav" } } },
          { "id": "F3", "title": "お気に入りのフォルダは落とす", "childrenIds": [], "data": { "list": {} } },
          { "id": "TOP2", "childrenIds": ["T9"] },
          { "id": "T9", "childrenIds": [], "data": { "tab": { "savedURL": "https://fav2.example.com/", "savedTitle": "Fav2" } } }
        ],
        "topAppsContainerIDs": [
          { "default": {} }, "TOP1",
          { "custom": { "_0": { "directoryBasename": "Profile 1" } } }, "TOP2"
        ]
      }
    ]
  }
}
"""

private func tab(_ url: String, _ title: String, _ custom: String? = nil) -> ArcImport.Item {
    ArcImport.Item(kind: .tab(url: URL(string: url)!, title: title, customTitle: custom))
}

struct ArcImportTests {
    let result = try! ArcImport.parse(Data(fixture.utf8))

    @Test func Spaceは並び順のまま名前と色とプロファイルを読む() {
        #expect(result.spaces.map(\.name) == ["仕事", "趣味", "Space"])
        #expect(result.spaces.map(\.color) == ["#ff8000", "#0000ff", ArcImport.fallbackColor])
        #expect(result.spaces.map(\.profile) == [nil, "Profile 1", nil])
    }

    @Test func ピン留めはタブとフォルダを入れ子のまま読み分割などは中身を展開する() {
        #expect(result.spaces[0].pinned == [
            tab("https://mail.example.com/", "Inbox", "メール"),
            ArcImport.Item(kind: .folder(name: "資料", children: [
                tab("https://docs.example.com/a", "A"),
                ArcImport.Item(kind: .folder(name: "フォルダ", children: [tab("https://docs.example.com/b", "https://docs.example.com/b")])),
            ])),
            tab("https://left.example.com/", "L"),
        ])
        #expect(result.spaces[1].pinned == [tab("https://hobby.example.com/", "Hobby")])
        #expect(result.pinnedCount == 5)
    }

    @Test func ピン留めしていないタブは今日のタブとして別に読みフォルダは外す() {
        let urls = result.spaces.flatMap(\.pinned).description
        #expect(!urls.contains("unpinned.example.com"))
        #expect(result.spaces[0].today == [tab("https://unpinned.example.com/", "今日のタブ")])
        #expect(result.spaces[1].today == [tab("https://today2.example.com/", "T2")])
        #expect(result.spaces[2].today.isEmpty)
        #expect(result.todayCount == 2)
        #expect(result.folderCount == 2)
    }

    @Test func 配色は単色とグラデーションの色と濃さと粒子と外観を読む() {
        let work = result.spaces[0].theme
        #expect(work?.mode == .dark)
        #expect(work?.extra == [])
        #expect(work?.intensity == 0.4)
        #expect(work?.grain == 0.7)
        // グラデーションは 3 色まで。範囲の外の値（extendedSRGB）と濃さ・粒子は 0〜1 に収める
        let hobby = result.spaces[1].theme
        #expect(result.spaces[1].color == "#0000ff")
        #expect(hobby?.extra == ["#ffffff", "#00ff00"])
        #expect(hobby?.mode == .light)
        #expect(hobby?.intensity == 1)
        #expect(hobby?.grain == 0)
        #expect(result.spaces[2].theme == nil)
    }

    @Test func アイコンはSFSymbolsの名前か別名か絵文字にしなければ付けない() {
        #expect(result.spaces.map(\.icon) == ["symbol:globe.americas.fill", "emoji:🎸", nil])
        let none: (String) -> Bool = { _ in false }
        #expect(ArcImport.icon(["icon": "book"], exists: { $0 == "book.fill" }) == "symbol:book.fill")
        #expect(ArcImport.icon(["icon": "book"], exists: { $0 == "book" || $0 == "book.fill" }) == "symbol:book")
        #expect(ArcImport.icon(["icon": "planet"], exists: { $0 == "globe.americas.fill" }) == "symbol:globe.americas.fill")
        #expect(ArcImport.icon(["icon": "book"], exists: none) == nil)
        #expect(ArcImport.icon(["emoji_v2": ["_0": "👨‍👩‍👧 余り"]], exists: none) == "emoji:👨‍👩‍👧")
        #expect(ArcImport.icon(["emoji": 128512], exists: none) == nil)
        #expect(ArcImport.icon("壊れた値", exists: none) == nil)
    }

    @Test func 中身のない入れ物が先にあっても本当のサイドバーを選ぶ() throws {
        // 実際の Arc では、名前のない Space と少しの項目だけの入れ物が、本物より前に入っていることがある
        let ghost = #"{ "spaces": ["G", { "id": "G", "containerIDs": ["pinned", "GP"] }], "items": [{ "id": "GP", "childrenIds": ["GT"] }, { "id": "GT", "childrenIds": [], "data": { "tab": { "savedURL": "https://ghost.example/" } } }, "x", "y"] }"#
        let json = fixture.replacingOccurrences(of: #"{ "global": {} },"#, with: #"{ "global": {} }, "# + ghost + ",")
        #expect(json != fixture)
        let parsed = try ArcImport.parse(Data(json.utf8))
        #expect(parsed.spaces.map(\.arcID) == ["S1", "S2", "S3"])
        #expect(parsed == result)
    }

    @Test func プロファイルの名前はLocalStateの表示名を使う() throws {
        let localState = #"{ "profile": { "info_cache": { "Default": { "name": "個人" }, "Profile 1": { "name": "仕事用" }, "Profile 9": { "name": "" } } } }"#
        let named = try ArcImport.parse(Data(fixture.utf8), localState: Data(localState.utf8))
        #expect(named.displayName("Profile 1") == "仕事用")
        #expect(named.displayName("Profile 9") == "Profile 9")
        #expect(result.displayName("Profile 1") == "Profile 1")
        #expect(ArcImport.profileNames(Data("壊れた".utf8)).isEmpty)
    }

    @Test func お気に入りはプロファイルごとにタブだけを読む() {
        #expect(result.favorites[nil] == [tab("https://fav.example.com/", "Fav")])
        #expect(result.favorites["Profile 1"] == [tab("https://fav2.example.com/", "Fav2")])
        #expect(result.favoriteCount == 2)
        #expect(result.customProfiles == ["Profile 1"])
    }

    @Test func 別のファイルは読めないと返す() {
        #expect(throws: ArcImport.Failure.notJSON) { try ArcImport.parse(Data("not json".utf8)) }
        #expect(throws: ArcImport.Failure.notSidebar) { try ArcImport.parse(Data(#"{"sidebar":{"containers":[{"global":{}}]}}"#.utf8)) }
    }

    @Test func 循環した入れ子でも止まる() throws {
        let json = """
        {"sidebar":{"containers":[{"spaces":[{"id":"S","title":"x","containerIDs":["pinned","P"]}],
        "items":[{"id":"P","childrenIds":["L"]},{"id":"L","title":"loop","childrenIds":["L"],"data":{"list":{}}}]}]}}
        """
        let result = try ArcImport.parse(Data(json.utf8))
        #expect(result.spaces.count == 1)
    }

    @MainActor
    @Test func 取り込みは追加だけで既定のプロファイルは先頭へほかは新しく作る() {
        let browser = Browser(state: .initial())
        let fixed = Date(timeIntervalSince1970: 1_800_000_000)
        browser.now = { fixed }
        let before = browser.state.spaces.map(\.id)
        let defaultProfile = browser.state.profiles[0].id
        let created = browser.importArc(result)
        #expect(created.count == 3)
        #expect(Array(browser.state.spaces.map(\.id).prefix(before.count)) == before)
        #expect(browser.state.profiles.map(\.name).last == "Profile 1")
        #expect(browser.state.profiles.count == 2)
        let spaces = browser.state.spaces.suffix(3)
        #expect(spaces.map(\.profileID) == [defaultProfile, browser.state.profiles[1].id, defaultProfile])
        #expect(browser.state.profiles[0].favorites.map(\.url.absoluteString) == ["https://fav.example.com/"])
        #expect(browser.state.profiles[1].favorites.map(\.url.absoluteString) == ["https://fav2.example.com/"])
        #expect(browser.state.activeSpaceID == created[0])
        // 配色・アイコン・Arc の ID も移る
        #expect(spaces.map(\.arcID) == ["S1", "S2", "S3"])
        #expect(spaces.first?.theme == result.spaces[0].theme)
        #expect(spaces.first?.icon == "symbol:globe.americas.fill")
        // 今日のタブは保存した URL を持たない開いたタブになる
        #expect(spaces.first?.tabs.map(\.url.absoluteString) == ["https://unpinned.example.com/"])
        #expect(spaces.first?.tabs.first?.savedURL == nil)
        #expect(spaces.first?.tabs.first?.lastActiveAt == fixed)
        // 同じものをもう一度取り込んでも、Space もお気に入りも重ねない
        let spaceCount = browser.state.spaces.count
        #expect(result.spaces.allSatisfy { browser.alreadyImported($0) })
        #expect(browser.importArc(result).isEmpty)
        #expect(browser.state.spaces.count == spaceCount)
        #expect(browser.state.profiles[0].favorites.count == 1)
        #expect(browser.state.profiles.count == 2)
    }

    @MainActor
    @Test func 今日のタブを取り込まないこともできる() {
        let browser = Browser(state: .initial())
        browser.importArc(result, includeToday: false)
        #expect(browser.state.spaces.suffix(3).map(\.tabs.count) == [0, 0, 0])
        #expect(browser.state.spaces.suffix(3).map { ArcImport.countTabs(ArcImportTests.items($0.pinned)) } == [4, 1, 0])
    }

    @MainActor
    @Test func 表示名のプロファイルを作り履歴を混ぜる先を返す() throws {
        let localState = #"{ "profile": { "info_cache": { "Default": { "name": "個人" }, "Profile 1": { "name": "仕事用" } } } }"#
        let named = try ArcImport.parse(Data(fixture.utf8), localState: Data(localState.utf8))
        let browser = Browser(state: .initial())
        browser.importArc(named)
        #expect(browser.state.profiles.map(\.name).last == "仕事用")
        let map = browser.arcProfileDirectories(named)
        #expect(map == ["Default": browser.state.profiles[0].id, "Profile 1": browser.state.profiles[1].id])
        // 同じ名前のプロファイルがあれば、それを使う（作り足さない）
        browser.importArc(named)
        #expect(browser.state.profiles.count == 2)
    }

    /// 比べやすいように、Vamos の項目を Arc の項目の形へ戻す
    static func items(_ nodes: [Node]) -> [ArcImport.Item] {
        nodes.map { node in
            switch node {
            case .tab(let t): ArcImport.Item(kind: .tab(url: t.url, title: t.title, customTitle: t.customTitle))
            case .folder(let f): ArcImport.Item(kind: .folder(name: f.name, children: items(f.children)))
            }
        }
    }
}
