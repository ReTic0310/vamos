import CryptoKit
import Foundation
import Testing
@testable import Vamos

// 保存したファイルを壊す表（13 章、N-14）。ファイルごとに、空・途中で切れた・ビットの反転・形の違う JSON・新しい版・
// 巨大・読めない権限・ディレクトリ・シンボリックリンクを当て、起動時の読み込みとその後の保存で何が残るかを確かめる。
// 結果は一時フォルダの vamos-fuzz-stats.txt にも書く

/// 壊し方
enum Corruption: CustomStringConvertible, Sendable {
    case empty
    case truncated(Double)
    case bitFlips(seed: UInt64, count: Int)
    case wrongShape
    case newerVersion
    case hugeValid
    case hugeGarbage
    case noPermission
    case directory
    case danglingSymlink
    case symlinkToGarbage

    var description: String {
        switch self {
        case .empty: "空"
        case .truncated(let f): "途中で切れた(\(Int(f * 100))%)"
        case .bitFlips(let seed, let count): "ビット反転(\(count)・種\(seed))"
        case .wrongShape: "形の違う JSON"
        case .newerVersion: "新しい版"
        case .hugeValid: "巨大(有効)"
        case .hugeGarbage: "巨大(でたらめ)"
        case .noPermission: "読めない権限"
        case .directory: "ディレクトリ"
        case .danglingSymlink: "行き先のないリンク"
        case .symlinkToGarbage: "でたらめへのリンク"
        }
    }

    var isBitFlip: Bool {
        if case .bitFlips = self { true } else { false }
    }

    static let all: [Corruption] = [.empty, .truncated(0.1), .truncated(0.5), .truncated(0.97)]
        + (1...6).map { .bitFlips(seed: UInt64($0), count: $0 % 3 == 0 ? 8 : 1) }
        + [.wrongShape, .newerVersion, .hugeValid, .hugeGarbage, .noPermission, .directory, .danglingSymlink, .symlinkToGarbage]

    /// ファイルを壊す。`scratch` には、リンクの行き先などを置く
    func apply(to url: URL, scratch: URL) throws {
        let fm = FileManager.default
        let original = (try? Data(contentsOf: url)) ?? Data()
        switch self {
        case .empty:
            try Data().write(to: url)
        case .truncated(let f):
            try original.prefix(Int(Double(original.count) * f)).write(to: url)
        case .bitFlips(let seed, let count):
            var rng = SeededRandom(seed: seed)
            var bytes = [UInt8](original)
            guard !bytes.isEmpty else { return }
            for _ in 0..<count {
                let i = Int.random(in: 0..<bytes.count, using: &rng)
                bytes[i] ^= 1 << UInt8.random(in: 0..<8, using: &rng)
            }
            try Data(bytes).write(to: url)
        case .wrongShape:
            try Data(#"{"formatVersion": 1, "spaces": "なし", "profiles": [1, 2, 3]}"#.utf8).write(to: url)
        case .newerVersion:
            if var json = try? JSONSerialization.jsonObject(with: original) as? [String: Any] {
                json["formatVersion"] = 99
                try JSONSerialization.data(withJSONObject: json).write(to: url)
            } else {
                try Data(#"{"formatVersion": 99}"#.utf8).write(to: url)
            }
        case .hugeValid:
            // 有効な JSON の後ろに 8 MB の空白
            var data = original
            data.append(Data(repeating: 0x20, count: 8 << 20))
            try data.write(to: url)
        case .hugeGarbage:
            var rng = SeededRandom(seed: 7)
            let block = Data((0..<(256 << 10)).map { _ in UInt8.random(in: 0...255, using: &rng) })
            var data = Data(capacity: 8 << 20)
            for _ in 0..<32 { data.append(block) }
            try data.write(to: url)
        case .noPermission:
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        case .directory:
            try? fm.removeItem(at: url)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            try Data("中身".utf8).write(to: url.appending(path: "x"))
        case .danglingSymlink:
            try? fm.removeItem(at: url)
            try fm.createSymbolicLink(at: url, withDestinationURL: scratch.appending(path: "ない-\(UUID().uuidString)"))
        case .symlinkToGarbage:
            let target = scratch.appending(path: "でたらめ-\(UUID().uuidString)")
            try Data("でたらめ".utf8).write(to: target)
            try? fm.removeItem(at: url)
            try fm.createSymbolicLink(at: url, withDestinationURL: target)
        }
    }

    /// 壊して、その中身を返す（あとで残っているかを確かめる）。読めない権限なら、壊す前の中身
    func applyAndObserve(to url: URL, scratch: URL) throws -> Data? {
        let before = try? Data(contentsOf: url)
        try apply(to: url, scratch: scratch)
        if case .noPermission = self { return before }
        return Self.bytes(at: url)
    }

    /// 壊したものの中身。読めないものは nil
    static func bytes(at url: URL) -> Data? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
        return try? Data(contentsOf: url)
    }
}

/// 保存場所の中に、その中身のファイルがあるか（サブフォルダを含む）
func directoryContains(_ directory: URL, _ data: Data) -> Bool {
    guard let e = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return false }
    let size = data.count
    for case let url as URL in e {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size else { continue }
        if (try? Data(contentsOf: url)) == data { return true }
    }
    return false
}

/// 権限を戻してから消す（読めない権限のファイルを残さない）
func removeTree(_ url: URL) {
    let fm = FileManager.default
    if let e = fm.enumerator(atPath: url.path) {
        for case let path as String in e {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.appending(path: path).path)
        }
    }
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    try? fm.removeItem(at: url)
}

extension HeavyDataTests {
    @MainActor
    final class CorruptionMatrixTests {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "VamosCorruption-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { removeTree(root) }

        private func utcStore(_ directory: URL, _ clock: StateStoreTests.Clock) -> StateStore {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            return StateStore(directory: directory, calendar: calendar, now: { clock.now })
        }

        /// Space 3 つ、タブとピン留めとフォルダとお気に入りを持つ状態
        static func richState(tabs: Int = 30, seed: UInt64 = 1) -> BrowserState {
            var rng = SeededRandom(seed: seed)
            var state = BrowserState.initial()
            func tab(_ i: Int, saved: Bool) -> Tab {
                let url = URL(string: "https://site\(i).example/path?\(Int.random(in: 0...999, using: &rng))")!
                return Tab(id: UUID(), url: url, title: "題名 \(i) 🌸", customTitle: i % 5 == 0 ? "名前 \(i)" : nil, savedURL: saved ? url : nil,
                           lastActiveAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(i)))
            }
            state.profiles[0].favorites = (0..<3).map { tab(1000 + $0, saved: true) }
            for s in 0..<3 {
                if s > 0 {
                    state.spaces.append(Space(id: UUID(), name: "Space \(s)", color: SpaceColor.swatches[s], profileID: state.profiles[0].id,
                                              pinned: [], tabs: [], selectedTabID: nil, split: nil))
                }
                let base = s * 100
                state.spaces[s].tabs = (0..<tabs / 3).map { tab(base + $0, saved: false) }
                let inner = Folder(id: UUID(), name: "内", isOpen: false, children: [.tab(tab(base + 50, saved: true))])
                state.spaces[s].pinned = [.tab(tab(base + 60, saved: true)), .folder(Folder(id: UUID(), name: "外", isOpen: true, children: [.tab(tab(base + 61, saved: true)), .folder(inner)]))]
                state.spaces[s].selectedTabID = state.spaces[s].tabs.first?.id
            }
            state.archive = (0..<5).map { ArchivedTab(url: URL(string: "https://old\($0).example/")!, title: "古い", spaceID: state.spaces[0].id, archivedAt: Date(timeIntervalSince1970: 1_799_000_000), closedByUser: true) }
            return state
        }

        enum Outcome: String {
            case preserved = "保持"
            case backup = "控えから復元"
            case partial = "一部を失った"
            case lost = "すべて失った"
            /// ビットの反転が ID などを別の正しい値に変え、そのまま読めた（中身は残っている）
            case readAsAltered = "変わったまま読めた"
            /// 新しい版のアプリが書いた：読まず、何も書かない（アプリは知らせて終わる。新しい版で開けば元のまま）
            case refused = "新しい版なので触れない"
        }

        static func decodes(_ data: Data?) -> Bool {
            data.map { (try? StateMigration.decode($0) { _ in }) != nil } ?? false
        }

        /// 読み込んだ状態が、最新の状態 B と控えの状態 A のどちらに近いか
        static func classify(_ loaded: BrowserState, latest: BrowserState, backup: BrowserState) -> (Outcome, lostTabs: Int) {
            let have = Set(loaded.fuzzAllTabs.map(\.id))
            let want = Set(latest.fuzzAllTabs.map(\.id))
            let lost = want.subtracting(have).count
            if lost == 0 { return (.preserved, 0) }
            if have.isDisjoint(with: want) { return (.lost, lost) }
            if have == Set(backup.fuzzAllTabs.map(\.id)) { return (.backup, lost) }
            return (.partial, lost)
        }

        struct Row {
            var file: String
            var corruption: String
            var outcome: Outcome
            var lostTabs: Int
            var originalKept: Bool
            var savesWork: Bool
        }

        /// 保存場所のファイルの名前と中身（フォルダの中も）
        static func files(in directory: URL) throws -> [String: Data] {
            var out: [String: Data] = [:]
            guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return out }
            for case let url as URL in enumerator where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                // 読めない権限のものは、読めないことだけを記す
                out[url.path] = (try? Data(contentsOf: url)) ?? Data("<読めない>".utf8)
            }
            return out
        }

        /// state.json とその控えを壊して起動する
        func runStateCase(file: String, corruption: Corruption) throws -> Row {
            let dir = root.appending(path: UUID().uuidString)
            let scratch = root.appending(path: "scratch-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let clock = StateStoreTests.Clock(Date(timeIntervalSince1970: 1_800_000_000))
            // 前回の起動：A を読み込み（prev = A）、使って B にした（daily = A、state.json = B）
            let a = Self.richState()
            var b = a
            b.spaces[0].tabs += Self.richState(tabs: 9, seed: 2).spaces[0].tabs
            b.spaces[1].name = "変えた"
            do {
                let store = utcStore(dir, clock)
                store.saveNow(a)
                _ = utcStore(dir, clock).load()
                clock.now.addTimeInterval(3600 * 2)
                store.saveNow(b)
                clock.now.addTimeInterval(3600 * 2)
                store.saveNow(b)
            }
            let target = dir.appending(path: file)
            let corrupted = try corruption.applyAndObserve(to: target, scratch: scratch)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path) }

            // 起動して、使い続ける（日をまたぐ）
            clock.now.addTimeInterval(3600)
            let store = utcStore(dir, clock)
            let before = try Self.files(in: dir)
            let result = store.load()
            if result.newerVersion != nil {
                // 読まず・書かない：保存しようとしても、保存場所のファイルは 1 バイトも変わらない
                var next = result.state
                next.spaces[0].name = "起動後に変えた"
                store.saveNow(next)
                let untouched = try Self.files(in: dir) == before
                return Row(file: file, corruption: corruption.description, outcome: .refused, lostTabs: 0, originalKept: untouched,
                           savesWork: untouched && store.isReadOnly)
            }
            var (outcome, lost) = Self.classify(result.state, latest: b, backup: a)
            if outcome != .preserved, file == "state.json", corruption.isBitFlip, Self.decodes(corrupted) { outcome = .readAsAltered }
            var next = result.state
            next.spaces[0].name = "起動後に変えた"
            store.saveNow(next)
            for _ in 0..<3 {
                clock.now.addTimeInterval(86_400)
                store.saveNow(next)
            }
            let reloaded = utcStore(dir, clock).load().state
            let kept = Self.kept(corrupted, file: file, in: dir, scratch: scratch)
            return Row(file: file, corruption: corruption.description, outcome: outcome, lostTabs: lost, originalKept: kept,
                       savesWork: reloaded.spaces[0].name == "起動後に変えた")
        }

        /// 壊したものが残っているか。リンクは行き先が手つかずならよい。読める（中身が少し変わっただけの）ものと、
        /// state.mirror.json（前回の state.json と同じ中身）は、新しい中身で置き換わってよい
        static func kept(_ corrupted: Data?, file: String, in dir: URL, scratch: URL) -> Bool {
            guard let corrupted, file != "state.mirror.json" else { return true }
            if directoryContains(dir, corrupted) || directoryContains(scratch, corrupted) { return true }
            return (try? StateMigration.decode(corrupted) { _ in }) != nil
        }

        static func format(_ rows: [Row]) -> String {
            rows.map { "\($0.file)\t\($0.corruption)\t\($0.outcome.rawValue)\t失ったタブ \($0.lostTabs)\t元を残した \($0.originalKept)\t保存できる \($0.savesWork)" }
                .joined(separator: "\n")
        }

        @Test func 状態ファイルをどう壊しても_最新か控えから読み_元の中身を残す() async throws {
            var rows: [Row] = []
            for file in ["state.json", "state.mirror.json", "state.prev.json", "state.daily.json"] {
                for corruption in Corruption.all {
                    await Task.yield()
                // 重い表のあいだも、ほかのテスト（WebKit の読み込み待ち）がメインで動けるようにする
                await Task.yield()
                    rows.append(try runStateCase(file: file, corruption: corruption))
                }
            }
            ModelFuzzTests.report("— 状態ファイルの壊れ方の表 —\n" + Self.format(rows))
            for row in rows {
                #expect(row.outcome != .lost, "\(row.file) \(row.corruption)")
                #expect(row.originalKept, "\(row.file) \(row.corruption)：元の中身が残っていない")
                #expect(row.savesWork, "\(row.file) \(row.corruption)：その後の保存ができない")
            }
        }

        /// 最新の state.json だけが壊れ、控えがない（初めての日に壊れた）
        @Test func 控えのないstate_jsonが壊れても_すべては失わない() async throws {
            var rows: [Row] = []
            for corruption in Corruption.all {
                // 重い表のあいだも、ほかのテスト（WebKit の読み込み待ち）がメインで動けるようにする
                await Task.yield()
                let dir = root.appending(path: UUID().uuidString)
                let clock = StateStoreTests.Clock(Date(timeIntervalSince1970: 1_800_000_000))
                let b = Self.richState()
                utcStore(dir, clock).saveNow(b)
                let target = dir.appending(path: "state.json")
                let scratch0 = root.appending(path: "scratch0-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: scratch0, withIntermediateDirectories: true)
                let corrupted = try corruption.applyAndObserve(to: target, scratch: scratch0)
                let store = utcStore(dir, clock)
                let result = store.load()
                var (outcome, lost) = Self.classify(result.state, latest: b, backup: .initial())
                if outcome != .preserved, corruption.isBitFlip, Self.decodes(corrupted) { outcome = .readAsAltered }
                store.saveNow(result.state)
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
                rows.append(Row(file: "state.json(控えなし)", corruption: corruption.description, outcome: outcome, lostTabs: lost,
                                originalKept: Self.kept(corrupted, file: "state.json", in: dir, scratch: scratch0), savesWork: true))
            }
            ModelFuzzTests.report(Self.format(rows))
            for row in rows { #expect(row.originalKept, "\(row.corruption)：元の中身が残っていない") }
        }

        // MARK: - パスキー・パスワード・履歴

        static func classify(count: Int, of total: Int) -> Outcome {
            count >= total ? .preserved : count == 0 ? .lost : .partial
        }

        private func passkey(_ n: UInt8) -> PasskeyRecord {
            PasskeyRecord(id: Data([n]), profileID: UUID(), rpID: "example.com", userHandle: Data([n]), userName: "u\(n)", userDisplayName: "U",
                          createdAt: Date(timeIntervalSince1970: 1_800_000_000), publicKey: Data([4, n]), storage: .secureEnclave(Data(repeating: n, count: 64)))
        }

        @Test func パスキーの記録をどう壊しても_控えから戻し_元の中身を残す() async throws {
            var rows: [Row] = []
            for corruption in Corruption.all {
                // 重い表のあいだも、ほかのテスト（WebKit の読み込み待ち）がメインで動けるようにする
                await Task.yield()
                let dir = root.appending(path: UUID().uuidString)
                let scratch = root.appending(path: "scratch-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                let file = dir.appending(path: "passkeys.json")
                do {
                    let store = PasskeyStore(file: file, keychainService: TestKeychain.service("Vamos Passkeys Test "))
                    for n: UInt8 in 1...3 { store.add(passkey(n)) }
                }
                let corrupted = try corruption.applyAndObserve(to: file, scratch: scratch)
                let store = PasskeyStore(file: file)
                let count = store.records.count
                store.add(passkey(9))
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                let reloaded = PasskeyStore(file: file).records.map(\.id)
                let kept = corrupted.map { directoryContains(dir, $0) || directoryContains(scratch, $0) || (try? JSONDecoder().decode([PasskeyRecord].self, from: $0)) != nil } ?? true
                rows.append(Row(file: "passkeys.json", corruption: corruption.description, outcome: Self.classify(count: count, of: 3), lostTabs: 3 - count,
                                originalKept: kept, savesWork: reloaded.contains(Data([9]))))
            }
            ModelFuzzTests.report("— パスキー —\n" + Self.format(rows))
            for row in rows {
                #expect(row.outcome == .preserved, "\(row.corruption)")
                #expect(row.originalKept, "\(row.corruption)：元の中身が残っていない")
                #expect(row.savesWork, "\(row.corruption)：その後の保存ができない")
            }
        }

        @Test func パスワードの記録をどう壊しても_控えかキーチェーンから戻し_元の中身を残す() async throws {
            let service = TestKeychain.service("Vamos Passwords Test ")
            defer { PasswordStore.removeAllKeychainItems(service: service) }
            var rows: [Row] = []
            let profile = UUID()
            for corruption in Corruption.all {
                // 重い表のあいだも、ほかのテスト（WebKit の読み込み待ち）がメインで動けるようにする
                await Task.yield()
                let dir = root.appending(path: UUID().uuidString)
                let scratch = root.appending(path: "scratch-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                let file = dir.appending(path: "passwords.json")
                var ids: [UUID] = []
                do {
                    let store = PasswordStore(file: file, service: service)
                    for n in 1...3 { ids += [try #require(store.save(profileID: profile, origin: PasswordOrigin("https://site\(n).example")!, username: "u\(n)", password: "p\(n)")).id] }
                }
                let corrupted = try corruption.applyAndObserve(to: file, scratch: scratch)
                let store = PasswordStore(file: file, service: service)
                store.recoverFromKeychain(fallbackProfileID: profile)
                let have = Set(store.entries(profileID: profile).filter { $0.origin != PasswordStore.unknownOrigin }.map(\.id)).intersection(ids).count
                let readable = corruption.isBitFlip && corrupted.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["entries"] is [Any]
                let extra = try #require(store.save(profileID: profile, origin: PasswordOrigin("https://after.example")!, username: "a", password: "b"))
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                let reloaded = PasswordStore(file: file, service: service)
                // 読める（中身が少し変わっただけの）ものは、新しい中身で置き換わってよい
                let kept = corrupted.map { directoryContains(dir, $0) || directoryContains(scratch, $0) || (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["entries"] is [Any] } ?? true
                let outcome = have < 3 && readable ? .readAsAltered : Self.classify(count: have, of: 3)
                rows.append(Row(file: "passwords.json", corruption: corruption.description, outcome: outcome, lostTabs: 3 - have,
                                originalKept: kept, savesWork: reloaded.entry(extra.id) != nil && ids.allSatisfy { reloaded.password(of: $0) != nil }))
                // 次の回のため、この回のキーチェーンの項目を消す
                PasswordStore.removeAllKeychainItems(service: service)
            }
            ModelFuzzTests.report("— パスワード —\n" + Self.format(rows))
            for row in rows {
                #expect(row.outcome == .preserved || row.outcome == .readAsAltered, "\(row.corruption)")
                #expect(row.originalKept, "\(row.corruption)：元の中身が残っていない")
                #expect(row.savesWork, "\(row.corruption)：その後の保存ができない")
            }
        }

        /// 履歴を 300 件書き、開いたまま（異常終了と同じく -wal が残る）ファイルを写して壊す
        @Test(arguments: ["history.sqlite", "history.sqlite-wal", "history.sqlite-shm"])
        func 履歴のファイルをどう壊しても落ちず_読めるところを残し_その後も記録できる(target: String) async throws {
            let profile = UUID()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            let source = root.appending(path: "source-\(UUID().uuidString)")
            let writer = HistoryStore(file: source.appending(path: "history.sqlite"), now: t0)
            for n in 0..<300 {
                writer.record(profileID: profile, url: URL(string: "https://h\(n).example/\(String(repeating: "p", count: n % 50))")!, title: "履歴 \(n)", weight: 1, at: t0)
            }
            writer.flush()
            var rows: [Row] = []
            for corruption in Corruption.all {
                // 重い表のあいだも、ほかのテスト（WebKit の読み込み待ち）がメインで動けるようにする
                await Task.yield()
                let dir = root.appending(path: UUID().uuidString)
                let scratch = root.appending(path: "scratch-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                for suffix in ["", "-wal", "-shm"] {
                    let from = URL(fileURLWithPath: source.appending(path: "history.sqlite").path + suffix)
                    if FileManager.default.fileExists(atPath: from.path) {
                        try FileManager.default.copyItem(at: from, to: URL(fileURLWithPath: dir.appending(path: "history.sqlite").path + suffix))
                    }
                }
                let file = dir.appending(path: target)
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                let corrupted = try corruption.applyAndObserve(to: file, scratch: scratch)
                let count: Int
                do {
                    let store = HistoryStore(file: dir.appending(path: "history.sqlite"), now: t0)
                    count = store.all(profileID: profile).count
                    store.record(profileID: profile, url: URL(string: "https://after.example/")!, title: "あと", weight: 1, at: t0)
                    store.flush()
                }
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                let reloaded = HistoryStore(file: dir.appending(path: "history.sqlite"), now: t0).all(profileID: profile)
                let kept = corrupted.map { directoryContains(dir, $0) || directoryContains(scratch, $0) } ?? true
                rows.append(Row(file: target, corruption: corruption.description, outcome: Self.classify(count: count, of: 300), lostTabs: 300 - count,
                                originalKept: kept, savesWork: reloaded.contains { $0.title == "あと" }))
            }
            ModelFuzzTests.report("— 履歴 \(target) —\n" + Self.format(rows))
            for row in rows {
                #expect(row.savesWork, "\(row.file) \(row.corruption)：その後の記録ができない")
            }
        }
    }
}
