import Testing
import Foundation
@testable import Vamos

/// Chrome からの取り込み（9.12）：ブックマーク・テーマカラー・拡大率。パスワードとサイトの許可は読まない
struct ChromeImportTests {
    static func bookmark(_ name: String, _ url: String) -> String { #"{ "type": "url", "name": "\#(name)", "url": "\#(url)" }"# }
    static func folder(_ name: String, _ children: [String]) -> String { #"{ "type": "folder", "name": "\#(name)", "children": [\#(children.joined(separator: ","))] }"# }

    /// バーに 10 件（うち 1 件はブックマークレット、1 件はフォルダ）、その他に 1 件、モバイルは空
    static let bookmarksJSON: String = {
        var bar = (1...8).map { bookmark("B\($0)", "https://b\($0).example.com/") }
        bar.insert(bookmark("Bookmarklet", "javascript:alert(1)"), at: 2)
        bar.append(folder("仕事", [bookmark("Docs", "https://docs.example.com/"), folder("中", [bookmark("Deep", "https://deep.example.com/")])]))
        bar.append(bookmark("B10", "https://b10.example.com/"))
        return #"{ "roots": { "bookmark_bar": { "type": "folder", "children": [\#(bar.joined(separator: ","))] }, "other": { "type": "folder", "children": [\#(bookmark("O1", "https://o1.example.com/"))] }, "synced": { "type": "folder", "children": [] } } }"#
    }()

    static func titles(_ items: [ArcImport.Item]) -> [String] {
        items.map { item in
            switch item.kind {
            case .tab(_, let title, _): title
            case .folder(let name, _): "[" + name + "]"
            }
        }
    }

    @Test func ブックマークバーは8件までピン留めにし残りはフォルダへ() throws {
        let roots = ChromeImport.bookmarks(Data(Self.bookmarksJSON.utf8))
        // ブックマークレット（javascript:）は取り込まない
        #expect(roots.bar.count == 10)
        #expect(!Self.titles(roots.bar).contains("Bookmarklet"))
        let profile = ChromeImport.ImportedProfile(directory: "Default", name: "個人", color: nil, bookmarkBar: roots.bar, other: roots.other, mobile: roots.mobile, zoom: [:])
        let pinned = profile.pinned
        #expect(Self.titles(pinned) == ["B1", "B2", "B3", "B4", "B5", "B6", "B7", "B8", "[ブックマークバー]", "[その他のブックマーク]"])
        guard case .folder(_, let rest) = pinned[8].kind else { Issue.record("フォルダでない"); return }
        #expect(Self.titles(rest) == ["[仕事]", "B10"])
        // フォルダの入れ子は保つ
        guard case .folder(_, let work) = rest[0].kind, case .folder(_, let inner) = work[1].kind else { Issue.record("入れ子が崩れた"); return }
        #expect(Self.titles(inner) == ["Deep"])
        #expect(profile.bookmarkCount == 12)
    }

    @Test func 少なければフォルダを作らない() {
        let json = #"{ "roots": { "bookmark_bar": { "children": [\#(Self.bookmark("A", "https://a.example.com/"))] }, "other": { "children": [] } } }"#
        let roots = ChromeImport.bookmarks(Data(json.utf8))
        let profile = ChromeImport.ImportedProfile(directory: "Default", name: "x", color: nil, bookmarkBar: roots.bar, other: roots.other, mobile: roots.mobile, zoom: [:])
        #expect(Self.titles(profile.pinned) == ["A"])
    }

    @Test func 壊れたブックマークでも止まらない() {
        for json in ["", "[]", #"{ "roots": 3 }"#, #"{ "roots": { "bookmark_bar": { "children": [1, "x", null, { "type": "url" }] } } }"#] {
            let roots = ChromeImport.bookmarks(Data(json.utf8))
            #expect(roots.bar.isEmpty && roots.other.isEmpty && roots.mobile.isEmpty, "\(json)")
        }
        // 深すぎる入れ子は途中で切る
        var deep = Self.bookmark("leaf", "https://leaf.example.com/")
        for i in 0..<200 { deep = Self.folder("f\(i)", [deep]) }
        let roots = ChromeImport.bookmarks(Data(#"{ "roots": { "bookmark_bar": { "children": [\#(deep)] } } }"#.utf8))
        #expect(ArcImport.countTabs(roots.bar) == 0)
        #expect(ArcImport.countFolders(roots.bar) <= ArcImport.maxDepth + 1)
    }

    @Test func テーマカラーは自分で選んだ色を先に() {
        // ARGB の符号つき整数（Chrome の Local State の profile_color_seed の形）
        #expect(ChromeImport.hex(argb: NSNumber(value: -5715974)) == "#a8c7fa")
        #expect(ChromeImport.hex(argb: NSNumber(value: 0x00FF0000)) == nil, "透明")
        #expect(ChromeImport.hex(argb: NSNumber(value: true)) == nil)
        #expect(ChromeImport.hex(argb: NSNumber(value: 1.5)) == nil)
        #expect(ChromeImport.hex(argb: "red") == nil)
        let info: [String: Any] = ["profile_color_seed": NSNumber(value: -5715974), "profile_highlight_color": NSNumber(value: -14737376)]
        #expect(ChromeImport.color(info: info, preferences: nil) == "#a8c7fa")
        let chosen: [String: Any] = ["browser": ["theme": ["user_color": NSNumber(value: Int32(bitPattern: 0xFF34A853))]]]
        #expect(ChromeImport.color(info: info, preferences: chosen) == "#34a853")
        #expect(ChromeImport.color(info: ["profile_highlight_color": NSNumber(value: -14737376)], preferences: nil) == "#1f2020")
        #expect(ChromeImport.color(info: [:], preferences: nil) == nil)
    }

    @Test func 拡大率は倍率にしてVamosの段に寄せる() {
        let level110 = log(1.1) / log(1.2)
        let prefs: [String: Any] = ["partition": ["per_host_zoom_levels": [
            "x": [
                "news.example.com": ["last_modified": "1", "zoom_level": NSNumber(value: level110)],
                "Old.Example.com": NSNumber(value: -1.0),   // 古い形（数だけ）。小文字にそろえる
                "docs.example.com": NSNumber(value: 0.0),   // 100% は持たない
                "bad host": NSNumber(value: 1.0),
                "huge.example.com": NSNumber(value: 1e9),
            ],
            "y": ["plain.example.com": NSNumber(value: -1.0)],
        ]]]
        let zoom = ChromeImport.zoom(prefs)
        #expect(zoom == ["news.example.com": 1.1, "old.example.com": 0.833, "plain.example.com": 0.833])
    }

    @Test func プロファイルはChromeの並びと名前で() {
        let localState = #"{ "profile": { "profiles_order": ["Profile 2", "Default"], "info_cache": { "Default": { "name": "個人", "profile_color_seed": -5715974 }, "Profile 2": { "name": "  仕事  " } } } }"#
        let result = ChromeImport.parse(localState: Data(localState.utf8), files: [
            "Default": (Data(Self.bookmarksJSON.utf8), nil),
            "Profile 2": (nil, Data("{}".utf8)),
            "Profile 9": (nil, Data("{}".utf8)),
        ])
        #expect(result.profiles.map(\.directory) == ["Profile 2", "Default", "Profile 9"])
        #expect(result.profiles.map(\.name) == ["仕事", "個人", "Profile 9"])
        #expect(result.profiles[1].color == "#a8c7fa")
        #expect(result.bookmarkCount == 12)
    }

    @MainActor
    @Test func 取り込みはプロファイルごとにSpaceを足し拡大率は上書きしない() {
        let browser = Browser(state: .initial())
        let main = browser.state.profiles[0].id
        browser.setZoom(1.5, profileID: main, host: "news.example.com")
        let roots = ChromeImport.bookmarks(Data(Self.bookmarksJSON.utf8))
        let result = ChromeImport.Result(profiles: [
            .init(directory: "Default", name: "個人", color: "#a8c7fa", bookmarkBar: roots.bar, other: roots.other, mobile: [],
                  zoom: ["news.example.com": 1.1, "plain.example.com": 1.25]),
            .init(directory: "Profile 2", name: "仕事", color: nil, bookmarkBar: [], other: [], mobile: [], zoom: [:]),
        ])
        let before = browser.state.spaces.count
        let created = browser.importChrome(result)
        #expect(created.count == 2)
        #expect(browser.state.spaces.count == before + 2)
        let spaces = browser.state.spaces.suffix(2)
        #expect(spaces.map(\.name) == ["個人", "仕事"])
        #expect(spaces.first?.color == "#a8c7fa")
        #expect(spaces.first?.profileID == main)
        #expect(spaces.first?.pinned.count == 10)
        #expect(spaces.last?.color == ArcImport.fallbackColor)
        #expect(browser.state.profiles.map(\.name).last == "仕事")
        #expect(spaces.last?.profileID == browser.state.profiles.last?.id)
        // 覚えていた拡大率は変えず、まだのサイトだけ足す
        #expect(browser.state.profiles[0].zoom == ["news.example.com": 1.5, "plain.example.com": 1.25])
        #expect(browser.state.activeSpaceID == created.first)
        // もう一度取り込んでも重ねない
        #expect(browser.importChrome(result).isEmpty)
        #expect(browser.state.spaces.count == before + 2)
        #expect(browser.state.profiles.count == 2)
    }

    @MainActor
    @Test func プロファイルが1つならSpaceの名前はChrome() {
        let browser = Browser(state: .initial())
        browser.importChrome(.init(profiles: [.init(directory: "Default", name: "個人", color: nil, bookmarkBar: [], other: [], mobile: [], zoom: [:])]))
        #expect(browser.state.spaces.last?.name == "Chrome")
    }

    /// フォルダから読む：Local State に載っているプロファイルと Default だけ。パスワード（Login Data）は開かない
    @Test func フォルダから読みパスワードのファイルに触れない() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "VamosChromeTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: folder) }
        for directory in ["Default", "Profile 1", "System Profile"] {
            try fm.createDirectory(at: folder.appending(path: directory), withIntermediateDirectories: true)
        }
        try Data(#"{ "profile": { "info_cache": { "Default": { "name": "個人" }, "Profile 1": { "name": "仕事" } } } }"#.utf8).write(to: folder.appending(path: "Local State"))
        try Data(Self.bookmarksJSON.utf8).write(to: folder.appending(path: "Default/Bookmarks"))
        try Data("{}".utf8).write(to: folder.appending(path: "Profile 1/Preferences"))
        try Data("{}".utf8).write(to: folder.appending(path: "System Profile/Preferences"))
        // 読めないようにしたパスワードのファイル。開こうとしても取り込みは続く
        let login = folder.appending(path: "Default/Login Data")
        try Data("secret".utf8).write(to: login)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: login.path(percentEncoded: false))
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: login.path(percentEncoded: false)) }
        let (result, histories) = AppDelegate.readChrome(folder, since: .distantPast)
        #expect(result.profiles.map(\.directory) == ["Default", "Profile 1"])
        #expect(result.bookmarkCount == 12)
        #expect(histories.isEmpty)
    }
}
