import Foundation
import SQLite3
import Testing
@testable import Vamos

/// Arc（Chromium）の履歴の取り込み（9.12）。合成した History を使う（実際の利用者のデータは使わない）
struct ArcHistoryTests {
    private static let epochOffset: Double = 11_644_473_600
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func chromium(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 + epochOffset) * 1_000_000) }

    /// Chromium と同じ形の `urls` 表を持つ History を作る
    private func makeHistory(_ rows: [(url: String, title: String?, visits: Int, typed: Int, last: Date, hidden: Int)]) throws -> (folder: URL, file: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vamos-arc-history-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "History")
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(db) }
        let schema = """
        CREATE TABLE urls(id INTEGER PRIMARY KEY AUTOINCREMENT, url LONGVARCHAR, title LONGVARCHAR, visit_count INTEGER DEFAULT 0 NOT NULL,
        typed_count INTEGER DEFAULT 0 NOT NULL, last_visit_time INTEGER NOT NULL, hidden INTEGER DEFAULT 0 NOT NULL);
        CREATE TABLE visits(id INTEGER PRIMARY KEY, url INTEGER NOT NULL, visit_time INTEGER NOT NULL);
        """
        guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            var statement: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO urls(url, title, visit_count, typed_count, last_visit_time, hidden) VALUES (?, ?, ?, ?, ?, ?)", -1, &statement, nil)
            sqlite3_bind_text(statement, 1, row.url, -1, transient)
            if let title = row.title { sqlite3_bind_text(statement, 2, title, -1, transient) } else { sqlite3_bind_null(statement, 2) }
            sqlite3_bind_int64(statement, 3, Int64(row.visits))
            sqlite3_bind_int64(statement, 4, Int64(row.typed))
            sqlite3_bind_int64(statement, 5, Self.chromium(row.last))
            sqlite3_bind_int64(statement, 6, Int64(row.hidden))
            sqlite3_step(statement)
            sqlite3_finalize(statement)
        }
        return (folder, file)
    }

    @Test func 新しい順にhttpとhttpsの見えるページだけを1年分読み重なりを除く() throws {
        let day: TimeInterval = 86400
        let (folder, file) = try makeHistory([
            ("https://a.example/", "A", 5, 2, now.addingTimeInterval(-1 * day), 0),
            ("https://b.example/page", nil, 1, 0, now.addingTimeInterval(-2 * day), 0),
            ("https://hidden.example/", "隠れた", 3, 0, now.addingTimeInterval(-1 * day), 1),
            ("https://old.example/", "古い", 9, 9, now.addingTimeInterval(-400 * day), 0),
            ("chrome://settings/", "設定", 4, 4, now.addingTimeInterval(-1 * day), 0),
            ("file:///Users/x/a.txt", "ファイル", 1, 0, now.addingTimeInterval(-1 * day), 0),
            ("https://a.example/", "A の重なり", 1, 0, now.addingTimeInterval(-3 * day), 0),
            ("http://c.example/", "C", 200, 50, now.addingTimeInterval(-10 * day), 0),
        ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let before = try Data(contentsOf: file)
        let entries = ArcHistory.read(file, since: now.addingTimeInterval(-HistoryStore.retention))
        #expect(entries.map(\.url.absoluteString) == ["https://a.example/", "https://b.example/page", "http://c.example/"])
        #expect(entries.map(\.title) == ["A", "", "C"])
        #expect(entries.map(\.host) == ["a.example", "b.example", "c.example"])
        #expect(abs(entries[0].lastVisit.timeIntervalSince(now.addingTimeInterval(-day))) < 0.001)
        // 打ち込んだ 2 回は「コマンドバーから」、残り 3 回は「リンクから」。多いものは上限で止める
        #expect(entries[0].score == 2 * HistoryWeight.typed + 3 * HistoryWeight.link)
        #expect(entries[1].score == HistoryWeight.link)
        #expect(entries[2].score == 100)
        // 元のファイルには書かない（写しを読む）
        #expect(try Data(contentsOf: file) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["History"])
    }

    @Test func 上限の数だけ新しいものから読む() throws {
        let rows = (0..<50).map { i in
            (url: "https://site\(i).example/", title: Optional("\(i)"), visits: 1, typed: 0, last: now.addingTimeInterval(TimeInterval(-i * 60)), hidden: 0)
        }
        let (folder, file) = try makeHistory(rows)
        defer { try? FileManager.default.removeItem(at: folder) }
        let entries = ArcHistory.read(file, since: now.addingTimeInterval(-86400), limit: 10)
        #expect(entries.map(\.title) == (0..<10).map(String.init))
    }

    @Test func 読めないファイルは空で返す() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "vamos-arc-history-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let garbage = folder.appending(path: "History")
        try Data(repeating: 0x41, count: 4096).write(to: garbage)
        #expect(ArcHistory.read(garbage, since: .distantPast).isEmpty)
        #expect(ArcHistory.read(folder.appending(path: "missing"), since: .distantPast).isEmpty)
        // 形の違う SQLite（urls 表がない）
        let (other, file) = try makeHistory([])
        defer { try? FileManager.default.removeItem(at: other) }
        var db: OpaquePointer?
        sqlite3_open(file.path, &db)
        sqlite3_exec(db, "DROP TABLE urls", nil, nil, nil)
        sqlite3_close(db)
        #expect(ArcHistory.read(file, since: .distantPast).isEmpty)
    }

    @MainActor
    @Test func 履歴は混ぜても重ならず何度混ぜても同じ() {
        let store = HistoryStore(file: nil)
        let profile = UUID()
        let url = URL(string: "https://a.example/")!
        store.record(profileID: profile, url: url, title: "いまの題名", weight: HistoryWeight.link, at: now)
        let imported = [
            HistoryEntry(url: url, host: "a.example", title: "Arc の古い題名", score: 20, lastVisit: now.addingTimeInterval(-3600)),
            HistoryEntry(url: URL(string: "https://b.example/")!, host: "b.example", title: "B", score: 3, lastVisit: now.addingTimeInterval(-7200)),
            HistoryEntry(url: URL(string: "ftp://c.example/")!, host: "c.example", title: "C", score: 3, lastVisit: now),
        ]
        #expect(store.merge(profileID: profile, entries: imported) == 1)
        let first = store.all(profileID: profile)
        #expect(Set(first.map(\.url.absoluteString)) == ["https://a.example/", "https://b.example/"])
        let a = first.first { $0.url == url }
        // 新しい方の題名と時刻、重みは大きい方を残す
        #expect(a?.title == "いまの題名")
        #expect(a?.lastVisit == now)
        #expect((a?.score ?? 0) > HistoryWeight.link)
        #expect(store.merge(profileID: profile, entries: imported) == 0)
        #expect(store.all(profileID: profile).sorted { $0.url.absoluteString < $1.url.absoluteString } == first.sorted { $0.url.absoluteString < $1.url.absoluteString })
    }

    /// Arc（Chromium）の「パスワードをエクスポート」の CSV。Android の行は Web のオリジンがないので飛ばす
    @Test func ArcとChromeの書き出したCSVを読める() throws {
        let csv = "name,url,username,password,note\r\n"
            + "example.com,https://example.com/login,me@example.com,\"p,a\"\"ss\",\r\n"
            + "sub.example.org,https://sub.example.org/,,secret,\"複数行の\nメモ\"\r\n"
            + "app,android://hash@com.example.app/,u,pw,\r\n"
            + "空,https://empty.example/,u,,\r\n"
        let parsed = try PasswordCSV.parse(csv)
        #expect(parsed.items.map(\.password) == ["p,a\"ss", "secret", "pw"])
        #expect(parsed.items.map(\.username) == ["me@example.com", "", "u"])
        #expect(parsed.items.map { $0.origin?.description } == ["https://example.com", "https://sub.example.org", nil])
        #expect(parsed.skipped == 1)
    }
}

/// 利用者の実際の Arc の写しで、取り込みの数を確かめる（既定では動かさない）。
/// `TEST_RUNNER_VAMOS_ARC_AUDIT=1` のときだけ、`~/Library/Containers/com.reticlab.vamos/Data/tmp/arc-audit/` に置いた
/// `StorableSidebar.json`・`Local State`・`Default/History` の写しを読む。数だけを出し、名前・URL・題名は出さない
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VAMOS_ARC_AUDIT"] == "1"))
struct ArcAuditTests {
    @Test func 実際のArcの写しを取り込める() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "arc-audit", directoryHint: .isDirectory)
        let sidebar = try Data(contentsOf: folder.appending(path: "StorableSidebar.json"))
        let localState = try? Data(contentsOf: folder.appending(path: "Local State"))
        let result = try ArcImport.parse(sidebar, localState: localState)
        let pinnedPerSpace = result.spaces.map { ArcImport.countTabs($0.pinned) }
        let topLevel = result.spaces.map(\.pinned.count)
        let named = result.customProfiles.filter { result.displayName($0) != $0 }.count
        let history = ArcHistory.read(folder.appending(path: "Default/History"), since: Date().addingTimeInterval(-HistoryStore.retention))
        let counts = "spaces=\(result.spaces.count) pinned=\(result.pinnedCount) pinnedPerSpace=\(pinnedPerSpace) topLevel=\(topLevel) folders=\(result.folderCount)"
              + " today=\(result.todayCount) favorites=\(result.favoriteCount) customProfiles=\(result.customProfiles.count) named=\(named)"
              + " themed=\(result.spaces.filter { $0.theme != nil }.count) gradients=\(result.spaces.filter { !($0.theme?.extra.isEmpty ?? true) }.count)"
              + " icons=\(result.spaces.filter { $0.icon != nil }.count) history=\(history.count)"
        // 数だけを、写しと同じ場所へ書く（テストの出力はログに残らないため）。写しと一緒に消す
        print("ARC-AUDIT " + counts)
        try Data(counts.utf8).write(to: folder.appending(path: "counts.txt"))
        #expect(!result.spaces.isEmpty)
        #expect(named == result.customProfiles.count)
        await MainActor.run {
            let browser = Browser(state: .initial())
            let created = browser.importArc(result)
            #expect(created.count == result.spaces.count)
            #expect(browser.importArc(result).isEmpty)
        }
    }
}
