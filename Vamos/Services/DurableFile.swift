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

/// 世代の控え（13 章）。`backups/<名前>-<日時>.json` に写しを置き、直近 24 時間は 1 時間に 1 つ、
/// それより前は 1 日に 1 つを 7 日分だけ残す。合わせて `maxBytes` を超えたら古いものから消す
struct Snapshots: Sendable {
    let directory: URL
    /// `state`、`passkeys` など
    let name: String
    var hourly = 24
    var daily = 7
    var maxBytes = 64 << 20

    /// 新しい順
    func list() -> [URL] {
        let prefix = "\(name)-"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        // 同じ秒のものは `-2`、`-3`… の順に新しい
        func key(_ file: String) -> (String, Int) {
            let stamp = Self.stampOf(file, prefix: prefix) ?? ""
            return (String(stamp.prefix(15)), Int(stamp.dropFirst(16)) ?? 1)
        }
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") && Self.stampOf($0, prefix: prefix) != nil }
            .sorted { key($0) > key($1) }
            .map { directory.appending(path: $0) }
    }

    private static func stampOf(_ file: String, prefix: String) -> String? {
        let stamp = String(file.dropFirst(prefix.count).dropLast(".json".count))
        // yyyyMMdd-HHmmss、同じ秒の重なりには -n が付く
        guard stamp.count >= 15, stamp.prefix(8).allSatisfy(\.isNumber) else { return nil }
        return stamp
    }

    /// この時間（UTC の時）の写しがすでにあるか
    func hasSnapshot(hourOf date: Date) -> Bool {
        let hour = String(DurableFile.stamp(date).prefix(11)) // yyyyMMdd-HH
        return list().contains { $0.lastPathComponent.dropFirst(name.count + 1).hasPrefix(hour) }
    }

    /// `data` を写しとして置き、古いものを間引く
    func take(_ data: Data, at date: Date) {
        guard !data.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let stamp = DurableFile.stamp(date)
        // 同じ秒のものより後ろの番号にする（間引いて空いた番号を使うと、新しいものが古く見える）
        let same = list().map { $0.lastPathComponent.dropFirst(name.count + 1).dropLast(".json".count) }.filter { $0.hasPrefix(stamp) }
        let n = same.map { Int($0.dropFirst(stamp.count + 1)) ?? 1 }.max().map { $0 + 1 }
        let url = directory.appending(path: n.map { "\(name)-\(stamp)-\($0).json" } ?? "\(name)-\(stamp).json")
        do {
            try DurableFile.write(data, to: url)
        } catch {
            Logger(subsystem: "Vamos", category: "Snapshots").error("控えを書けない：\(String(describing: error), privacy: .public)")
            return
        }
        prune()
    }

    /// 1 時間ごとに最新の 1 つを `hourly` 時間分、1 日ごとに最新の 1 つを `daily` 日分残す。
    /// 時刻は写しの名前で数える（時計が戻っても、ある数より多くは残らない）
    func prune() {
        let files = list()
        var keep = Set<URL>()
        var hours: [String] = [], days: [String] = []
        for url in files {
            let stamp = url.lastPathComponent.dropFirst(name.count + 1)
            let hour = String(stamp.prefix(11)), day = String(stamp.prefix(8))
            if !hours.contains(hour), hours.count < hourly {
                hours.append(hour)
                keep.insert(url)
            }
            if !days.contains(day), days.count < daily {
                days.append(day)
                keep.insert(url)
            }
        }
        // 大きさの上限。最新の 2 つは残す
        var total = 0
        for (i, url) in files.enumerated() where keep.contains(url) {
            total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if total > maxBytes, i >= 2 { keep.remove(url) }
        }
        for url in files where !keep.contains(url) {
            try? FileManager.default.removeItem(at: url)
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

    deinit {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
    }
}
