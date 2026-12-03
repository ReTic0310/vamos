import Foundation
import os

/// state.json の読み書き（13 章）。
/// - 変更があると 0.5 秒後にまとめて 1 回書く。エンコードと書き込みは専用の直列キュー
/// - 一時ファイルに書いてから置き換える
/// - 控えは 2 つ：`state.prev.json`（起動時に正常に読めた直後の写し）と `state.daily.json`（その日の最初の書き込みの前の写し）
/// - どれも読めなければ空の状態で起動し、読めなかったファイルは改名して残す。既存のファイルを上書きしない（N-14）
@MainActor
final class StateStore {
    struct LoadResult {
        var state: BrowserState
        /// 画面に出す知らせ（控えから読んだ、壊れていたなど）
        var notice: String?
    }

    nonisolated static let debounce: Duration = .milliseconds(500)

    let directory: URL
    private let queue = DispatchQueue(label: "Vamos.StateStore")
    private var pending: Task<Void, Never>?
    private var latest: BrowserState?
    private let logger = Logger(subsystem: "Vamos", category: "StateStore")
    private let calendar: Calendar
    private let now: () -> Date

    init(directory: URL, calendar: Calendar = .current, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.calendar = calendar
        self.now = now
    }

    /// UI テストとして起動した（`-VamosUITest`）。状態は一時フォルダ、サイトのデータはディスクに残さない
    static let isUITest = ProcessInfo.processInfo.arguments.contains("-VamosUITest")

    /// `~/Library/Application Support/Vamos/`（サンドボックス下ではコンテナの中）
    static func defaultDirectory() -> URL {
        // UI テストでは、利用者の状態に触れないよう、起動のたびに空の一時フォルダを使う
        if isUITest {
            let directory = FileManager.default.temporaryDirectory.appending(path: "VamosUITest", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: directory)
            return directory
        }
        return URL.applicationSupportDirectory.appending(path: "Vamos", directoryHint: .isDirectory)
    }

    var stateURL: URL { directory.appending(path: "state.json") }
    var prevURL: URL { directory.appending(path: "state.prev.json") }
    var dailyURL: URL { directory.appending(path: "state.daily.json") }

    // MARK: - 読み込み

    func load() -> LoadResult {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: stateURL.path) && !fm.fileExists(atPath: prevURL.path) && !fm.fileExists(atPath: dailyURL.path) {
            return LoadResult(state: .initial(), notice: nil)
        }

        if let state = read(stateURL) {
            copyReplacing(stateURL, to: prevURL)
            return LoadResult(state: state.repaired(), notice: nil)
        }
        for backup in [prevURL, dailyURL] {
            if let state = read(backup) {
                logger.error("state.json を読めず、控え \(backup.lastPathComponent, privacy: .public) から読んだ")
                // 読めなかった state.json は改名して残す。残したままだと、次の書き込みが日ごとの控えへ写して、
                // 読める控えを壊れたもので上書きしてしまう（N-14）
                if fm.fileExists(atPath: stateURL.path) {
                    try? fm.moveItem(at: stateURL, to: brokenURL("state", stamp: Self.stamp(now())))
                }
                return LoadResult(state: state.repaired(), notice: "前回の状態を読めなかったため、控えから復元しました。")
            }
        }

        // どれも読めない：読めなかったファイルを改名して残し、空の状態で始める
        let stamp = Self.stamp(now())
        for url in [stateURL, prevURL, dailyURL] where fm.fileExists(atPath: url.path) {
            try? fm.moveItem(at: url, to: brokenURL(url.deletingPathExtension().lastPathComponent, stamp: stamp))
        }
        logger.error("状態ファイルをどれも読めなかった")
        return LoadResult(state: .initial(), notice: "前回の状態を読めなかったため、空の状態で起動しました。元のファイルは保存場所に残してあります。")
    }

    private func read(_ url: URL) -> BrowserState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try StateMigration.decode(data) { version in
                // 移行の前に、元のファイルを state.v<N>.json として残す
                let keep = directory.appending(path: "state.v\(version).json")
                if !FileManager.default.fileExists(atPath: keep.path) {
                    try? data.write(to: keep, options: .atomic)
                }
            }
        } catch {
            logger.error("\(url.lastPathComponent, privacy: .public) を読めない：\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    // MARK: - 書き込み

    /// 0.5 秒後にまとめて書く
    func scheduleSave(_ state: BrowserState) {
        latest = state
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.flush(sync: false)
        }
    }

    /// 終了時とスリープ前：同期で書き切る
    func saveNow(_ state: BrowserState) {
        latest = state
        pending?.cancel()
        pending = nil
        flush(sync: true)
    }

    /// エンコードも書き込みのキューで行う（タブが多いと数十 ms かかるので、メインを止めない）
    func flush(sync: Bool) {
        guard let state = latest else { return }
        latest = nil
        let job = writeJob(state)
        if sync { queue.sync(execute: job) } else { queue.async(execute: job) }
    }

    private func writeJob(_ state: BrowserState) -> @Sendable () -> Void {
        let stateURL = stateURL, dailyURL = dailyURL, directory = directory
        let date = now()
        let today = calendar.startOfDay(for: date)
        let logger = logger
        return {
            let data: Data
            do {
                data = try StateCoding.encoder().encode(state)
            } catch {
                logger.error("エンコードに失敗：\(String(describing: error), privacy: .public)")
                return
            }
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            // その日の最初の書き込みの前に、それまでの state.json を state.daily.json に写す
            let dailyDate = (try? fm.attributesOfItem(atPath: dailyURL.path)[.modificationDate]) as? Date
            if fm.fileExists(atPath: stateURL.path), dailyDate.map({ $0 < today }) ?? true {
                Self.copyReplacing(stateURL, to: dailyURL)
                // 日付の判定を同じ時計で行うため、写した時刻を記す
                try? fm.setAttributes([.modificationDate: date], ofItemAtPath: dailyURL.path)
            }
            do {
                try data.write(to: stateURL, options: .atomic)
            } catch {
                logger.error("state.json の書き込みに失敗：\(String(describing: error), privacy: .public)")
            }
        }
    }

    /// 書き込みの完了を待つ（テスト用）
    func waitForWrites() {
        queue.sync {}
    }

    // MARK: - 部品

    /// `<name>.broken-<時刻>.json`。同じ秒に前のものがあれば番号を付け、上書きで失わない（N-14）
    private func brokenURL(_ name: String, stamp: String) -> URL {
        var url = directory.appending(path: "\(name).broken-\(stamp).json")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appending(path: "\(name).broken-\(stamp)-\(n).json")
            n += 1
        }
        return url
    }

    private func copyReplacing(_ source: URL, to destination: URL) {
        Self.copyReplacing(source, to: destination)
    }

    nonisolated private static func copyReplacing(_ source: URL, to destination: URL) {
        guard let data = try? Data(contentsOf: source) else { return }
        try? data.write(to: destination, options: .atomic)
    }

    nonisolated private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}

/// 版の移行（13 章）。版 N から N+1 への純粋な関数を順に適用する
enum StateMigration {
    enum Failure: Error { case noVersion, newerThanApp(Int) }

    /// 版 N の JSON を版 N+1 にする関数。キーは N
    typealias Step = @Sendable ([String: Any]) -> [String: Any]
    static let steps: [Int: Step] = [:]

    /// - Parameter willMigrate: 移行が要るときに、元の版を渡して呼ぶ
    static func decode(_ data: Data, current: Int = BrowserState.currentFormatVersion, steps: [Int: Step] = steps, willMigrate: (Int) -> Void) throws -> BrowserState {
        // 版だけを先に読む。辞書の木（JSONSerialization）を作るより軽く、移行の要らないふだんの起動ではそれを作らない
        struct Peek: Decodable { var formatVersion: Int }
        let version: Int
        do {
            version = try JSONDecoder().decode(Peek.self, from: data).formatVersion
        } catch DecodingError.keyNotFound, DecodingError.typeMismatch, DecodingError.valueNotFound {
            throw Failure.noVersion
        }
        // 新しい版のアプリが書いたものは読まない（上書きもしない）
        if version > current { throw Failure.newerThanApp(version) }
        if version < current {
            guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.noVersion }
            willMigrate(version)
            for v in version..<current {
                guard let step = steps[v] else { throw Failure.noVersion }
                json = step(json)
                json["formatVersion"] = v + 1
            }
            let migrated = try JSONSerialization.data(withJSONObject: json)
            return try StateCoding.decoder().decode(BrowserState.self, from: migrated)
        }
        return try StateCoding.decoder().decode(BrowserState.self, from: data)
    }
}
