import AppKit
import Foundation
import Testing
import WebKit
@testable import Vamos

/// 速さの見張り。測った値を出し、余裕を大きく取った上限を超えたら落とす（遅い機械や並行実行でも揺れないように）。
/// メインを長く占めると、並んで動く WebKit のテストが待ちくたびれるので、測る合間と重い準備の途中でメインを譲る
@MainActor
struct PerformanceTests {
    /// 中央値（ミリ秒）
    static func measure(_ label: String, runs: Int = 5, _ body: () throws -> Void) async rethrows -> Double {
        var samples: [Double] = []
        for _ in 0..<runs {
            await Task.yield()
            let start = ContinuousClock.now
            try body()
            let elapsed = ContinuousClock.now - start
            samples.append(Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000)
        }
        let median = samples.sorted()[samples.count / 2]
        log("[perf] \(label): \(String(format: "%.2f", median)) ms")
        return median
    }

    /// 測った値を一時フォルダの vamos-perf.log に足す（テストの宿主の標準出力は xcodebuild に出ないため）
    static func log(_ line: String) {
        let url = FileManager.default.temporaryDirectory.appending(path: "vamos-perf.log")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    /// 今のプロセスの物理メモリ（phys_footprint、MB）
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// タブを n 個（Space 10 個に分け、ピン留めのフォルダも入れる）
    static func bigState(tabs n: Int) -> BrowserState {
        var state = BrowserState.initial()
        let profileID = state.profiles[0].id
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func tab(_ i: Int) -> Tab {
            Tab(id: UUID(), url: URL(string: "https://site\(i % 500).example/path/\(i)?q=\(i)")!, title: "ページの題名 \(i) — Example",
                customTitle: nil, savedURL: nil, lastActiveAt: date.addingTimeInterval(Double(i)))
        }
        state.spaces = (0..<10).map { s in
            let per = n / 10
            let folders: [Node] = (0..<5).map { f in
                .folder(Folder(id: UUID(), name: "フォルダ \(f)", isOpen: f % 2 == 0, children: (0..<4).map { .tab(tab(s * 1000 + f * 10 + $0)) }))
            }
            return Space(id: UUID(), name: "Space \(s)", color: "#3366ff", profileID: profileID, pinned: folders,
                         tabs: (0..<per).map { tab(s * per + $0) }, selectedTabID: nil, split: nil)
        }
        state.activeSpaceID = state.spaces[0].id
        state.archive = (0..<1000).map { ArchivedTab(url: URL(string: "https://old\($0).example/")!, title: "閉じた \($0)", spaceID: state.spaces[0].id, archivedAt: date, closedByUser: true) }
        return state
    }

    static func history(_ n: Int, now: Date) -> [HistoryEntry] {
        (0..<n).map { i in
            let host = "host\(i % 3000).example\(i % 7 == 0 ? ".jp" : ".com")"
            let url = URL(string: "https://\(host)/articles/\(i)/some-long-slug-for-the-page-\(i)")!
            return HistoryEntry(url: url, host: host, title: "記事 \(i) の題名 Example Article Title", score: Double(i % 13) + 0.25,
                                lastVisit: now.addingTimeInterval(-Double(i) * 60))
        }
    }

    /// 10 万件の履歴のファイルを作る。途中でメインを譲る
    static func makeHistoryFile(_ file: URL, profile: UUID, now: Date) async {
        let store = HistoryStore(file: file, now: now)
        for (i, entry) in history(100_000, now: now).enumerated() {
            store.record(profileID: profile, url: entry.url, title: entry.title, weight: 1, at: entry.lastVisit)
            if i % 2_000 == 0 { await Task.yield() }
        }
        store.flush()
    }

    @Test func 状態の保存_1千と1万のタブ() async throws {
        for n in [1_000, 10_000] {
            let state = Self.bigState(tabs: n)
            var data = Data()
            let encode = try await Self.measure("state encode \(n) tabs") { data = try StateCoding.encoder().encode(state) }
            let decode = try await Self.measure("state decode \(n) tabs (\(data.count / 1024) KB)") {
                _ = try StateMigration.decode(data) { _ in }
            }
            #expect(encode < Double(n) * 0.2)
            #expect(decode < Double(n) * 0.3)
        }
    }

    /// 保存の予約が来たとき、メインで待つ時間（エンコードは書き込みのキューで行う）
    @Test func 状態の保存でメインを止めない_1万のタブ() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosPerfSave-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = StateStore(directory: dir)
        let state = Self.bigState(tabs: 10_000)
        let main = await Self.measure("state save main-thread cost 10k tabs") {
            store.scheduleSave(state)
            store.flush(sync: false)
        }
        store.waitForWrites()
        #expect(try StateMigration.decode(Data(contentsOf: store.stateURL)) { _ in } == state)
        #expect(main < 20)
    }

    @Test func コマンドバーの候補_10万件の履歴() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let history = Self.history(100_000, now: now)
        let state = Self.bigState(tabs: 1_000)
        var keys: [CommandBarModel.HistoryKey] = []
        let index = await Self.measure("history keys 100k (once per command bar)", runs: 3) { keys = history.map(CommandBarModel.historyKey) }
        let context = CommandBarModel.Context(state: state, spaceID: state.activeSpaceID, selectedTabID: nil, actions: [], history: history, historyKeys: keys, now: now)
        var rows: [Suggestion] = []
        let typed = await Self.measure("suggestions 100k history ('exam')") { rows = CommandBarModel.suggestions(for: "exam", context) }
        #expect(rows.count == CommandBarModel.maxRows)
        let words = await Self.measure("suggestions 100k history ('記事 99')") { rows = CommandBarModel.suggestions(for: "記事 99", context) }
        let recent = await Self.measure("recent 100k history") { rows = CommandBarModel.recent(context) }
        let inline = await Self.measure("completion 100k history") { _ = CommandBarModel.completion(for: "host12", history: history, now: now) }
        #expect(typed < 2_000 && words < 2_000 && recent < 1_000 && inline < 1_000 && index < 3_000)
    }

    /// 速くした履歴の候補が、前の作り（全件を小文字にして contains し、重みで並べ替える）と同じ結果になる
    @Test func 履歴の候補は前の作りと同じ() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var history = Self.history(3_000, now: now)
        history += [
            HistoryEntry(url: URL(string: "https://Example.COM/Ünïcode")!, host: "example.com", title: "ÄÖÜ Größe ＡＢＣ", score: 3, lastVisit: now),
            HistoryEntry(url: URL(string: "https://jp.example/%E8%A8%98%E4%BA%8B")!, host: "jp.example", title: "がぎぐ 記事 カタカナ", score: 2, lastVisit: now),
            HistoryEntry(url: URL(string: "https://same.example/a")!, host: "same.example", title: "同点 A", score: 1, lastVisit: now),
            HistoryEntry(url: URL(string: "https://same.example/b")!, host: "same.example", title: "同点 B", score: 1, lastVisit: now),
        ]
        let state = BrowserState.initial()
        let keys = history.map(CommandBarModel.historyKey)
        for query in ["exam", "記事 99", "größe", "ａｂｃ", "がぎ", "%e8", "同点", "HOST12 articles", "zzz", "example.com/ü", "記事 1 title"] {
            let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            let expected = history.filter { entry in
                let haystack = (entry.title + " " + entry.url.absoluteString).lowercased()
                return words.allSatisfy { haystack.contains($0) }
            }.sorted { $0.decayedScore(at: now) > $1.decayedScore(at: now) }.prefix(6).map(\.url)
            for k in [keys, []] {
                let context = CommandBarModel.Context(state: state, spaceID: state.activeSpaceID, selectedTabID: nil, actions: [], history: history, historyKeys: k, now: now)
                let got = CommandBarModel.suggestions(for: query, context).compactMap { row -> URL? in
                    if case .open(let url) = row.kind, row.detail != nil, !(row.detail ?? "").hasPrefix("アーカイブ") { return url }
                    return nil
                }
                #expect(Array(expected.prefix(got.count)) == got, "\(query)")
            }
        }
        // 入力が空のとき：最近見たものから
        let context = CommandBarModel.Context(state: state, spaceID: state.activeSpaceID, selectedTabID: nil, actions: [], history: history, now: now)
        let recent = CommandBarModel.recent(context).compactMap { row -> URL? in if case .open(let url) = row.kind { url } else { nil } }
        let expectedRecent = history.sorted { $0.lastVisit > $1.lastVisit }.prefix(CommandBarModel.maxRows).map(\.url)
        #expect(recent == Array(expectedRecent))
    }

    @Test func 履歴の読み込み_10万件() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosPerfHistory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "history.sqlite")
        let profile = UUID()
        let now = Date()
        await Self.makeHistoryFile(file, profile: profile, now: now)
        let before = Self.footprintMB()
        var kept: HistoryStore? = HistoryStore(file: file, now: now)
        _ = kept?.all(profileID: profile).count
        Self.log("[perf] history 100k in memory: +\(String(format: "%.1f", Self.footprintMB() - before)) MB footprint")
        kept = nil
        var count = 0
        // 起動の道筋で待つのは、ファイルを開くところまで（読み込みは裏で進む）
        var stores: [HistoryStore] = []
        let open = await Self.measure("history init on launch path 100k", runs: 3) { stores.append(HistoryStore(file: file, now: now)) }
        stores.forEach { $0.flush() }
        #expect(open < 1_000)
        let load = await Self.measure("history load 100k (init + first use)", runs: 3) {
            let store = HistoryStore(file: file, now: now)
            count = store.all(profileID: profile).count
        }
        #expect(count == 100_000)
        #expect(load < 10_000)
    }

    /// 起動の道筋（最初の窓を出す前）：状態の読み込み、Browser・TabRuntime・履歴の組み立て。タブ 1 千、履歴 10 万件
    @Test func 起動の道筋_1千のタブと10万件の履歴() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosPerfLaunch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let state = Self.bigState(tabs: 1_000)
        try StateCoding.encoder().encode(state).write(to: dir.appending(path: "state.json"))
        let profile = state.profiles[0].id
        let now = Date()
        await Self.makeHistoryFile(dir.appending(path: "history.sqlite"), profile: profile, now: now)
        var sessions: [AppSession] = []
        let launch = await Self.measure("launch path AppSession 1k tabs + 100k history", runs: 3) {
            sessions.append(AppSession(directory: dir, dataStores: .memory, passwordService: TestKeychain.register("VamosPerfTests")))
        }
        // 裏の読み込みを済ませてから片付ける
        for session in sessions { _ = session.history.all(profileID: profile) }
        #expect(launch < 3_000)
    }

    @Test func サイドバーの描き直し_500のタブ() async {
        let state = Self.bigState(tabs: 5_000)
        let browser = Browser(state: state)
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosPerfIcons-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let favicons = FaviconStore(directory: dir)
        var outline = SidebarOutline(browser: browser.windowView, favicons: favicons)
        let first = await Self.measure("sidebar first render 500 tabs", runs: 5) {
            outline = SidebarOutline(browser: browser.windowView, favicons: favicons)
            outline.frame = NSRect(x: 0, y: 0, width: 240, height: 800)
            outline.render()
        }
        let tabID = browser.activeSpace.tabs[3].id
        var i = 0
        let again = await Self.measure("sidebar re-render after title change", runs: 9) {
            i += 1
            browser.pageTitleChanged(tabID, title: "新しい題名 \(i)")
            outline.render()
        }
        #expect(first < 5_000 && again < 500)
    }

    /// ポインタが動くたびの、重なりの下のページの判定（窓の中の見えているビューと、表示中の WebView 1 つ）
    @Test func ポインタの移動ごとの重なりの判定() async {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = window.contentView!
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosPerfCover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let browser = Browser(state: Self.bigState(tabs: 5_000))
        let sidebar = SidebarView(browser: browser.windowView, favicons: FaviconStore(directory: dir))
        sidebar.frame = NSRect(x: 0, y: 0, width: 240, height: 800)
        content.addSubview(sidebar)
        sidebar.render()
        sidebar.layoutSubtreeIfNeeded()
        let webView = VamosWebView(tabID: UUID(), configuration: WKWebViewConfiguration())
        webView.frame = NSRect(x: 250, y: 0, width: 1000, height: 800)
        content.addSubview(webView)
        var count = 0
        var stack: [NSView] = [content]
        while let view = stack.popLast() { count += 1; stack.append(contentsOf: view.subviews) }
        let event = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 600, y: 400), modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        let cost = await Self.measure("coverage per mouse move (\(count) views), x100") {
            for _ in 0..<100 { VamosWebView.updateCoverage(in: window, event: event) }
        }
        #expect(!webView.isPointerCovered)
        #expect(cost < 500)
        // 上に別の画面が重なれば覆われ、外せば戻る
        let cover = NSView(frame: NSRect(x: 500, y: 300, width: 300, height: 300))
        content.addSubview(cover)
        VamosWebView.updateCoverage(in: window, event: event)
        #expect(webView.isPointerCovered)
        cover.removeFromSuperview()
        VamosWebView.updateCoverage(in: window, event: event)
        #expect(!webView.isPointerCovered)
    }

    @Test func 題名の変更_1万のタブ() async {
        let browser = Browser(state: Self.bigState(tabs: 10_000))
        let tabID = browser.state.spaces[9].tabs.last!.id
        var i = 0
        let change = await Self.measure("pageTitleChanged 10k tabs", runs: 9) {
            i += 1
            browser.pageTitleChanged(tabID, title: "題名 \(i)")
        }
        #expect(change < 500)
    }
}
