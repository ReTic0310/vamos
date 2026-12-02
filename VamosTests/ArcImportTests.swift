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
            "customInfo": { "windowTheme": { "background": { "single": { "_0": { "style": { "color": { "_0": {
              "blendedSingleColor": { "_0": { "color": { "red": 1, "green": 0.5, "blue": 0, "alpha": 1 } } }
            } } } } } } } }
          },
          {
            "id": "S2", "title": "趣味",
            "profile": { "custom": { "_0": { "directoryBasename": "Profile 1" } } },
            "containerIDs": ["pinned", "P2", "unpinned", "U2"],
            "customInfo": { "windowTheme": { "background": { "single": { "_0": { "style": { "color": { "_0": {
              "blendedGradient": { "_0": { "baseColors": [ { "red": 0, "green": 0, "blue": 1 }, { "red": 1, "green": 1, "blue": 1 } ] } }
            } } } } } } } }
          },
          { "id": "S3", "title": "", "containerIDs": ["pinned", "P3"] },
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
          { "id": "T6", "childrenIds": [], "data": { "tab": { "savedURL": "https://unpinned.example.com/", "savedTitle": "取り込まない" } } },
          { "id": "P2", "childrenIds": ["T7"] },
          { "id": "T7", "childrenIds": [], "data": { "tab": { "savedURL": "https://hobby.example.com/", "savedTitle": "Hobby" } } },
          { "id": "U2", "childrenIds": [] },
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

    @Test func ピン留めしていないタブは取り込まない() {
        let urls = result.spaces.flatMap(\.pinned).description
        #expect(!urls.contains("unpinned.example.com"))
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
        // 同じものをもう一度取り込んでも、お気に入りは重ねない
        browser.importArc(result)
        #expect(browser.state.profiles[0].favorites.count == 1)
        #expect(browser.state.profiles.count == 2)
    }
}
