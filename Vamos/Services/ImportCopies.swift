import Foundation

/// Arc から取り込むときに写しておく、Arc のサイドバーのファイル（`Imports/Arc-<日時>.json`。9.12）。
/// 取り込みがおかしかったときに見比べるためのもので、Arc で開いていたタブ・ピン留めの URL と題名がそのまま入っている。
/// 残すのは最新の 1 つだけ、`maxAge`（30 日）を過ぎたら起動時に消す。履歴を消したとき・プロファイルを消したときにも消す（7.4）
enum ImportCopies {
    nonisolated static let maxAge: TimeInterval = 30 * 24 * 3600

    static func folder(in directory: URL) -> URL {
        directory.appending(path: "Imports", directoryHint: .isDirectory)
    }

    /// 写し（`Arc-*.json`）
    static func copies(in directory: URL) -> [URL] {
        let folder = folder(in: directory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix("Arc-") && $0.hasSuffix(".json") }.map { folder.appending(path: $0) }
    }

    /// `source` を写す。前の写しは消す（最新の 1 つだけを残す）
    static func keep(_ source: URL, in directory: URL, now: Date = Date()) {
        let folder = folder(in: directory)
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let destination = folder.appending(path: "Arc-\(stamp).json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard (try? FileManager.default.copyItem(at: source, to: destination)) != nil else { return }
        // 写した時刻を今にする（元のファイルの日時が残ると、30 日の数え方がずれる）
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: destination.path)
        for url in copies(in: directory) where url != destination { try? FileManager.default.removeItem(at: url) }
    }

    /// `maxAge` を過ぎた写しを消す（起動時）
    static func removeExpired(in directory: URL, now: Date = Date()) {
        let limit = now.addingTimeInterval(-maxAge)
        for url in copies(in: directory) {
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date ?? .distantPast
            if modified < limit { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// すべて消す（履歴を消したとき・プロファイルを消したとき）
    static func removeAll(in directory: URL) {
        for url in copies(in: directory) { try? FileManager.default.removeItem(at: url) }
    }
}
