import Darwin
import Foundation
import os

/// 失わない書き方と、読めなかったファイルの残し方（13 章、N-14）
enum DurableFile {
    enum Failure: Error { case posix(String, Int32) }

    /// 一時ファイルに書いてディスクまで届けてから、名前を置き換える。途中で落ちても電源が切れても、前のファイルか新しいファイルのどちらかが残る
    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw Failure.posix("open", errno) }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        do {
            try data.withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let n = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw Failure.posix("write", errno)
                    }
                    offset += n
                }
            }
            // F_FULLFSYNC は装置のキャッシュまで書き出す。使えない装置では fsync にとどめる
            if fcntl(fd, F_FULLFSYNC) != 0, fsync(fd) != 0 { throw Failure.posix("fsync", errno) }
            closed = true
            guard close(fd) == 0 else { throw Failure.posix("close", errno) }
            guard rename(temporary.path, url.path) == 0 else { throw Failure.posix("rename", errno) }
        } catch {
            unlink(temporary.path)
            throw error
        }
        // 名前の置き換えもディスクへ
        let dfd = open(directory.path, O_RDONLY | O_CLOEXEC)
        if dfd >= 0 {
            fsync(dfd)
            close(dfd)
        }
    }

    /// そこに何か（ファイル・ディレクトリ・壊れたリンク）があるか。`fileExists` は行き先のないリンクを「ない」とする
    static func exists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// 読めなかったファイルを `<名前>.broken-<日時>.<拡張子>` へ移して残す（N-14）。同じ名前があれば番号を付ける。
    /// 移せなければ写す。どちらもできなければ nil（呼んだ側は、そのファイルを上書きしない）
    @discardableResult
    static func moveAside(_ url: URL, now: Date = Date()) -> URL? {
        let fm = FileManager.default
        guard exists(url) else { return nil }
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        let stamp = Self.stamp(now)
        func candidate(_ n: Int) -> URL {
            let suffix = n == 1 ? "" : "-\(n)"
            let name = ext.isEmpty ? "\(base).broken-\(stamp)\(suffix)" : "\(base).broken-\(stamp)\(suffix).\(ext)"
            return url.deletingLastPathComponent().appending(path: name)
        }
        var n = 1
        while exists(candidate(n)) { n += 1 }
        let destination = candidate(n)
        if (try? fm.moveItem(at: url, to: destination)) != nil { return destination }
        if (try? fm.copyItem(at: url, to: destination)) != nil { return destination }
        return nil
    }

    /// `yyyyMMdd-HHmmss`（UTC）
    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}

/// 世代の控え（13 章）。`backups/<名前>-<日時>_s<通し番号>.json` に写しを置き、直近 24 時間は 1 時間に 1 つ、
/// それより前は 1 日に 1 つを 7 日分だけ残す。合わせて `maxBytes` を超えたら古いものから消す。
/// 新しさは通し番号で決める（時計が先へ飛んでいたときの控えを、あとで書いた控えより新しいとみなさない）。
/// 通し番号のない前の版の控えは、番号のあるものより古いとみなし、その中では名前の日時で並べる
struct Snapshots: Sendable {
    let directory: URL
    /// `state`、`passkeys` など
    let name: String
    var hourly = 24
    var daily = 7
    var maxBytes = 64 << 20

    /// 名前から読んだ控え 1 つ
    private struct Entry {
        var url: URL
        /// `yyyyMMdd-HHmmss`
        var stamp: String
        /// 同じ秒の重なり（前の版の `-n`）
        var duplicate: Int
        /// 通し番号（前の版の控えは 0）
        var sequence: Int
    }

    /// 新しい順
    func list() -> [URL] {
        entries().map(\.url)
    }

    /// 新しい順（通し番号、なければ名前の日時と重なりの番号）
    private func entries() -> [Entry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap(entry)
            .sorted { ($0.sequence, $0.stamp, $0.duplicate) > ($1.sequence, $1.stamp, $1.duplicate) }
    }

    private func entry(_ file: String) -> Entry? {
        let prefix = "\(name)-"
        guard file.hasPrefix(prefix), file.hasSuffix(".json") else { return nil }
        var rest = Substring(file.dropFirst(prefix.count).dropLast(".json".count))
        var sequence = 0
        if let mark = rest.range(of: "_s", options: .backwards) {
            guard let n = Int(rest[mark.upperBound...]), n > 0 else { return nil }
            sequence = n
            rest = rest[..<mark.lowerBound]
        }
        // yyyyMMdd-HHmmss、前の版では同じ秒の重なりに -n が付く
        guard rest.count >= 15, rest.prefix(8).allSatisfy(\.isNumber) else { return nil }
        let stamp = String(rest.prefix(15))
        let duplicate = rest.count > 16 ? Int(rest.dropFirst(16)) ?? 1 : 1
        return Entry(url: directory.appending(path: file), stamp: stamp, duplicate: duplicate, sequence: sequence)
    }

    /// この時間（UTC の時）の写しがすでにあるか
    func hasSnapshot(hourOf date: Date) -> Bool {
        let hour = String(DurableFile.stamp(date).prefix(11)) // yyyyMMdd-HH
        return entries().contains { $0.stamp.hasPrefix(hour) }
    }

    /// `data` を写しとして置き、古いものを間引く（今書いたものは必ず残す）
    func take(_ data: Data, at date: Date) {
        guard !data.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let sequence = (entries().map(\.sequence).max() ?? 0) + 1
        let url = directory.appending(path: "\(name)-\(DurableFile.stamp(date))_s\(sequence).json")
        do {
            try DurableFile.write(data, to: url)
        } catch {
            Logger(subsystem: "Vamos", category: "Snapshots").error("控えを書けない：\(String(describing: error), privacy: .public)")
            return
        }
        prune(keeping: url)
    }

    /// 控えを書き換えるときの答え
    enum Rewrite {
        /// そのまま残す
        case keep
        /// この中身に置き換える（同じ名前のまま。新しさの順は変わらない）
        case replace(Data)
        /// 消す
        case remove
    }

    /// 控えをすべて読み、`rewrite` の答えで書き換える・消す（消した記録を控えに残さない。9.6、9.7、13 章）。
    /// 読めない控えには nil を渡す。置き換えを書けなければ、その控えは消す（消した記録を残すより、控えを 1 つ失うほうを選ぶ）
    func rewriteAll(_ rewrite: (Data?) -> Rewrite) {
        for url in list() {
            switch rewrite(try? Data(contentsOf: url)) {
            case .keep:
                continue
            case .replace(let data):
                if (try? DurableFile.write(data, to: url)) == nil { try? FileManager.default.removeItem(at: url) }
            case .remove:
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// `data` だけを控えとして残し、ほかの控えをすべて消す（履歴を消した・プロファイルを消したとき。13 章）。
    /// 新しい控えを書けなければ、前の控えは消さない（読める控えを 1 つも残さないことにはしない）
    @discardableResult
    func replaceAll(with data: Data, at date: Date) -> Bool {
        let before = Set(list())
        take(data, at: date)
        guard let newest = list().first, !before.contains(newest) else { return false }
        for url in before { try? FileManager.default.removeItem(at: url) }
        return true
    }

    /// 1 時間ごとに最新の 1 つを `hourly` 時間分、1 日ごとに最新の 1 つを `daily` 日分残す。
    /// 時刻は写しの名前で数える（時計が戻っても、ある数より多くは残らない）。一番新しいもの（通し番号）と `keeping` は必ず残す
    func prune(keeping latest: URL? = nil) {
        let files = entries()
        var keep = Set<URL>()
        if let newest = files.first { keep.insert(newest.url) }
        if let latest { keep.insert(latest) }
        var hours: [String] = [], days: [String] = []
        for file in files {
            let hour = String(file.stamp.prefix(11)), day = String(file.stamp.prefix(8))
            if !hours.contains(hour), hours.count < hourly {
                hours.append(hour)
                keep.insert(file.url)
            }
            if !days.contains(day), days.count < daily {
                days.append(day)
                keep.insert(file.url)
            }
        }
        // 大きさの上限。最新の 2 つは残す
        var total = 0
        for (i, file) in files.enumerated() where keep.contains(file.url) {
            total += (try? file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if total > maxBytes, i >= 2, file.url != latest { keep.remove(file.url) }
        }
        for file in files where !keep.contains(file.url) {
            try? FileManager.default.removeItem(at: file.url)
        }
    }
}

/// 同じ保存場所を 2 つの Vamos が同時に使わないための鍵（13 章）。プロセスが終われば（落ちても）外れる。
/// 2 つが同時に書くと、あとから書いたほうが先の変更を丸ごと上書きする
final class InstanceLock: @unchecked Sendable {
    private let fd: Int32

    /// ほかの Vamos が使っていれば nil。鍵のファイルを作れないときは、鍵なしで続ける（起動できないよりよい）
    init?(directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(directory.appending(path: ".lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        if fd >= 0, flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let held = errno == EWOULDBLOCK
            close(fd)
            if held { return nil }
            self.fd = -1
            return
        }
        self.fd = fd
    }

    /// 鍵を取る。ほかの Vamos が持っていれば `waiting` のあいだ取り直す（起動し直したとき、前の Vamos が終わるのを待つ）
    static func acquire(directory: URL, waiting: Duration, interval: Duration = .milliseconds(100)) -> InstanceLock? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: waiting)
        while true {
            if let lock = InstanceLock(directory: directory) { return lock }
            guard clock.now < deadline else { return nil }
            Thread.sleep(forTimeInterval: Double(interval.components.seconds) + Double(interval.components.attoseconds) / 1e18)
        }
    }

    /// `acquire` と同じだが、待つ間もメインスレッドを止めない（起動し直したとき、起動を済ませてから待つ）
    static func acquireWaiting(directory: URL, waiting: Duration, interval: Duration = .milliseconds(100)) async -> InstanceLock? {
        await Task.detached { acquire(directory: directory, waiting: waiting, interval: interval) }.value
    }

    deinit {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
    }
}
