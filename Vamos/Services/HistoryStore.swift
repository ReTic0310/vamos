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
/// 起動を待たせないよう、ファイルの検査と読み込みは裏のキューで行う。終わったらメインで受け取る。
/// 記録（ページの確定・題名）は受け取るまで脇にためて、受け取ってから当てる（メインを止めない）。
/// 読む操作（コマンドバー・ライブラリ）だけは、まだなら終わるまで待つ
@MainActor
final class HistoryStore {
    /// 保持は最終訪問から 1 年
    nonisolated static let retention: TimeInterval = 365 * 24 * 3600
    private var entries: [UUID: [String: HistoryEntry]] = [:]
    /// 裏での読み込みを受け取った
    private var isLoaded = false
    private let database: HistoryDatabase?
    /// 読み込みを受け取る前に来た記録。受け取ったあとに順に当てる
    private var deferred: [() -> Void] = []
    /// 履歴を消したわけ
    enum ClearSource: Sendable {
        /// 利用者が設定の「履歴を消す」を選んだ（外部リンクの振り分けで学んだ内容もすべて消す。9.15）
        case user
        /// プロファイルを消した（そのプロファイルの履歴だけを消す。振り分けの学習は、ほかのプロファイルの分を残す）
        case profileRemoved
    }

    /// プロファイルの履歴を消した（9.15）
    var onClear: ((UUID, ClearSource) -> Void)?
    /// コマンドバーの履歴の索引（プロファイルごと。初めて開いたときに裏で作り、記録のたびに重ねる。9.3）
    private var searches: [UUID: HistorySearch] = [:]

    /// そのプロファイルの履歴の索引
    func search(profileID: UUID) -> HistorySearch {
        if let search = searches[profileID] { return search }
        loadIfNeeded()
        let search = HistorySearch(source: { [weak self] in self?.entries[profileID] ?? [:] })
        searches[profileID] = search
        return search
    }

    /// - Parameter file: `nil` ならメモリの上だけ（テスト用）
    init(file: URL?, now: Date = Date()) {
        database = file.map(HistoryDatabase.init(url:))
        guard let database else {
            isLoaded = true
            return
        }
        // 検査（quick_check と作り直し）と読み込みは裏のキューで。終わったらメインで受け取る
        database.startLoading(now: now, retention: Self.retention) { [weak self] in
            self?.loadIfNeeded()
        }
    }

    /// 裏での読み込みを受け取ったか（テスト用）
    var hasLoaded: Bool { isLoaded }

    /// 裏での読み込みの結果を受け取る（済んでいなければ待つ）。写しを使う前に必ず呼ぶ。
    /// 受け取る前にためた記録を、ここで順に当てる
    private func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true
        entries = database?.takeLoaded() ?? [:]
        let pending = deferred
        deferred = []
        pending.forEach { $0() }
    }

    /// 一番上の枠で確定した http・https のページを記録する。読み込みを受け取る前なら、受け取ってから当てる（待たない）
    func record(profileID: UUID, url: URL, title: String?, weight: Double, at now: Date = Date()) {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        guard isLoaded else {
            deferred.append { [weak self] in self?.record(profileID: profileID, url: url, title: title, weight: weight, at: now) }
            return
        }
        let key = url.absoluteString
        var entry = entries[profileID]?[key]
            ?? HistoryEntry(url: url, host: HistoryEntry.host(of: url), title: "", score: 0, lastVisit: now)
        entry.score = entry.decayedScore(at: now) + weight
        entry.lastVisit = now
        if let title, !title.isEmpty { entry.title = title }
        entries[profileID, default: [:]][key] = entry
        database?.upsert(profileID: profileID, entry: entry)
        searches[profileID]?.upsert(entry)
    }

    /// ほかのブラウザ（Arc）の履歴を混ぜる（9.12）。同じ URL は、新しい方の訪問日時と題名、大きい方の重みにする。
    /// 何度取り込んでも重ならない
    /// - Returns: 新しく加わった数
    @discardableResult
    func merge(profileID: UUID, entries imported: [HistoryEntry]) -> Int {
        loadIfNeeded()
        var added = 0
        var changed: [HistoryEntry] = []
        for entry in imported {
            guard let scheme = entry.url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  entry.score.isFinite, entry.lastVisit.timeIntervalSince1970.isFinite else { continue }
            let key = entry.url.absoluteString
            guard var current = entries[profileID]?[key] else {
                entries[profileID, default: [:]][key] = entry
                changed.append(entry)
                added += 1
                continue
            }
            let before = current
            let newer = entry.lastVisit > current.lastVisit
            let at = max(entry.lastVisit, current.lastVisit)
            current.score = max(current.decayedScore(at: at), entry.decayedScore(at: at))
            current.lastVisit = at
            if (newer || current.title.isEmpty), !entry.title.isEmpty { current.title = entry.title }
            guard current != before else { continue }
            entries[profileID]?[key] = current
            changed.append(current)
        }
        database?.upsertAll(profileID: profileID, entries: changed)
        // 取り込みは数が多いので、1 件ずつ重ねずに索引を裏で作り直す
        if !changed.isEmpty { searches[profileID]?.rebuild() }
        return added
    }

    /// 題名は変わるたびに更新する。読み込みを受け取る前なら、受け取ってから当てる（待たない）
    func updateTitle(profileID: UUID, url: URL, title: String) {
        guard isLoaded else {
            deferred.append { [weak self] in self?.updateTitle(profileID: profileID, url: url, title: title) }
            return
        }
        let key = url.absoluteString
        guard !title.isEmpty, var entry = entries[profileID]?[key], entry.title != title else { return }
        entry.title = title
        entries[profileID]?[key] = entry
        database?.upsert(profileID: profileID, entry: entry)
        searches[profileID]?.upsert(entry)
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
        searches[profileID]?.remove(url)
    }

    func clear(profileID: UUID, source: ClearSource) {
        loadIfNeeded()
        entries[profileID] = nil
        database?.delete(profileID: profileID)
        searches[profileID]?.replaceAll([:])
        onClear?(profileID, source)
    }

    /// 書き込みを待つ（終了時）。ためている記録も書き切る
    func flush() {
        loadIfNeeded()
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

    /// 開いて確かめる処理は、キューに積むだけで待たない（`setUp`）。開けなければ、この起動では何も書かない（`db` が nil）
    init(url: URL) {
        queue.async { [self] in setUp(url) }
    }

    /// ファイルを開き、読めるか・書けるかを確かめ、だめなら作り直す。キューの上で呼ぶ
    private func setUp(_ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var salvaged: [Row] = []
        // 壊れた・読めないファイルは開けても読めず、そのままでは履歴がずっと記録されない。
        // 読める行を拾ってから、-wal と -shm と一緒に脇へ残し、作り直して拾った行を入れる
        func rebuild() {
            closeDatabase()
            let broken = Self.moveAside(url, suffixes: ["", "-wal", "-shm"])
            salvaged = broken.map(Self.salvage) ?? []
            logger.error("履歴のファイルを読めず、脇へ残して作り直した（拾えた行 \(salvaged.count)）")
        }
        // 確かめるのは読み取り専用の接続で（閉じるときに -wal を本体へ書き戻さず、壊れた中身をそのまま残せる）。
        // -shm は読み書きの索引だけなので、まずそれを脇へ残して確かめ直す
        if !Self.isReadable(url) {
            Self.moveAside(url, suffixes: ["-shm"])
            if !Self.isReadable(url) { rebuild() }
        }
        if !open(url) {
            rebuild()
            guard open(url) else { return }
        }
        if !canWrite() {
            closeDatabase()
            Self.moveAside(url, suffixes: ["-shm"])
            if !open(url) || !canWrite() {
                rebuild()
                guard open(url) else { return }
            }
        }
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=NORMAL")
        // 消した行を 0 で上書きする（消した URL がファイルの空きページに残らないように）
        exec("PRAGMA secure_delete=ON")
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
        if !salvaged.isEmpty { insert(salvaged) }
    }

    private func closeDatabase() {
        sqlite3_close(db)
        db = nil
    }

    /// 中身を最後まで読める（`quick_check`）。ファイルがなければ読めるとみなす（新しく作る）。
    /// ほかが使用中（BUSY）も読めるとみなす
    private static func isReadable(_ url: URL) -> Bool {
        guard DurableFile.exists(url) else { return true }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return false }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let prepared = sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &statement, nil) & 0xFF
        if prepared == SQLITE_BUSY || prepared == SQLITE_LOCKED { return true }
        guard prepared == SQLITE_OK else { return false }
        let step = sqlite3_step(statement) & 0xFF
        if step == SQLITE_BUSY || step == SQLITE_LOCKED { return true }
        guard step == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return false }
        return String(cString: text) == "ok"
    }

    /// 書ける（-shm がディレクトリになっているなどで、読めても書けないことがある）
    private func canWrite() -> Bool {
        let code = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) & 0xFF
        if code == SQLITE_BUSY || code == SQLITE_LOCKED { return true }
        guard code == SQLITE_OK else { return false }
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        return true
    }

    /// 拾った 1 行
    struct Row {
        var profile: String, url: String, host: String, title: String, score: Double, lastVisit: Double
    }

    /// 壊れたファイルから読める行を拾う。-wal ごと読めなければ、本体だけの写しから拾う
    private static func salvage(_ url: URL) -> [Row] {
        // 一時フォルダの写しで読む（脇へ残したものには手を触れない）。-wal ごとで読めなければ、本体だけで
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "vamos-history-salvage-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: folder) }
        guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return [] }
        let copy = folder.appending(path: "h.sqlite")
        guard (try? fm.copyItem(at: url, to: copy)) != nil else { return [] }
        padToHeaderSize(copy)
        let wal = URL(fileURLWithPath: url.path + "-wal"), walCopy = URL(fileURLWithPath: copy.path + "-wal")
        if (try? fm.copyItem(at: wal, to: walCopy)) != nil {
            let rows = scan(copy)
            if !rows.isEmpty { return rows }
            try? fm.removeItem(at: walCopy)
            try? fm.removeItem(at: URL(fileURLWithPath: copy.path + "-shm"))
        }
        return scan(copy)
    }

    /// 途中で切れたファイルは、見出しにある大きさまで 0 で埋める。足りないページを読もうとして、
    /// 表の一覧（sqlite_master）からして読めなくなるのを防ぐ
    private static func padToHeaderSize(_ url: URL) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 100), header.count == 100 else { return }
        let bytes = [UInt8](header)
        let rawPageSize = Int(bytes[16]) << 8 | Int(bytes[17])
        let pageSize = rawPageSize == 1 ? 65_536 : rawPageSize
        let pages = bytes[28..<32].reduce(0) { $0 << 8 | Int($1) }
        let expected = pageSize * pages
        guard pageSize >= 512, pages > 0, expected <= 1 << 32,
              let size = try? handle.seekToEnd(), Int(size) < expected else { return }
        try? handle.truncate(atOffset: UInt64(expected))
    }

    /// 行 ID の順に、少しずつ読む。壊れたページに当たったら、その先へ飛ばし幅を倍にしながら進む
    private static func scan(_ url: URL) -> [Row] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT id, profile_id, url, host, title, score, last_ts FROM urls WHERE id > ? ORDER BY id LIMIT 500"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        var rows: [String: Row] = [:]
        var last: Int64 = 0, skip: Int64 = 1
        for _ in 0..<100_000 {
            sqlite3_reset(statement)
            sqlite3_bind_int64(statement, 1, last)
            var read = 0, code = sqlite3_step(statement)
            while code == SQLITE_ROW {
                read += 1
                last = sqlite3_column_int64(statement, 0)
                func text(_ i: Int32) -> String? { sqlite3_column_text(statement, i).map { String(cString: $0) } }
                if let profile = text(1), UUID(uuidString: profile) != nil, let url = text(2), URL(string: url) != nil {
                    rows[profile + "\n" + url] = Row(profile: profile, url: url, host: text(3) ?? "", title: text(4) ?? "",
                                                    score: sqlite3_column_double(statement, 5), lastVisit: sqlite3_column_double(statement, 6))
                }
                code = sqlite3_step(statement)
            }
            if code == SQLITE_DONE {
                if read < 500 { break }
                continue
            }
            // 壊れたページ：読めたところの先から、飛ばし幅を倍にして続ける（行 ID の上限を超えたら終える）
            if read == 0 {
                guard last < Int64.max / 4, skip < (1 << 40) else { break }
                last += skip
                skip *= 2
            } else {
                skip = 1
            }
        }
        return Array(rows.values)
    }

    private func insert(_ rows: [Row]) {
        exec("BEGIN")
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "INSERT OR IGNORE INTO urls (profile_id, url, host, title, score, last_ts) VALUES (?, ?, ?, ?, ?, ?)"
        if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
            for row in rows {
                sqlite3_reset(statement)
                sqlite3_bind_text(statement, 1, row.profile, -1, Self.transient)
                sqlite3_bind_text(statement, 2, row.url, -1, Self.transient)
                sqlite3_bind_text(statement, 3, row.host, -1, Self.transient)
                sqlite3_bind_text(statement, 4, row.title, -1, Self.transient)
                sqlite3_bind_double(statement, 5, row.score)
                sqlite3_bind_double(statement, 6, row.lastVisit)
                sqlite3_step(statement)
            }
        }
        exec("COMMIT")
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

    /// `history.broken-<時刻>.sqlite` へ移す（`suffixes` の -wal・-shm も、同じ名前に付けて）。移した本体の場所を返す
    @discardableResult
    private static func moveAside(_ url: URL, suffixes: [String]) -> URL? {
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970)
        let base = url.deletingPathExtension().lastPathComponent
        var broken = url.deletingLastPathComponent().appending(path: "\(base).broken-\(stamp).sqlite")
        var n = 2
        while ["", "-wal", "-shm"].contains(where: { DurableFile.exists(URL(fileURLWithPath: broken.path + $0)) }) {
            broken = url.deletingLastPathComponent().appending(path: "\(base).broken-\(stamp)-\(n).sqlite")
            n += 1
        }
        var moved = false
        for suffix in suffixes {
            let from = URL(fileURLWithPath: url.path + suffix)
            guard DurableFile.exists(from) else { continue }
            if (try? fm.moveItem(at: from, to: URL(fileURLWithPath: broken.path + suffix))) != nil, suffix.isEmpty { moved = true }
        }
        return moved ? broken : nil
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

    /// 古いもの（`retention` より前）を消してから、すべてを読む。キューの上で行い、結果は `takeLoaded` で受け取る。
    /// 古さは今と一番新しい訪問の早いほうから測る（時計が先へ飛んだ起動が 1 回あっても、履歴を消し去らない）
    /// 終わったら `ready` をメインで呼ぶ
    func startLoading(now: Date, retention: TimeInterval, ready: @escaping @MainActor @Sendable () -> Void) {
        queue.async { [self] in
            if db != nil {
                let base = newestVisitOnQueue().map { min($0, now) } ?? now
                pruneOnQueue(before: base.addingTimeInterval(-retention))
                var result: [UUID: [String: HistoryEntry]] = [:]
                for (profileID, entry) in loadAllOnQueue() {
                    result[profileID, default: [:]][entry.url.absoluteString] = entry
                }
                loaded = result
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { ready() } }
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

    /// まとめて書く（1 つのトランザクション）
    func upsertAll(profileID: UUID, entries: [HistoryEntry]) {
        guard !entries.isEmpty else { return }
        let profile = profileID.uuidString
        queue.async { [self] in
            // 開けなかった（この起動では書かない）
            guard db != nil else { return }
            exec("BEGIN")
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = """
            INSERT INTO urls (profile_id, url, host, title, score, last_ts) VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(profile_id, url) DO UPDATE SET host = excluded.host, title = excluded.title, score = excluded.score, last_ts = excluded.last_ts
            """
            if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK {
                for entry in entries {
                    sqlite3_reset(statement)
                    sqlite3_bind_text(statement, 1, profile, -1, Self.transient)
                    sqlite3_bind_text(statement, 2, entry.url.absoluteString, -1, Self.transient)
                    sqlite3_bind_text(statement, 3, entry.host, -1, Self.transient)
                    sqlite3_bind_text(statement, 4, entry.title, -1, Self.transient)
                    sqlite3_bind_double(statement, 5, entry.score)
                    sqlite3_bind_double(statement, 6, entry.lastVisit.timeIntervalSince1970)
                    sqlite3_step(statement)
                }
            } else {
                logger.error("履歴をまとめて書けない：\(String(cString: sqlite3_errmsg(self.db)), privacy: .public)")
            }
            exec("COMMIT")
        }
    }

    func upsert(profileID: UUID, entry: HistoryEntry) {
        let profile = profileID.uuidString
        queue.async { [self] in
            // 開けなかった（この起動では書かない）
            guard db != nil else { return }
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
            // 開けなかった（この起動では書かない）
            guard db != nil else { return }
            do {
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(db, "DELETE FROM urls WHERE profile_id = ?", -1, &statement, nil) == SQLITE_OK else { return }
                sqlite3_bind_text(statement, 1, profile, -1, Self.transient)
                sqlite3_step(statement)
            }
            truncateWAL()
        }
    }

    func delete(profileID: UUID, url: URL) {
        let profile = profileID.uuidString
        let key = url.absoluteString
        queue.async { [self] in
            // 開けなかった（この起動では書かない）
            guard db != nil else { return }
            do {
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                guard sqlite3_prepare_v2(db, "DELETE FROM urls WHERE profile_id = ? AND url = ?", -1, &statement, nil) == SQLITE_OK else { return }
                sqlite3_bind_text(statement, 1, profile, -1, Self.transient)
                sqlite3_bind_text(statement, 2, key, -1, Self.transient)
                sqlite3_step(statement)
            }
            truncateWAL()
        }
    }

    /// 一番新しい訪問の日時（空なら nil）
    private func newestVisitOnQueue() -> Date? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT MAX(last_ts) FROM urls", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) != SQLITE_NULL else { return nil }
        let value = sqlite3_column_double(statement, 0)
        return value.isFinite ? Date(timeIntervalSince1970: value) : nil
    }

    /// 消したあと、-wal を本体へ書き戻して空にする（-wal に消す前のページが残らないように）。キューの上で呼ぶ
    private func truncateWAL() {
        exec("PRAGMA wal_checkpoint(TRUNCATE)")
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
