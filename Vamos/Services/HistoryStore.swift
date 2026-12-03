import Foundation
import SQLite3
import os

/// 履歴の 1 行（7.3）。`score` は最終訪問の時点の値で、読むときに減衰を掛ける（9.3）
struct HistoryEntry: Equatable, Sendable {
    var url: URL
    /// `www.` を除いたホスト名（インライン補完に使う）
    var host: String
    var title: String
    var score: Double
    var lastVisit: Date

    static let halfLife: TimeInterval = 30 * 24 * 3600

    /// `score × 2^(−経過日数/30)`
    func decayedScore(at now: Date) -> Double {
        score * pow(2, -max(0, now.timeIntervalSince(lastVisit)) / Self.halfLife)
    }

    static func host(of url: URL) -> String {
        var host = url.host(percentEncoded: true)?.lowercased() ?? ""
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }
}

/// 訪問の重み（9.3）
enum HistoryWeight {
    /// コマンドバーから開いた
    static let typed = 5.0
    /// リンクから
    static let link = 1.0
    /// リダイレクトと再読み込み
    static let minor = 0.25
}

/// 閲覧履歴（F-13、7.3）。プロファイルごとに分ける。
/// 読むのはメモリ上の写しから（コマンドバーの入力のたびに引くため）。書くのは SQLite へ、直列のキューで後から。
/// 起動を待たせないよう、読み込みは裏のキューで始めておき、初めて使うときに受け取る（終わっていなければそこで待つ）
@MainActor
final class HistoryStore {
    /// 保持は最終訪問から 1 年
    static let retention: TimeInterval = 365 * 24 * 3600
    private var entries: [UUID: [String: HistoryEntry]] = [:]
    /// 裏での読み込みを受け取った
    private var isLoaded = false
    private let database: HistoryDatabase?

    /// - Parameter file: `nil` ならメモリの上だけ（テスト用）
    init(file: URL?, now: Date = Date()) {
        database = file.flatMap(HistoryDatabase.init(url:))
        guard let database else {
            isLoaded = true
            return
        }
        database.startLoading(prunedBefore: now.addingTimeInterval(-Self.retention))
    }

    /// 裏での読み込みの結果を受け取る（済んでいなければ待つ）。写しを使う前に必ず呼ぶ
    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        entries = database?.takeLoaded() ?? [:]
    }

    /// 一番上の枠で確定した http・https のページを記録する
    func record(profileID: UUID, url: URL, title: String?, weight: Double, at now: Date = Date()) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        loadIfNeeded()
        let key = url.absoluteString
        var entry = entries[profileID]?[key]
            ?? HistoryEntry(url: url, host: HistoryEntry.host(of: url), title: "", score: 0, lastVisit: now)
        entry.score = entry.decayedScore(at: now) + weight
        entry.lastVisit = now
        if let title, !title.isEmpty { entry.title = title }
        entries[profileID, default: [:]][key] = entry
        database?.upsert(profileID: profileID, entry: entry)
    }

    /// 題名は変わるたびに更新する
    func updateTitle(profileID: UUID, url: URL, title: String) {
        loadIfNeeded()
        let key = url.absoluteString
        guard !title.isEmpty, var entry = entries[profileID]?[key], entry.title != title else { return }
        entry.title = title
        entries[profileID]?[key] = entry
        database?.upsert(profileID: profileID, entry: entry)
    }

    /// そのプロファイルの履歴（順不同）
    func all(profileID: UUID) -> [HistoryEntry] {
        loadIfNeeded()
        return Array((entries[profileID] ?? [:]).values)
    }

    /// 1 件消す（ライブラリの履歴から）
    func remove(profileID: UUID, url: URL) {
        loadIfNeeded()
        guard entries[profileID]?.removeValue(forKey: url.absoluteString) != nil else { return }
        database?.delete(profileID: profileID, url: url)
    }

    func clear(profileID: UUID) {
        loadIfNeeded()
        entries[profileID] = nil
        database?.delete(profileID: profileID)
    }

    /// 書き込みを待つ（終了時）
    func flush() {
        database?.flush()
    }
}

/// SQLite の読み書き。直列のキュー 1 本で行う（7.3）
private final class HistoryDatabase: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Vamos.History")
    private var db: OpaquePointer?
    private let logger = Logger(subsystem: "Vamos", category: "History")
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let version: Int32 = 1

    init?(url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard open(url) else { return nil }
        // 壊れたファイルは開けても読めず、そのままでは履歴がずっと記録されない。脇へ残して作り直す
        if isCorrupt() {
            sqlite3_close(db)
            db = nil
            Self.moveAside(url)
            logger.error("履歴のファイルが壊れていたので、脇へ残して作り直した")
            guard open(url) else { return nil }
        }
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=NORMAL")
        if userVersion() < Self.version {
            exec("""
            CREATE TABLE IF NOT EXISTS urls (
              id INTEGER PRIMARY KEY,
              profile_id TEXT NOT NULL,
              url TEXT NOT NULL,
              host TEXT NOT NULL,
              title TEXT NOT NULL DEFAULT '',
              score REAL NOT NULL DEFAULT 0,
              last_ts REAL NOT NULL,
              UNIQUE(profile_id, url)
            )
            """)
            exec("CREATE INDEX IF NOT EXISTS urls_profile ON urls(profile_id)")
            exec("PRAGMA user_version=\(Self.version)")
        }
    }

    deinit { sqlite3_close(db) }

    private func open(_ url: URL) -> Bool {
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            logger.error("履歴を開けない")
            sqlite3_close(db)
            db = nil
            return false
        }
        return true
    }

    /// データベースとして読めない（`sqlite3_open_v2` は中身を読まないので、ここで確かめる）。
    /// ほかが使用中（BUSY）などは壊れたとみなさない
    private func isCorrupt() -> Bool {
        let code = sqlite3_exec(db, "SELECT count(*) FROM sqlite_master", nil, nil, nil) & 0xFF
        return code == SQLITE_NOTADB || code == SQLITE_CORRUPT
    }

    /// `history.broken-<時刻>.sqlite` へ移す。-wal と -shm も一緒に
    private static func moveAside(_ url: URL) {
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970)
        let base = url.deletingPathExtension().lastPathComponent
        var broken = url.deletingLastPathComponent().appending(path: "\(base).broken-\(stamp).sqlite")
        var n = 2
        while fm.fileExists(atPath: broken.path) {
            broken = url.deletingLastPathComponent().appending(path: "\(base).broken-\(stamp)-\(n).sqlite")
            n += 1
        }
        for suffix in ["", "-wal", "-shm"] {
            let from = URL(fileURLWithPath: url.path + suffix)
            guard fm.fileExists(atPath: from.path) else { continue }
            try? fm.moveItem(at: from, to: URL(fileURLWithPath: broken.path + suffix))
        }
    }

    private func exec(_ sql: String) {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            logger.error("SQL の実行に失敗：\(String(cString: sqlite3_errmsg(self.db)), privacy: .public)")
        }
    }

    private func userVersion() -> Int32 {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int(statement, 0)
    }

    /// 裏での読み込みの結果（キューの上でだけ触る）
    private var loaded: [UUID: [String: HistoryEntry]] = [:]

    /// 古いものを消してから、すべてを読む。キューの上で行い、結果は `takeLoaded` で受け取る
    func startLoading(prunedBefore date: Date) {
        queue.async { [self] in
            pruneOnQueue(before: date)
            var result: [UUID: [String: HistoryEntry]] = [:]
            for (profileID, entry) in loadAllOnQueue() {
                result[profileID, default: [:]][entry.url.absoluteString] = entry
            }
            loaded = result
        }
    }

    /// 読み込みの結果を受け取る。まだ終わっていなければ、終わるまで待つ（同じ直列のキューなので順に並ぶ）
    func takeLoaded() -> [UUID: [String: HistoryEntry]] {
        queue.sync {
            defer { loaded = [:] }
            return loaded
        }
    }

    private func loadAllOnQueue() -> [(UUID, HistoryEntry)] {
        do {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT profile_id, url, host, title, score, last_ts FROM urls", -1, &statement, nil) == SQLITE_OK else { return [] }
            var result: [(UUID, HistoryEntry)] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let profile = sqlite3_column_text(statement, 0).flatMap({ UUID(uuidString: String(cString: $0)) }),
                      let url = sqlite3_column_text(statement, 1).flatMap({ URL(string: String(cString: $0)) }) else { continue }
                let host = sqlite3_column_text(statement, 2).map { String(cString: $0) } ?? ""
                let title = sqlite3_column_text(statement, 3).map { String(cString: $0) } ?? ""
                let entry = HistoryEntry(url: url, host: host, title: title, score: sqlite3_column_double(statement, 4),
                                         lastVisit: Date(timeIntervalSince1970: sqlite3_column_double(statement, 5)))
                result.append((profile, entry))
            }
            return result
        }
    }

    func upsert(profileID: UUID, entry: HistoryEntry) {
        let profile = profileID.uuidString
        queue.async { [self] in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = """
            INSERT INTO urls (profile_id, url, host, title, score, last_ts) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(profile_id, url) DO UPDATE SET host = excluded.host, title = excluded.title, score = excluded.score, last_ts = excluded.last_ts
            """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(statement, 1, profile, -1, Self.transient)
            sqlite3_bind_text(statement, 2, entry.url.absoluteString, -1, Self.transient)
            sqlite3_bind_text(statement, 3, entry.host, -1, Self.transient)
            sqlite3_bind_text(statement, 4, entry.title, -1, Self.transient)
            sqlite3_bind_double(statement, 5, entry.score)
            sqlite3_bind_double(statement, 6, entry.lastVisit.timeIntervalSince1970)
            if sqlite3_step(statement) != SQLITE_DONE {
                logger.error("履歴を書けない：\(String(cString: sqlite3_errmsg(self.db)), privacy: .public)")
            }
        }
    }

    func delete(profileID: UUID) {
        let profile = profileID.uuidString
        queue.async { [self] in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "DELETE FROM urls WHERE profile_id = ?", -1, &statement, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(statement, 1, profile, -1, Self.transient)
            sqlite3_step(statement)
        }
    }

    func delete(profileID: UUID, url: URL) {
        let profile = profileID.uuidString
        let key = url.absoluteString
        queue.async { [self] in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "DELETE FROM urls WHERE profile_id = ? AND url = ?", -1, &statement, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(statement, 1, profile, -1, Self.transient)
            sqlite3_bind_text(statement, 2, key, -1, Self.transient)
            sqlite3_step(statement)
        }
    }

    private func pruneOnQueue(before date: Date) {
        do {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "DELETE FROM urls WHERE last_ts < ?", -1, &statement, nil) == SQLITE_OK else { return }
            sqlite3_bind_double(statement, 1, date.timeIntervalSince1970)
            sqlite3_step(statement)
        }
    }

    func flush() {
        queue.sync {}
    }
}
