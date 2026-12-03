import Foundation
import Testing
@testable import Vamos

struct CommandBarModelTests {
    private func tab(_ title: String, _ url: String, saved: Bool = false, at seconds: Double = 0) -> Tab {
        Tab(id: UUID(), url: URL(string: url)!, title: title, customTitle: nil, savedURL: saved ? URL(string: url)! : nil, lastActiveAt: Date(timeIntervalSince1970: seconds))
    }

    private func context(tabs: [Tab] = [], pinned: [Tab] = [], favorites: [Tab] = [], actions: [CommandBarModel.Action] = [], suggestions: [String] = []) -> CommandBarModel.Context {
        var state = BrowserState.initial()
        state.spaces[0].tabs = tabs
        state.spaces[0].pinned = pinned.map(Node.tab)
        state.profiles[0].favorites = favorites
        return .init(state: state, spaceID: state.spaces[0].id, selectedTabID: nil, actions: actions, suggestions: suggestions)
    }

    @Test func 空のときは最近使ったタブを新しい順に() {
        let a = tab("A", "https://a.com/", at: 1), b = tab("B", "https://b.com/", at: 2)
        let rows = CommandBarModel.suggestions(for: "", context(tabs: [a, b]))
        #expect(rows.map(\.title) == ["B", "A"])
        #expect(rows.first?.isOpenTab == true)
    }

    @Test func URLの行_検索の行_タブ_ピン留め_操作_検索候補の順() {
        let rows = CommandBarModel.suggestions(for: "git", context(
            tabs: [tab("GitHub", "https://github.com/")],
            pinned: [tab("Git docs", "https://git-scm.com/", saved: true)],
            actions: [.init(id: "x", title: "git の操作")],
            suggestions: ["git", "github copilot"]
        ))
        #expect(rows.map(\.title) == ["git", "GitHub で検索", "GitHub", "Git docs", "git の操作"])
        if case .search = rows[0].kind {} else { Issue.record("先頭は検索の行") }
    }

    @Test func URLとして解釈できる入力は先頭にURLの行() {
        let rows = CommandBarModel.suggestions(for: "example.com", context())
        #expect(rows.first?.kind == .open(URL(string: "https://example.com")!))
        if case .search = rows[1].kind {} else { Issue.record("2 行目は検索") }
    }

    /// `file:` などのローカルのパスは、検索の行を出さない（Enter で検索エンジンへ送らない）
    @Test func 読み込まないスキームの入力には検索の行を出さない() {
        for input in ["file:///Users/tao/Documents/a.pdf", "javascript:alert(1)"] {
            let rows = CommandBarModel.suggestions(for: input, context())
            #expect(!rows.contains { if case .search = $0.kind { true } else { false } }, "\(input)")
            #expect(!rows.contains { if case .open = $0.kind { true } else { false } }, "\(input)")
        }
    }

    /// スキームのないローカルのパスも、検索の行・URL の行・検索候補の取得を出さない。「語:」で始まる検索と空白を含むものは検索の行を出す。
    /// 7c59096 のレビュー（M2）で、空白を含むローカルのパスと `file:` で始まる入力も出さないようにした（元は「file: too large」を検索の例にしていた）
    @Test func ローカルのパスには検索の行を出さず_語とコロンの検索には出す() {
        func hasSearch(_ input: String) -> Bool {
            CommandBarModel.suggestions(for: input, context()).contains { if case .search = $0.kind { true } else { false } }
        }
        for input in ["/Users/tao/Documents/a.pdf", "~/Desktop/x", "~", "/Users/tao/Library/Application Support/Vamos", "~/Documents/確定申告 2025.pdf",
                      "file: too large", "file:/Users/tao/My File.pdf"] {
            #expect(!hasSearch(input), "\(input)")
            #expect(!CommandBarModel.suggestions(for: input, context()).contains { if case .open = $0.kind { true } else { false } }, "\(input)")
            #expect(CommandBarModel.suggestURL(for: input, engine: .google) == nil, "\(input)")
        }
        for input in ["about: python", "data: 2024 report", "javascript:void(0) とは", "/r/apple subreddit"] {
            #expect(hasSearch(input), "\(input)")
            #expect(CommandBarModel.suggestURL(for: input, engine: .google) != nil, "\(input)")
        }
    }

    @Test func 上限は5行で_同じURLは先のものだけ() {
        let tabs = (0..<6).map { tab("Doc \($0)", "https://doc.com/\($0)") }
        let pinned = [tab("Doc 0 pinned", "https://doc.com/0", saved: true)]
        let rows = CommandBarModel.suggestions(for: "doc", context(tabs: tabs, pinned: pinned))
        #expect(rows.count == 5)
        #expect(rows.filter { $0.url?.absoluteString == "https://doc.com/0" }.count == 1)
    }

    @Test func すべての語が題名かURLに含まれるものだけ() {
        let rows = CommandBarModel.suggestions(for: "hub co", context(tabs: [tab("GitHub", "https://github.com/"), tab("Hub", "https://hub.example/")]))
        #expect(rows.filter(\.isOpenTab).map(\.title) == ["GitHub"])
    }

    @Test func 検索候補は入力と同じ語を除き4件まで() {
        let rows = CommandBarModel.suggestions(for: "abc", context(suggestions: ["abc", "1", "2", "3", "4", "5"]))
        #expect(rows.map(\.title) == ["abc", "1", "2", "3", "4"])
    }

    @Test func サイト内検索の名前の一致() {
        #expect(SiteSearch.match("yt")?.name == "YouTube")
        #expect(SiteSearch.match("you")?.name == "YouTube")
        #expect(SiteSearch.match("x")?.name == "X")
        #expect(SiteSearch.match("y") == nil) // 1 文字は完全一致だけ
        #expect(SiteSearch.match("go")?.name == "Google") // 重なるときは表の上
        #expect(SiteSearch.match("地図")?.name == "Google マップ")
        #expect(SiteSearch.match("im")?.name == "Google 画像")
    }

    @Test func サイト内検索のモードでは入力と候補だけ() {
        let site = SiteSearch.match("yt")!
        let rows = CommandBarModel.siteSuggestions(site, "cat", suggestions: ["cat", "cat video"])
        #expect(rows.map(\.title) == ["cat", "cat video"])
        #expect(site.url(for: "猫 動画")?.absoluteString == "https://www.youtube.com/results?search_query=%E7%8C%AB%20%E5%8B%95%E7%94%BB")
    }

    @Test func URLを短くする() {
        #expect(CommandBarModel.shortURL(URL(string: "https://www.example.com/")!) == "example.com")
        let long = CommandBarModel.shortURL(URL(string: "https://example.com/a/very/long/path/that/keeps/going/on/and/on")!)
        #expect(long.count == 40)
        #expect(long.contains("…"))
    }

    @Test func 検索候補の応答を読む() {
        #expect(CommandBarModel.parseSuggestions(Data(#"["q",["q1","q2"]]"#.utf8)) == ["q1", "q2"])
        #expect(CommandBarModel.parseSuggestions(Data("x".utf8)).isEmpty)
        #expect(CommandBarModel.suggestURL(for: "a b", engine: .duckDuckGo)?.absoluteString == "https://duckduckgo.com/ac/?type=list&q=a%20b")
    }
}
