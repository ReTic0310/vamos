import Foundation
import Testing
@testable import Vamos

@MainActor
struct HistoryTests {
    let profile = UUID()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func url(_ s: String) -> URL { URL(string: s)! }

    @Test func 重みは30日の半減期で減る() {
        let store = HistoryStore(file: nil)
        store.record(profileID: profile, url: url("https://a.example/"), title: "A", weight: HistoryWeight.typed, at: t0)
        let entry = store.all(profileID: profile)[0]
        #expect(abs(entry.decayedScore(at: t0.addingTimeInterval(30 * 86400)) - 2.5) < 0.0001)
        // 30 日後にもう一度：2.5 + 1
        store.record(profileID: profile, url: url("https://a.example/"), title: nil, weight: HistoryWeight.link, at: t0.addingTimeInterval(30 * 86400))
        #expect(abs(store.all(profileID: profile)[0].score - 3.5) < 0.0001)
        #expect(store.all(profileID: profile)[0].title == "A")
    }

    @Test func httpとhttps以外は記録しない_プロファイルごとに分ける() {
        let store = HistoryStore(file: nil)
        store.record(profileID: profile, url: url("about:blank"), title: nil, weight: 1, at: t0)
        store.record(profileID: profile, url: url("file:///etc/hosts"), title: nil, weight: 1, at: t0)
        store.record(profileID: UUID(), url: url("https://other.example/"), title: nil, weight: 1, at: t0)
        #expect(store.all(profileID: profile).isEmpty)
    }

    @Test func ファイルに書いて読み戻せる_1年より古いものは消える() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "vamos-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "history.sqlite")
        do {
            let store = HistoryStore(file: file, now: t0)
            store.record(profileID: profile, url: url("https://old.example/"), title: "Old", weight: 1, at: t0)
            store.record(profileID: profile, url: url("https://new.example/"), title: "New", weight: 1, at: t0.addingTimeInterval(390 * 86400))
            store.updateTitle(profileID: profile, url: url("https://new.example/"), title: "新しい")
            store.flush()
        }
        // 古さは今と一番新しい訪問の早いほう（ここでは 390 日目）から測る
        let reopened = HistoryStore(file: file, now: t0.addingTimeInterval(400 * 86400))
        let entries = reopened.all(profileID: profile)
        #expect(entries.map(\.title) == ["新しい"])
        #expect(entries.first?.host == "new.example")
        reopened.clear(profileID: profile, source: .user)
        reopened.flush()
        #expect(HistoryStore(file: file, now: t0).all(profileID: profile).isEmpty)
    }

    /// 壊れた history.sqlite のせいで、履歴がずっと記録されなくなってはいけない。壊れたものは脇へ残して作り直す
    @Test func 壊れた履歴ファイルは脇へ残して作り直す() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "vamos-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "history.sqlite")
        let garbage = Data(repeating: 0x5A, count: 8192)
        try garbage.write(to: file)
        do {
            let store = HistoryStore(file: file, now: t0)
            store.record(profileID: profile, url: url("https://after.example/"), title: "直したあと", weight: 1, at: t0)
            store.flush()
        }
        #expect(HistoryStore(file: file, now: t0).all(profileID: profile).map(\.title) == ["直したあと"])
        let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("history.broken-") }
        #expect(try kept.map { try Data(contentsOf: $0) } == [garbage])
    }

    @Test func インライン補完はホスト名の先頭に一致する重みの高いサイト() {
        let entries = [
            HistoryEntry(url: url("https://github.com/a"), host: "github.com", title: "", score: 3, lastVisit: t0),
            HistoryEntry(url: url("https://github.com/b"), host: "github.com", title: "", score: 3, lastVisit: t0),
            HistoryEntry(url: url("https://gitlab.com/"), host: "gitlab.com", title: "", score: 5, lastVisit: t0),
            HistoryEntry(url: url("https://www.google.com/"), host: "google.com", title: "", score: 1, lastVisit: t0),
        ]
        #expect(CommandBarModel.completion(for: "git", history: entries, now: t0) == "github.com")
        #expect(CommandBarModel.completion(for: "gitl", history: entries, now: t0) == "gitlab.com")
        #expect(CommandBarModel.completion(for: "www.goo", history: entries, now: t0) == "google.com")
        #expect(CommandBarModel.completion(for: "GOO", history: entries, now: t0) == "google.com")
        #expect(CommandBarModel.completion(for: "git hub", history: entries, now: t0) == nil)
        #expect(CommandBarModel.completion(for: "github.com/", history: entries, now: t0) == nil)
        #expect(CommandBarModel.completion(for: "github.com", history: entries, now: t0) == nil)
        #expect(CommandBarModel.completion(for: "zzz", history: entries, now: t0) == nil)
    }

    @Test func 履歴は候補の操作の後に重みの高い順で出る_補完のサイトは先頭() {
        let state = BrowserState.initial()
        let entries = [
            HistoryEntry(url: url("https://docs.swift.org/x"), host: "docs.swift.org", title: "Swift の資料", score: 1, lastVisit: t0),
            HistoryEntry(url: url("https://swift.org/"), host: "swift.org", title: "Swift", score: 9, lastVisit: t0),
        ]
        var context = CommandBarModel.Context(state: state, spaceID: state.activeSpaceID, selectedTabID: nil, actions: [], history: entries, now: t0)
        let rows = CommandBarModel.suggestions(for: "swift", context)
        let urls = rows.compactMap { $0.url?.absoluteString }
        #expect(urls.firstIndex(of: "https://swift.org/")! < urls.firstIndex(of: "https://docs.swift.org/x")!)
        context.inlineHost = "swift.org"
        let completed = CommandBarModel.suggestions(for: "sw", context)
        #expect(completed.first?.kind == .open(url("https://swift.org/")))
    }

    @Test func 入力が空のときは最近のタブの後に最近見たページ() {
        let state = BrowserState.initial()
        let entries = [
            HistoryEntry(url: url("https://a.example/"), host: "a.example", title: "A", score: 1, lastVisit: t0),
            HistoryEntry(url: url("https://b.example/"), host: "b.example", title: "B", score: 1, lastVisit: t0.addingTimeInterval(60)),
        ]
        let context = CommandBarModel.Context(state: state, spaceID: state.activeSpaceID, selectedTabID: nil, actions: [], history: entries, now: t0)
        #expect(CommandBarModel.suggestions(for: "", context).map(\.title) == ["B", "A"])
    }
}
