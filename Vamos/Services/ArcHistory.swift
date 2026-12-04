import Foundation
import SQLite3
import os

/// Arc（Chromium）の閲覧履歴 `User Data/<プロファイル>/History` を読む（9.12）。
/// Arc が動いている間はファイルが使われているので、一時フォルダへ写してから開き、読み終えたら写しを消す。
/// 元のファイルには書かない
enum ArcHistory {
    /// 取り込む上限（最近のものから）
    static let limit = 100_000
    private static let logger = Logger(subsystem: "Vamos", category: "ArcImport")
    /// Chromium の時刻（1601-01-01 からのマイクロ秒）と Unix 時刻の差（秒）
    private static let epochOffset: Double = 11_644_473_600

    /// `since` より後に訪れた http・https のページ。新しい順
    static func read(_ file: URL, since: Date, limit: Int = limit) -> [HistoryEntry] {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: "VamosArcHistory-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: folder) }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appending(path: "History")
            try fm.copyItem(at: file, to: copy)
            // 書きかけの分（ジャーナル）があれば一緒に写す。写しは書いてよいので、SQLite が書きかけを戻して整った中身を読める
            for suffix in ["-journal", "-wal"] {
                let extra = URL(fileURLWithPath: file.path + suffix)
                if fm.fileExists(atPath: extra.path) { try? fm.copyItem(at: extra, to: URL(fileURLWithPath: copy.path + suffix)) }
            }
            return query(copy, since: since, limit: limit)
        } catch {
            logger.error("Arc の履歴を写せない：\(String(describing: error), privacy: .private)")
            return []
        }
    }

    private static func query(_ file: URL, since: Date, limit: Int) -> [HistoryEntry] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            logger.error("Arc の履歴を開けない")
            return []
        }
        // 写しのファイルは外から来たもの：スキーマの関数やトリガーを信用せず、`urls` が表（ビューでない）ことを確かめる
        sqlite3_exec(db, "PRAGMA trusted_schema = OFF", nil, nil, nil)
        guard isTable(db, "urls") else {
            logger.error("履歴の urls が表でない")
            return []
        }
        let sql = """
        SELECT url, title, visit_count, typed_count, last_visit_time FROM urls
        WHERE hidden = 0 AND last_visit_time > ? ORDER BY last_visit_time DESC LIMIT ?
        """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            logger.error("Arc の履歴の形が違う：\(String(cString: sqlite3_errmsg(db)), privacy: .public)")
            return []
        }
        sqlite3_bind_int64(statement, 1, Int64((since.timeIntervalSince1970 + epochOffset) * 1_000_000))
        sqlite3_bind_int64(statement, 2, Int64(limit))
        var entries: [HistoryEntry] = []
        var seen = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let raw = sqlite3_column_text(statement, 0).map({ String(cString: $0) }),
                  let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  seen.insert(url.absoluteString).inserted else { continue }
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let visits = max(0, Double(sqlite3_column_int64(statement, 2)))
            let typed = min(visits, max(0, Double(sqlite3_column_int64(statement, 3))))
            let last = Double(sqlite3_column_int64(statement, 4)) / 1_000_000 - epochOffset
            guard last.isFinite, last > 0 else { continue }
            entries.append(HistoryEntry(url: url, host: HistoryEntry.host(of: url), title: title,
                                        score: score(visits: visits, typed: typed), lastVisit: Date(timeIntervalSince1970: last)))
        }
        return entries
    }

    private static func isTable(_ db: OpaquePointer?, _ name: String) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT type FROM sqlite_master WHERE name = ?", -1, &statement, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(statement, 1, name, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW, let type = sqlite3_column_text(statement, 0) else { return false }
        return String(cString: type) == "table"
    }

    /// 訪問の重み（9.3）を、Arc の回数から近似する。打ち込んだ回数は「コマンドバーから」、残りは「リンクから」。上限を設ける
    static func score(visits: Double, typed: Double) -> Double {
        min(100, typed * HistoryWeight.typed + max(0, visits - typed) * HistoryWeight.link)
    }
}
