import Foundation
import os

/// state.json の読み書き（13 章）。
/// - 変更があると 0.5 秒後にまとめて 1 回書く。ページの題名・URL だけの変更は 15 秒待ってまとめる（題名を 1 秒ごとに変えるページで、
///   state.json と写しを毎秒書き直さない）。終了とスリープの前は同期で書き切る。エンコードと書き込みは専用の直列キュー（メインを止めない）
/// - 一時ファイルに書いてディスクへ届けてから置き換える。書く前に、読み戻せることを確かめる
/// - 同じ中身を `state.mirror.json` にも書く。片方だけ壊れても最新を失わない
/// - 控え：`state.prev.json`（起動時に正常に読めた直後の写し）、`state.daily.json`（その日の最初の書き込みの前の写し）、
///   `backups/state-<日時>.json`（その時間の最初の書き込みの写し。24 時間分を 1 時間ごと、7 日分を 1 日ごと）
/// - 一部だけ読めないときは、読めるところを残す。どれも読めなければ空の状態で起動する。
///   読めなかったファイルは改名して残し、既存のファイルを上書きしない（N-14）
@MainActor
final class StateStore {
    struct LoadResult {
        var state: BrowserState
        /// 画面に出す知らせ（控えから読んだ、壊れていたなど）
        var notice: String?
        /// state.json（か同じ中身の写し）をそのまま読めず、控え・拾い読み・空の状態から始めた。
        /// プロファイルやタブが欠けているかもしれないので、それに合わせてほかの記録を書き換えたり消したりしない（13 章）
        var recovered = false
        /// 新しい版の Vamos が書いた状態（読まない・何も書かない。アプリは知らせて終わる）
        var newerVersion: Int?
    }

    nonisolated static let debounce: Duration = .milliseconds(500)
    /// 題名・URL だけの変更（`StateChange.content`）を待つ長さ
    nonisolated static let contentDebounce: Duration = .seconds(15)
    /// 一部を読めなかった state.json を、控えより優先して使う上限（落とした項目の数）
    nonisolated static let salvageLimit = 3

    let directory: URL
    private let queue = DispatchQueue(label: "Vamos.StateStore")
    private var pending: Task<Void, Never>?
    /// 予約した書き込みの時刻
    private var pendingDeadline: ContinuousClock.Instant?
    private let contentDebounce: Duration
    private var latest: BrowserState?
    private let logger = Logger(subsystem: "Vamos", category: "StateStore")
    private let calendar: Calendar
    private let now: () -> Date
    /// 書かない（新しい版の Vamos が書いた状態を開いた）
    private(set) var isReadOnly = false

    init(directory: URL, calendar: Calendar = .current, now: @escaping () -> Date = Date.init, contentDebounce: Duration = StateStore.contentDebounce) {
        self.directory = directory
        self.calendar = calendar
        self.now = now
        self.contentDebounce = contentDebounce
    }

    /// UI テストとして起動した（`-VamosUITest`）。状態は一時フォルダ、サイトのデータはディスクに残さない。
    /// 配布版（Release）では起動の引数で切り替えない（UI テストは Debug で作る。Vamos のスキームの TestAction）
    #if DEBUG
    static let isUITest = ProcessInfo.processInfo.arguments.contains("-VamosUITest")
    #else
    static let isUITest = false
    #endif

    /// 保存場所のフォルダ名。開発版（Debug）は配布版と同じバンドル ID（同じコンテナ）なので、別のフォルダにする。
    /// 開発中の版が、ふだん使っている配布版の状態・パスワードの記録・パスキーを書き換えないように（13 章）
    #if DEBUG
    nonisolated static let folderName = "Vamos Debug"
    #else
    nonisolated static let folderName = "Vamos"
    #endif

    /// `~/Library/Application Support/Vamos/`（サンドボックス下ではコンテナの中。開発版は `Vamos Debug/`）
    static func defaultDirectory() -> URL {
        // UI テストでは、利用者の状態に触れないよう、起動のたびに空の一時フォルダを使う
        if isUITest {
            let directory = FileManager.default.temporaryDirectory.appending(path: "VamosUITest", directoryHint: .isDirectory)
            try? FileManager.default.removeItem(at: directory)
            return directory
        }
        return URL.applicationSupportDirectory.appending(path: folderName, directoryHint: .isDirectory)
    }

    var stateURL: URL { directory.appending(path: "state.json") }
    var prevURL: URL { directory.appending(path: "state.prev.json") }
    var dailyURL: URL { directory.appending(path: "state.daily.json") }
    /// state.json と同じ中身。片方だけが壊れても（同期のツール、ディスクの傷）、最新の状態を失わない
    var mirrorURL: URL { directory.appending(path: "state.mirror.json") }
    var snapshots: Snapshots { Snapshots(directory: directory.appending(path: "backups", directoryHint: .isDirectory), name: "state") }

    // MARK: - 読み込み

    func load() -> LoadResult {
        // 新しい版が書いたもの：控えへ落ちず、改名も上書きもしない（その版で開き直せば、そのまま使える）
        if let version = Self.newerVersion(in: directory) {
            isReadOnly = true
            logger.error("新しい版（\(version)）の状態ファイル。読まず、書かない")
            return LoadResult(state: .initial(), notice: Self.newerNotice, recovered: true, newerVersion: version)
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let backups = backupsNewestFirst()
        if !DurableFile.exists(stateURL), !DurableFile.exists(mirrorURL), !backups.contains(where: DurableFile.exists) {
            return LoadResult(state: .initial(), notice: nil)
        }

        if let state = read(stateURL) {
            // 読めない前回の控えは、上書きする前に残す
            if DurableFile.exists(prevURL), read(prevURL) == nil { DurableFile.moveAside(prevURL, now: now()) }
            Self.copyReplacing(stateURL, to: prevURL)
            // 控えの新しさを同じ時計で比べるため、写した時刻を記す
            try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: prevURL.path)
            return LoadResult(state: state.repaired(), notice: nil)
        }

        if let state = readMirror() {
            return LoadResult(state: state.repaired(), notice: String(localized: "前回の状態ファイルを読めなかったため、同じ中身の写しから読みました。元のファイルは保存場所に残してあります。"))
        }

        // 一部だけ読めない：落としたものが少なければ、控え（古い）よりこちらを使う。元のファイルは残す
        let salvaged = DurableFile.exists(stateURL) ? salvage(stateURL) : nil
        // ただし、必須の配列をまるごと落としたもの（Space・プロファイルがすべてない、など）は、読める控えより優先しない
        if let salvaged, salvaged.dropped <= Self.salvageLimit, !salvaged.lostWholeArray {
            logger.error("state.json の一部を読めず、\(salvaged.dropped) 件を落として読んだ")
            DurableFile.moveAside(stateURL, now: now())
            return LoadResult(state: salvaged.state, notice: Self.partialNotice, recovered: true)
        }

        for backup in backups {
            if let state = read(backup) {
                logger.error("state.json を読めず、控え \(backup.lastPathComponent, privacy: .public) から読んだ")
                // 読めなかった state.json は改名して残す。残したままだと、次の書き込みが控えへ写して、
                // 読める控えを壊れたもので上書きしてしまう（N-14）
                DurableFile.moveAside(stateURL, now: now())
                return LoadResult(state: state.repaired(), notice: String(localized: "前回の状態を読めなかったため、控えから復元しました。元のファイルは保存場所に残してあります。"), recovered: true)
            }
        }

        // 控えもすべて読めない：最新のものから、読めるところだけでも拾う
        let stamp = now()
        if let salvaged = salvaged ?? backups.lazy.compactMap({ self.salvage($0) }).first {
            DurableFile.moveAside(stateURL, now: stamp)
            return LoadResult(state: salvaged.state, notice: Self.partialNotice, recovered: true)
        }

        // どれも読めない：読めなかったファイルを改名して残し、空の状態で始める
        for url in [stateURL, prevURL, dailyURL] { DurableFile.moveAside(url, now: stamp) }
        logger.error("状態ファイルをどれも読めなかった")
        return LoadResult(state: .initial(), notice: String(localized: "前回の状態を読めなかったため、空の状態で起動しました。元のファイルは保存場所に残してあります。"), recovered: true)
    }

    nonisolated static let newerNotice = String(localized: "この保存場所のデータは、新しい版の Vamos で保存されています。この版では開けないため、データには手を付けずに終了します。新しい版の Vamos を使ってください。")

    /// この保存場所が今の版より新しい版で書かれていればその版（版だけを読む）。
    /// state.json と写しの両方が新しい版を示すとき、または片方が無いか読めず、もう片方が新しい版を示すときだけ新しいとみなす。
    /// 片方でも今の版以下を示していれば、版の数字が傷んだだけとみなして普段の復元に任せる（誤って終了しない）
    nonisolated static func newerVersion(in directory: URL, current: Int = BrowserState.currentFormatVersion) -> Int? {
        struct Peek: Decodable { var formatVersion: Int }
        let versions = ["state.json", "state.mirror.json"].compactMap { name -> Int? in
            guard let data = try? Data(contentsOf: directory.appending(path: name)) else { return nil }
            return (try? JSONDecoder().decode(Peek.self, from: data))?.formatVersion
        }
        guard !versions.isEmpty, versions.allSatisfy({ $0 > current }) else { return nil }
        return versions.max()
    }

    /// 読めなかった状態のファイルを、脇へ残してあるか（`state.broken-*`、`state.prev.broken-*` など、`state.unreadable.json`）。
    /// 残してあるあいだは、利用者がそれを戻すかもしれないので、今の状態にないタブの記録を消さない
    nonisolated static func hasSetAsideFiles(in directory: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.contains { name in
            name.hasPrefix("state.") && (name.contains(".broken-") || name.hasPrefix("state.unreadable"))
        }
    }

    nonisolated static let partialNotice = String(localized: "前回の状態の一部を読めなかったため、読めたところから復元しました。元のファイルは保存場所に残してあります。")

    private func read(_ url: URL) -> BrowserState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try StateMigration.decode(data) { version in
                // 移行の前に、元のファイルを state.v<N>.json として残す
                let keep = directory.appending(path: "state.v\(version).json")
                if !DurableFile.exists(keep) {
                    try? DurableFile.write(data, to: keep)
                }
            }
        } catch {
            logger.error("\(url.lastPathComponent, privacy: .public) を読めない：\(String(describing: error), privacy: .private)")
            return nil
        }
    }

    /// 控えを新しい順に：state.prev.json と state.daily.json は書いた時刻、世代の控えは名前の日時で比べる
    private func backupsNewestFirst() -> [URL] {
        let fm = FileManager.default
        var dated: [(URL, Date)] = [prevURL, dailyURL].compactMap { url in
            guard DurableFile.exists(url) else { return nil }
            return (url, ((try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date) ?? .distantPast)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        for url in snapshots.list() {
            let stamp = String(url.lastPathComponent.dropFirst("state-".count).prefix(15))
            dated.append((url, formatter.date(from: stamp) ?? .distantPast))
        }
        // 同じ時刻なら、もとの並び（prev、daily、世代）を保つ
        return dated.enumerated().sorted { a, b in a.element.1 != b.element.1 ? a.element.1 > b.element.1 : a.offset < b.offset }.map(\.element.0)
    }

    /// state.json が読めないとき、写しから読む。読めた写しを state.json に戻し、読めなかった state.json は残す
    private func readMirror() -> BrowserState? {
        guard let state = read(mirrorURL) else { return nil }
        logger.error("state.json を読めず、同じ中身の写しから読んだ")
        DurableFile.moveAside(stateURL, now: now())
        Self.copyReplacing(mirrorURL, to: stateURL)
        return state
    }

    private func salvage(_ url: URL) -> StateSalvage.Result? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return StateSalvage.salvage(data)
    }

    // MARK: - 書き込み

    /// まとめて書く。構造の変更は 0.5 秒後、題名・URL だけの変更は 15 秒後。先に予約した書き込みの方が早ければ、それに任せる
    /// （書くのはそのときの最新の状態）。題名の変更のあとに構造の変更が来たら、0.5 秒後へ早める
    func scheduleSave(_ state: BrowserState, change: StateChange = .structure) {
        latest = state
        let deadline = ContinuousClock.now + (change == .structure ? Self.debounce : contentDebounce)
        if let pendingDeadline, pendingDeadline <= deadline { return }
        pending?.cancel()
        pendingDeadline = deadline
        pending = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard let self, !Task.isCancelled else { return }
            self.pending = nil
            self.pendingDeadline = nil
            self.flush(sync: false)
        }
    }

    /// 書き込みを予約しているか（テスト用）
    var hasPendingSave: Bool { pending != nil }

    /// 終了時とスリープ前：同期で書き切る
    func saveNow(_ state: BrowserState) {
        latest = state
        pending?.cancel()
        pending = nil
        pendingDeadline = nil
        flush(sync: true)
    }

    /// エンコードも書き込みのキューで行う（タブが多いと数十 ms かかるので、メインを止めない）
    func flush(sync: Bool) {
        guard !isReadOnly, let state = latest else { return }
        latest = nil
        let job = writeJob(state)
        if sync { queue.sync(execute: job) } else { queue.async(execute: job) }
    }

    private func writeJob(_ state: BrowserState) -> @Sendable () -> Void {
        let stateURL = stateURL, dailyURL = dailyURL, mirrorURL = mirrorURL, directory = directory, snapshots = snapshots
        let date = now()
        let calendar = calendar
        let logger = logger
        return {
            let data: Data
            do {
                data = try StateCoding.encoder().encode(state)
            } catch {
                logger.error("エンコードに失敗：\(String(describing: error), privacy: .private)")
                return
            }
            let fm = FileManager.default
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let hasState = fm.fileExists(atPath: stateURL.path)
            // その日の最初の書き込みの前に、それまでの state.json を state.daily.json に写す。
            // 時計が戻ったときも、日付が違えば写す（先の日付のまま止まらない）
            let dailyDate = (try? fm.attributesOfItem(atPath: dailyURL.path)[.modificationDate]) as? Date
            if hasState, dailyDate.map({ !calendar.isDate($0, inSameDayAs: date) }) ?? true {
                if DurableFile.exists(dailyURL), !Self.isReadable(dailyURL) { DurableFile.moveAside(dailyURL, now: date) }
                Self.copyReplacing(stateURL, to: dailyURL)
                // 日付の判定を同じ時計で行うため、写した時刻を記す
                try? fm.setAttributes([.modificationDate: date], ofItemAtPath: dailyURL.path)
            }
            // 読み戻せないものでは置き換えない（次の起動で読めず、控えに落ちる）
            do {
                _ = try StateMigration.decode(data) { _ in }
            } catch {
                logger.error("書こうとした状態を読み戻せない。state.json は前のまま：\(String(describing: error), privacy: .private)")
                try? DurableFile.write(data, to: directory.appending(path: "state.unreadable.json"))
                return
            }
            do {
                try DurableFile.write(data, to: stateURL)
            } catch {
                logger.error("state.json の書き込みに失敗：\(String(describing: error), privacy: .public)")
                return
            }
            // 写しは前回の state.json と同じ中身なので、壊れていても残さずに置き換えてよい
            try? DurableFile.write(data, to: mirrorURL)
            // その時間の最初の書き込みで、世代の控えを置く（初めての起動の日にも控えができる）
            if !snapshots.hasSnapshot(hourOf: date) { snapshots.take(data, at: date) }
        }
    }

    /// 書き込みの完了を待つ（テスト用）
    func waitForWrites() {
        queue.sync {}
    }

    /// 履歴を消したとき・プロファイルを消したとき（7.4、13 章）：`state` を今すぐ書き、すべての控えをその中身に置き換える。
    /// 控え（`state.prev.json`・`state.daily.json`・`backups/state-*.json`）には、消した URL と題名（閉じたタブ、消したプロファイルのタブ）が
    /// 残っているので、どれも今の状態の写しにする（古い世代は失う）。移行の前の写し（`state.v<N>.json`）・読み戻せなかった状態
    /// （`state.unreadable.json`）・読めずに脇へ残した状態（`state.*broken-*`）も、同じものが残るので消す。
    /// 安全のため、state.json と写しを書けて読み戻せてから、ほかを置き換える。書けなければ何も消さない
    func replaceBackups(with state: BrowserState) {
        guard !isReadOnly else { return }
        latest = nil
        pending?.cancel()
        pending = nil
        // 締め切りも外す（残すと、以後の scheduleSave がどれも「もっと早い予約がある」とみなして何も予約しない）
        pendingDeadline = nil
        let stateURL = stateURL, mirrorURL = mirrorURL, prevURL = prevURL, dailyURL = dailyURL
        let directory = directory, snapshots = snapshots, logger = logger
        let date = now()
        queue.sync {
            let data: Data
            do {
                data = try StateCoding.encoder().encode(state)
                _ = try StateMigration.decode(data) { _ in }
                try DurableFile.write(data, to: stateURL)
                try DurableFile.write(data, to: mirrorURL)
            } catch {
                logger.error("控えを置き換える前に、今の状態を書けない：\(String(describing: error), privacy: .private)")
                return
            }
            let fm = FileManager.default
            for url in [prevURL, dailyURL] where DurableFile.exists(url) {
                if (try? DurableFile.write(data, to: url)) == nil { try? fm.removeItem(at: url) }
                try? fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            }
            snapshots.replaceAll(with: data, at: date)
            let names = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where Self.isStaleCopy(name) {
                try? fm.removeItem(at: directory.appending(path: name))
            }
        }
    }

    /// 消した記録を含みうる、状態の古い写しの名前（`state.v1.json`、`state.unreadable.json`、`state.broken-….json`、`state.prev.broken-….json` など）
    nonisolated static func isStaleCopy(_ name: String) -> Bool {
        guard name.hasPrefix("state.") else { return false }
        if name == "state.unreadable.json" || name.contains(".broken-") { return true }
        let rest = name.dropFirst("state.v".count)
        return name.hasPrefix("state.v") && name.hasSuffix(".json") && rest.dropLast(".json".count).allSatisfy(\.isNumber) && rest.count > ".json".count
    }

    // MARK: - 部品

    nonisolated private static func isReadable(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return (try? StateMigration.decode(data) { _ in }) != nil
    }

    nonisolated private static func copyReplacing(_ source: URL, to destination: URL) {
        guard let data = try? Data(contentsOf: source) else { return }
        try? DurableFile.write(data, to: destination)
    }
}

/// 版の移行（13 章）。版 N から N+1 への純粋な関数を順に適用する
enum StateMigration {
    enum Failure: Error { case noVersion, newerThanApp(Int) }

    /// 版 N の JSON を版 N+1 にする関数。キーは N
    typealias Step = @Sendable ([String: Any]) -> [String: Any]
    static let steps: [Int: Step] = [1: addWindows]

    /// 1 → 2：ウィンドウごとの見え方（9.16）。それまでの 1 枚のウィンドウを、今の値（表示中の Space、Space ごとの選択と分割、
    /// サイドバーと URL バー）から作る。形の崩れた値は飛ばす（読んだあと repaired() で直す）
    static let addWindows: Step = { json in
        var json = json
        let id = UUID().uuidString
        let settings = json["settings"] as? [String: Any] ?? [:]
        let defaults = Settings.default
        let spaces = (json["spaces"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        let views: [[String: Any]] = spaces.compactMap { space in
            guard let spaceID = space["id"] as? String else { return nil }
            var view: [String: Any] = ["spaceID": spaceID]
            if let selected = space["selectedTabID"] as? String { view["selectedTabID"] = selected }
            if let split = space["split"] as? [String: Any] { view["split"] = split }
            return view.count > 1 ? view : nil
        }
        let window: [String: Any] = [
            "id": id,
            "activeSpaceID": json["activeSpaceID"] as? String ?? (spaces.first?["id"] as? String) ?? UUID().uuidString,
            "spaces": views,
            "sidebarWidth": (settings["sidebarWidth"] as? Double) ?? defaults.sidebarWidth,
            "sidebarPinned": (settings["sidebarPinned"] as? Bool) ?? defaults.sidebarPinned,
            "urlBar": (settings["urlBar"] as? String).flatMap(URLBarMode.init(rawValue:))?.rawValue ?? defaults.urlBar.rawValue,
        ]
        json["windows"] = [window]
        json["focusedWindowID"] = id
        return json
    }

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
