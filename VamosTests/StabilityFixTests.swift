import AppKit
import CryptoKit
import Foundation
import Testing
import WebKit
@testable import Vamos

/// 安定性の監査の直しの確かめ（StabilityAuditTests の再現に足りないところ）
@MainActor @Suite(.serialized)
struct StabilityFixTests {
    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "VamosStabilityFix-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    // MARK: - 保存の間隔（13 章）

    /// 題名・URL だけの変更は長く待ってまとめ、構造の変更が来たら 0.5 秒へ早める
    @Test func 題名だけの変更は長く待ち_構造の変更が来たら早める() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = StateStore(directory: directory)
        var state = BrowserState.initial()
        state.spaces[0].name = "題名"
        store.scheduleSave(state, change: .content)
        try await Task.sleep(for: .seconds(1.2))
        store.waitForWrites()
        #expect(!FileManager.default.fileExists(atPath: store.stateURL.path), "題名だけの変更を 1 秒で書いた")
        #expect(store.hasPendingSave)
        // 構造の変更：0.5 秒後に、そのときの最新を書く
        state.spaces[0].name = "構造"
        store.scheduleSave(state, change: .structure)
        #expect(await waitUntil(timeout: .seconds(5)) { FileManager.default.fileExists(atPath: store.stateURL.path) })
        store.waitForWrites()
        #expect(StateStore(directory: directory).load().state.spaces[0].name == "構造")
        #expect(!store.hasPendingSave)
    }

    /// 終了・スリープの前（saveNow）は、待っている題名の変更も同期で書き切る
    @Test func 終了とスリープの前は待っている題名の変更も書き切る() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory)
        let id = session.browser.openTab(url: URL(string: "about:blank#a")!, origin: .user, select: true)
        session.store.saveNow(session.browser.state)
        session.browser.pageTitleChanged(id, title: "未読 (3)")
        #expect(session.store.hasPendingSave)
        session.saveEverything()
        #expect(!session.store.hasPendingSave)
        #expect(StateStore(directory: directory).load().state.tab(id)?.title == "未読 (3)")
        session.runtime.discard([id], removeSavedState: true)
    }

    /// Browser は題名と URL の変更を `.content`、ほかを `.structure` として保存を頼む
    @Test func 題名とURLの変更は内容の変更として保存を頼む() {
        let browser = Browser(state: .initial())
        var changes: [StateChange] = []
        browser.persist = { _, change in changes.append(change) }
        let id = browser.openTab(url: URL(string: "about:blank#a")!, origin: .user, select: true)
        browser.pageTitleChanged(id, title: "新しい題名")
        browser.pageCommitted(id, url: URL(string: "https://example.com/")!)
        browser.closeTab(id)
        #expect(changes == [.structure, .content, .content, .structure])
    }

    // MARK: - 分割の板（9.13）

    /// 分割を出していないあいだは、窓が分割の板を持たない（板が閉じたタブの WebView を持ち続けない）
    @Test func 分割を解いたら窓は分割の板を手放す() async throws {
        try #require(SecureEnclave.isAvailable)
        let h = try StabilityAuditTests.Harness()
        defer { h.tearDown() }
        let a = h.manager.controllers[0]
        let x = a.model.openTab(url: URL(string: "about:blank#l")!, origin: .user, select: true)
        let y = a.model.openTab(url: URL(string: "about:blank#r")!, origin: .user, select: true)
        #expect(a.model.makeSplit(left: x, right: y))
        #expect(a.holdsSplitContent)
        a.model.unsplit()
        #expect(!a.holdsSplitContent)
    }

    /// 手放した古い WebView の移動の知らせは、同じタブの新しい WebView の URL を書き換えない
    @Test func 手放した古いWebViewの知らせはタブを動かさない() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = await f.openLoaded(select: false)
        let old = try #require(f.runtime.webView(for: id))
        f.runtime.discard([id], removeSavedState: false)
        // 委譲先は外れている
        #expect(old.navigationDelegate == nil && old.uiDelegate == nil)
        let fresh = try #require(f.runtime.view(for: id)).webView
        _ = await waitUntil { !fresh.isLoading }
        f.runtime.webView(old, didCommit: nil)
        f.runtime.webViewWebContentProcessDidTerminate(old)
        #expect(f.browser.state.tab(id)?.url.host() != "zombie.example")
        #expect(f.runtime.webView(for: id) === fresh, "古い WebView の知らせで新しい WebView を外した")
    }

    // MARK: - 履歴の索引（9.3）

    /// 索引で引いた履歴の候補・最近見たページ・インライン補完は、前の作り（全件を探す）と同じ
    @Test func 履歴の索引は前の作りと同じ候補と補完を出す() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var history = PerformanceTests.history(3_000, now: now)
        history += [
            HistoryEntry(url: URL(string: "https://Example.COM/Ünïcode")!, host: "example.com", title: "ÄÖÜ Größe ＡＢＣ", score: 3, lastVisit: now),
            HistoryEntry(url: URL(string: "https://jp.example/%E8%A8%98%E4%BA%8B")!, host: "jp.example", title: "がぎぐ 記事 カタカナ", score: 2, lastVisit: now),
            HistoryEntry(url: URL(string: "https://same.example/a")!, host: "same.example", title: "同点 A", score: 1, lastVisit: now),
            HistoryEntry(url: URL(string: "https://same.example/b")!, host: "same.example", title: "同点 B", score: 1, lastVisit: now),
        ]
        let search = HistorySearch(entries: history, now: { now })
        #expect(await waitUntil { search.isReady })
        func reference(_ query: String, in history: [HistoryEntry]) -> [URL] {
            let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            return history.filter { entry in
                let haystack = (entry.title + " " + entry.url.absoluteString).lowercased()
                return words.allSatisfy { haystack.contains($0) }
            }.sorted { a, b in
                let x = a.decayedScore(at: now), y = b.decayedScore(at: now)
                return x != y ? x > y : a.url.absoluteString < b.url.absoluteString
            }.prefix(6).map(\.url)
        }
        func check(_ history: [HistoryEntry], _ label: String) {
            for query in ["exam", "記事 99", "größe", "ａｂｃ", "がぎ", "%e8", "同点", "HOST12 articles", "zzz", "example.com/ü", "記事 1 title"] {
                let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
                #expect(search.matches(words, limit: 6, now: now)?.map(\.url) == reference(query, in: history), "\(label): \(query)")
            }
            for input in ["h", "host1", "host12", "www.host2", "same", "jp", "zzz", "host299.example.com"] {
                #expect(search.completion(for: input) == CommandBarModel.completion(for: input, history: history, now: now), "\(label): \(input)")
            }
            let recent = CommandBarModel.top(10, of: history, by: { $0.lastVisit.timeIntervalSinceReferenceDate }) { _ in true }
            #expect(search.recent(limit: 10, excluding: nil)?.map(\.lastVisit) == recent.map(\.lastVisit), "\(label)")
        }
        check(history, "作った直後")

        // あとから記録・消したものも重ねて引く
        var changed = history
        let added = HistoryEntry(url: URL(string: "https://newhost.example/exam")!, host: "newhost.example", title: "新しい exam", score: 50, lastVisit: now)
        changed.append(added)
        search.upsert(added)
        if let i = changed.firstIndex(where: { $0.host == "host12.example.com" }) {
            var boosted = changed[i]
            boosted.score = 1_000
            changed[i] = boosted
            search.upsert(boosted)
        }
        let gone = changed.removeFirst()
        search.remove(gone.url)
        check(changed, "重ねたあと")
        #expect(search.completion(for: "newh") == "newhost.example")
    }

    /// 10 万件の履歴で、索引ができたあとの 1 文字ごとのメインの時間（Debug で 16ms 未満）
    @Test func 履歴10万件で索引ができたあとは打つたびの時間が短い() async throws {
        let now = Date()
        let history = PerformanceTests.history(100_000, now: now)
        let browser = Browser(state: StabilityAuditTests.state(tabs: 150))
        browser.updateSettings { $0.suggestions = false }
        let dir = tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let favicons = FaviconStore(directory: dir)
        let window = offscreenWindow()
        defer { window.close() }
        let search = HistorySearch(entries: history)
        #expect(await waitUntil(timeout: .seconds(60)) { search.isReady })
        var bar: CommandBarView?
        let open = await StabilityAuditTests.measure("command bar open with ready index (100000 history)", runs: 5) {
            bar?.removeFromSuperview()
            let view = CommandBarView(browser: browser.windowView, favicons: favicons, search: search, mode: .newTab)
            view.frame = window.contentView!.bounds
            window.contentView!.addSubview(view)
            view.focus()
            bar = view
        }
        let view = try #require(bar)
        func find(_ v: NSView) -> NSTextField? {
            if let f = v as? NSTextField, f.accessibilityIdentifier() == "commandBar.field" { return f }
            return v.subviews.lazy.compactMap(find).first
        }
        let field = try #require(find(view))
        let editor = try #require(field.currentEditor() as? NSTextView)
        var perKey: [Double] = []
        for character in "host12" {
            let start = ContinuousClock.now
            editor.insertText(String(character), replacementRange: editor.selectedRange())
            perKey.append(StabilityAuditTests.ms(ContinuousClock.now - start))
            await Task.yield()
        }
        StabilityAuditTests.log("[stability] command bar 100000 history (ready index): open \(String(format: "%.1f", open)) ms, keystrokes \(perKey.map { String(format: "%.1f", $0) }.joined(separator: ", ")) ms")
        // インライン補完は前と同じ（打った続きをホスト名で埋める）
        #expect(field.stringValue.hasPrefix("host12"))
        #expect(field.stringValue == "host12" + String((CommandBarModel.completion(for: "host12", history: history, now: Date()) ?? "host12").dropFirst(6)))
        let median = perKey.sorted()[perKey.count / 2]
        #expect(open < 16)
        #expect(median < 16, "索引があっても 1 文字ごとにメインを \(String(format: "%.1f", median)) ms 使う")
    }
}
