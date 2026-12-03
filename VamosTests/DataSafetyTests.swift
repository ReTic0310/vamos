import Foundation
import Security
import Testing
@testable import Vamos

// ファズと壊れ方の表で見つかった、データを失う道の回帰テスト（13 章、N-13、N-14）

extension HeavyDataTests {
    @MainActor
    final class DataSafetyTests {
        let directory: URL

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "VamosSafety-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        deinit { removeTree(directory) }

        private func tab(_ url: String = "https://example.com/", saved: Bool = false) -> Tab {
            let url = URL(string: url)!
            return Tab(id: UUID(), url: url, title: "T", customTitle: nil, savedURL: saved ? url : nil, lastActiveAt: Date(timeIntervalSince1970: 1_800_000_000))
        }

        private func utcStore(_ clock: StateStoreTests.Clock, timeZone: String = "UTC") -> StateStore {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: timeZone)!
            return StateStore(directory: directory, calendar: calendar, now: { clock.now })
        }

        // MARK: - 状態の中身

        /// 深すぎる入れ子は JSON の上限（512 段）を超えて書けず、それ以後の変更がひとつも保存されなかった（2000 段では落ちた）
        @Test func フォルダの入れ子は上限で止まり_深い状態も中身を失わずに保存できる() throws {
            let browser = Browser(state: .initial())
            var parent: UUID?
            for _ in 0..<200 { parent = browser.createFolder(parent: parent) }
            #expect(browser.activeSpace.pinned.folderDepth == Folder.maxDepth)

            // すでに深い状態（取り込みや前の版から）：読み込むときにほどき、タブは残す
            var state = BrowserState.initial()
            var node = Node.tab(tab(saved: true))
            for _ in 0..<300 { node = .folder(Folder(id: UUID(), name: "F", isOpen: true, children: [node])) }
            state.spaces[0].pinned = [node]
            let repaired = Browser(state: state).state
            #expect(repaired.spaces[0].pinned.folderDepth == Folder.maxDepth)
            #expect(repaired.fuzzAllTabs.map(\.id) == state.fuzzAllTabs.map(\.id))
            let store = StateStore(directory: directory)
            store.saveNow(repaired)
            #expect(StateStore(directory: directory).load().state == repaired)
        }

        /// フォルダを、入れ子の上限を超えるところへは移さない
        @Test func 深いフォルダの中へフォルダを移しても上限を超えない() {
            let browser = Browser(state: .initial())
            var parent: UUID?
            for _ in 0..<Folder.maxDepth { parent = browser.createFolder(parent: parent) }
            let other = browser.createFolder()
            browser.createFolder(parent: other)
            browser.move(other, to: .pinned(parent: parent, index: 0))
            #expect(browser.activeSpace.pinned.folderDepth == Folder.maxDepth)
            #expect(browser.activeSpace.pinned.folder(other) != nil)
        }

        /// 読み戻せない URL（空など）が 1 つあると、書けても state.json 全体が読めなくなった
        @Test func 読み戻せないURLが1つあっても状態全体は失わない() throws {
            let empty = try #require(URLComponents().url)
            let browser = Browser(state: .initial())
            let a = browser.openTab(url: URL(string: "https://keep.example/")!, origin: .user, select: true)
            let b = browser.openTab(url: empty, origin: .user, select: true)
            let store = StateStore(directory: directory)
            store.saveNow(browser.state)
            let result = StateStore(directory: directory).load()
            #expect(result.notice == nil)
            #expect(result.state.fuzzAllTabs.map(\.id) == [b, a])
            #expect(result.state.tab(b)?.url.absoluteString == "about:blank")

            // 前の版が書いてしまったファイル：URL だけ代わりにして読む
            var json = try JSONSerialization.jsonObject(with: StateCoding.encoder().encode(browser.state)) as! [String: Any]
            var spaces = json["spaces"] as! [[String: Any]]
            var tabs = spaces[0]["tabs"] as! [[String: Any]]
            tabs[0]["url"] = ""
            spaces[0]["tabs"] = tabs
            json["spaces"] = spaces
            try JSONSerialization.data(withJSONObject: json).write(to: store.stateURL)
            try? FileManager.default.removeItem(at: store.mirrorURL)
            #expect(StateStore(directory: directory).load().state.fuzzAllTabs.count == 2)
        }

        /// NaN・無限大があるとエンコードが投げ、それ以後の変更がひとつも保存されなかった
        @Test func 数でない値があっても保存が止まらない() throws {
            var state = BrowserState.initial()
            state.spaces[0].theme = SpaceTheme(mode: .dark, extra: [], grain: .nan, intensity: .infinity)
            state.spaces[0].name = "保存される"
            let store = StateStore(directory: directory)
            store.saveNow(state)
            let loaded = StateStore(directory: directory).load().state
            #expect(loaded.spaces[0].name == "保存される")
            #expect(loaded.spaces[0].theme?.grain == SpaceTheme().grain)

            let browser = Browser(state: .initial())
            browser.updateSpace(browser.activeSpace.id, theme: SpaceTheme(mode: .auto, extra: [], grain: -.infinity, intensity: 7))
            #expect(browser.activeSpace.theme?.grain == SpaceTheme().grain)
            #expect(browser.activeSpace.theme?.intensity == 1)
        }

        /// 自分を子に持つ壊れた Arc のファイルで、取り込みが指数的に遅くなり止まらなかった
        @Test(.timeLimit(.minutes(1))) func Arcのファイルが循環していても取り込みはすぐ終わる() throws {
            let cyclic = """
            {"sidebar":{"containers":[{"spaces":[{"id":"S","title":"x","containerIDs":["pinned","P"]}],
            "items":[{"id":"P","childrenIds":["L","T"]},{"id":"L","childrenIds":["L","L","L","P","T"],"data":{"list":{}}},
            {"id":"T","childrenIds":[],"data":{"tab":{"savedURL":"https://a.example/","savedTitle":"A"}}}]}]}}
            """
            let started = ContinuousClock.now
            let result = try ArcImport.parse(Data(cyclic.utf8))
            #expect(ContinuousClock.now - started < .seconds(1))
            #expect(result.pinnedCount == 1)
        }

        // MARK: - state.json の控え

        /// 最新の state.json だけが壊れたとき、前回の起動時の控え（その回の変更をすべて失う）ではなく、同じ中身の写しから読む
        @Test func state_jsonが壊れても写しから最新を読む() throws {
            let store = StateStore(directory: directory)
            var state = BrowserState.initial()
            store.saveNow(state)
            _ = StateStore(directory: directory).load() // 前回の起動の控え
            state.spaces[0].tabs = [tab()]
            store.saveNow(state)
            let broken = Data("{\"formatVersion\":1,\"spa".utf8)
            try broken.write(to: store.stateURL)

            let result = StateStore(directory: directory).load()
            #expect(result.state == state)
            #expect(directoryContains(directory, broken))
        }

        /// 初めての日（控えがまだない）に state.json と写しの両方が壊れても、世代の控えから読む
        @Test func 初めての日に壊れても世代の控えから読む() throws {
            let clock = StateStoreTests.Clock(Date(timeIntervalSince1970: 1_800_000_000))
            var state = BrowserState.initial()
            state.spaces[0].tabs = [tab()]
            utcStore(clock).saveNow(state)
            try Data().write(to: utcStore(clock).stateURL)
            try Data().write(to: utcStore(clock).mirrorURL)
            #expect(utcStore(clock).load().state == state)
        }

        /// 1 か所だけ読めない（ビットの反転で ID や日時が壊れた）state.json は、控えに落とさずに読めるところを残す
        @Test func 一部だけ壊れたstate_jsonは読めるところを残し_元を残す() throws {
            var state = BrowserState.initial()
            state.spaces[0].tabs = (0..<5).map { _ in tab() }
            state.spaces[0].pinned = [.folder(Folder(id: UUID(), name: "F", isOpen: true, children: [.tab(tab(saved: true))]))]
            var json = try JSONSerialization.jsonObject(with: StateCoding.encoder().encode(state)) as! [String: Any]
            var spaces = json["spaces"] as! [[String: Any]]
            var tabs = spaces[0]["tabs"] as! [[String: Any]]
            tabs[1]["id"] = "壊れた ID"
            tabs[2]["lastActiveAt"] = "壊れた日時"
            tabs[3]["url"] = 42
            spaces[0]["tabs"] = tabs
            json["spaces"] = spaces
            let data = try JSONSerialization.data(withJSONObject: json)
            let store = StateStore(directory: directory)
            try data.write(to: store.stateURL)

            let result = store.load()
            #expect(result.notice == StateStore.partialNotice)
            #expect(result.state.spaces[0].tabs.count == 4) // URL のないものだけ落ちる
            #expect(result.state.fuzzAllTabs.count == 5)
            #expect(directoryContains(directory, data))
        }

        /// 時計が先へ進んでから戻ると、日ごとの控えが先の日付のまま、何日も作られなかった
        @Test func 時計が戻っても日ごとの控えを作る() throws {
            let clock = StateStoreTests.Clock(Date(timeIntervalSince1970: 1_800_000_000 + 30 * 86_400))
            let store = utcStore(clock)
            var state = BrowserState.initial()
            state.spaces[0].name = "未来"
            store.saveNow(state)
            store.saveNow(state) // 日ごとの控え（30 日先の日付）
            clock.now = Date(timeIntervalSince1970: 1_800_000_000)
            state.spaces[0].name = "今日"
            store.saveNow(state)
            state.spaces[0].name = "今日の二回目"
            store.saveNow(state)
            clock.now.addTimeInterval(86_400)
            state.spaces[0].name = "明日"
            store.saveNow(state)
            // 翌日の最初の書き込みの前の state.json が入る（先の日付のまま止まっていない）
            let daily = try StateCoding.decoder().decode(BrowserState.self, from: Data(contentsOf: store.dailyURL))
            #expect(daily.spaces[0].name == "今日の二回目")
        }

        /// 夏時間の切り替わる日も、1 日に 1 回だけ作る
        @Test func 夏時間の変わり目でも日ごとの控えは1日1回() throws {
            // 2027-11-07 01:30 EDT（この 1 時間後に 01:00 EST へ戻る）
            let clock = StateStoreTests.Clock(Date(timeIntervalSince1970: 1_825_565_400))
            let store = utcStore(clock, timeZone: "America/New_York")
            var state = BrowserState.initial()
            for name in ["一", "二", "三", "四"] {
                state.spaces[0].name = name
                store.saveNow(state)
                clock.now.addTimeInterval(3600) // 01:30 EDT → 01:30 EST → 02:30 → 03:30
            }
            let daily = try StateCoding.decoder().decode(BrowserState.self, from: Data(contentsOf: store.dailyURL))
            #expect(daily.spaces[0].name == "一")
        }

        @Test func 世代の控えは数と大きさに上限がある() async throws {
            let clock = StateStoreTests.Clock(Date(timeIntervalSince1970: 1_800_000_000))
            let store = utcStore(clock)
            var state = BrowserState.initial()
            // 30 日、30 分ごとに書く。途中で時計が 3 日戻る
            let count = 30 * 48
            for i in 0..<count {
                if i.isMultiple(of: 20) { await Task.yield() }
                state.spaces[0].name = "\(i)"
                store.saveNow(state)
                clock.now.addTimeInterval(i == 700 ? -3 * 86_400 : 1800)
            }
            let snapshots = store.snapshots.list()
            #expect(snapshots.count <= 24 + 7)
            #expect(snapshots.count >= 24)
            // 一番新しい控えは最後の時間のもの
            let newest = try StateCoding.decoder().decode(BrowserState.self, from: Data(contentsOf: snapshots[0]))
            #expect(Int(newest.spaces[0].name)! >= count - 2)

            var small = Snapshots(directory: directory.appending(path: "small"), name: "x")
            small.maxBytes = 3000
            for i in 0..<20 { small.take(Data(repeating: 1, count: 1000), at: Date(timeIntervalSince1970: 1_800_000_000 + Double(i) * 3600)) }
            #expect(small.list().count == 3)
        }

        // MARK: - 書き込みの邪魔

        /// 書きかけで落ちた一時ファイルが残っていても、読み込みと次の書き込みに影響しない
        @Test func 書きかけの一時ファイルが残っていても読める() throws {
            var state = BrowserState.initial()
            state.spaces[0].tabs = [tab()]
            let store = StateStore(directory: directory)
            store.saveNow(state)
            let encoded = try StateCoding.encoder().encode(state)
            try encoded.prefix(encoded.count / 2).write(to: directory.appending(path: ".state.json.\(UUID().uuidString).tmp"))
            try encoded.prefix(10).write(to: directory.appending(path: "state.json.sb-1234-xyz"))
            #expect(StateStore(directory: directory).load().state == state)
        }

        /// 予約した書き込みと、すぐの書き込みが入り混じっても、最後の状態が残り、ファイルは常に読める
        @Test func 入り混じった書き込みでも最後の状態が残る() async throws {
            let store = StateStore(directory: directory)
            var state = BrowserState.initial()
            for i in 0..<200 {
                state.spaces[0].name = "\(i)"
                if i.isMultiple(of: 7) { store.saveNow(state) } else { store.scheduleSave(state) }
                if i.isMultiple(of: 50) { try await Task.sleep(for: .milliseconds(600)) }
            }
            store.saveNow(state)
            store.waitForWrites()
            #expect(StateStore(directory: directory).load().state.spaces[0].name == "199")
        }

        /// 2 つの StateStore（2 つのアプリ）が同時に書いても、ファイルは壊れず、どちらかの完全な状態になる
        @Test func 同時に書いてもファイルは壊れない() async throws {
            let a = StateStore(directory: directory), b = StateStore(directory: directory)
            var sa = BrowserState.initial(), sb = BrowserState.initial()
            sa.spaces[0].name = "A"
            sb.spaces[0].name = "B"
            sa.spaces[0].tabs = (0..<300).map { _ in tab() }
            sb.spaces[0].tabs = (0..<300).map { _ in tab() }
            let readerDirectory = directory
            // 書いているあいだ、別のスレッドで読み続ける
            let reader = Task.detached {
                var bad = 0
                for _ in 0..<300 {
                    if let data = try? Data(contentsOf: readerDirectory.appending(path: "state.json")),
                       (try? StateMigration.decode(data) { _ in }) == nil { bad += 1 }
                }
                return bad
            }
            for _ in 0..<20 {
                a.scheduleSave(sa)
                b.saveNow(sb)
                a.saveNow(sa)
            }
            a.waitForWrites()
            b.waitForWrites()
            #expect(await reader.value == 0)
            #expect(["A", "B"].contains(StateStore(directory: directory).load().state.spaces[0].name))
        }

        /// 2 つ目の Vamos は同じ保存場所の鍵を取れない（書き合って片方の変更を失わない）。1 つ目が終われば取れる
        @Test func 同じ保存場所は1つのVamosだけが使う() throws {
            var first = InstanceLock(directory: directory)
            #expect(first != nil)
            #expect(InstanceLock(directory: directory) == nil)
            first = nil
            #expect(InstanceLock(directory: directory) != nil)
        }

        // MARK: - パスキーとパスワード

        private func passkey(_ n: UInt8) -> PasskeyRecord {
            PasskeyRecord(id: Data([n]), profileID: UUID(), rpID: "example.com", userHandle: Data([n]), userName: "u", userDisplayName: "U",
                          createdAt: Date(timeIntervalSince1970: 1_800_000_000), publicKey: Data([4]), storage: .secureEnclave(Data(repeating: n, count: 32)))
        }

        /// passkeys.json が読めない権限・ディレクトリになったとき、空の一覧で上書きされ、Secure Enclave の鍵の記録をすべて失った
        @Test(arguments: ["権限", "ディレクトリ", "途中で切れた"])
        func パスキーの記録が読めなくても控えから戻し_元を上書きしない(kind: String) throws {
            let file = directory.appending(path: "passkeys.json")
            let store = PasskeyStore(file: file)
            store.add(passkey(1))
            store.add(passkey(2))
            let original = try Data(contentsOf: file)
            switch kind {
            case "権限": try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
            case "ディレクトリ": try FileManager.default.removeItem(at: file); try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            default: try original.prefix(20).write(to: file)
            }

            let reopened = PasskeyStore(file: file)
            #expect(reopened.records.map(\.id) == [Data([1]), Data([2])])
            #expect(reopened.notice != nil)
            reopened.add(passkey(3))
            #expect(PasskeyStore(file: file).records.count == 3)
            if kind == "権限" {
                let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                let aside = try #require(names.first { $0.hasPrefix("passkeys.broken-") })
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: directory.appending(path: aside).path)
                #expect(try Data(contentsOf: directory.appending(path: aside)) == original)
            }
        }

        /// passwords.json を失うと、キーチェーンのパスワードが宙に浮き、どのサイトのものか分からなくなった
        @Test func パスワードの記録を失ってもキーチェーンから戻し_キーチェーンの項目は消さない() throws {
            let service = TestKeychain.service("Vamos Passwords Test ")
            defer { PasswordStore.removeAllKeychainItems(service: service) }
            let file = directory.appending(path: "passwords.json")
            let profile = UUID()
            let store = PasswordStore(file: file, service: service)
            let saved = try #require(store.save(profileID: profile, origin: PasswordOrigin("https://site.example")!, username: "tao", password: "秘密"))
            // 前の版で保存した、手がかりのない項目
            let legacy = UUID()
            let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                      kSecAttrAccount as String: legacy.uuidString, kSecValueData as String: Data("古い".utf8)]
            #expect(SecItemAdd(add as CFDictionary, nil) == errSecSuccess)

            // 記録も控えもすべて失った
            try FileManager.default.removeItem(at: file)
            try FileManager.default.removeItem(at: directory.appending(path: "backups"))
            let reopened = PasswordStore(file: file, service: service)
            #expect(reopened.entries.isEmpty)
            #expect(PasswordStore.keychainItemCount(service: service) == 2)
            #expect(reopened.recoverFromKeychain(fallbackProfileID: profile) == 2)
            let entry = try #require(reopened.entry(saved.id))
            #expect(entry.origin == "https://site.example" && entry.username == "tao" && entry.profileID == profile)
            #expect(reopened.password(of: saved.id) == "秘密")
            #expect(reopened.orphanedAccounts == [legacy])
            #expect(reopened.entry(legacy)?.origin == PasswordStore.unknownOrigin)
            #expect(reopened.password(of: legacy) == "古い")
            #expect(PasswordStore(file: file, service: service).entries.count == 2)
        }

        /// 状態を失ってプロファイルが作り直されても、パスキーとパスワードの記録は先頭のプロファイルで見える
        @Test func 今はないプロファイルの記録は先頭のプロファイルへ移す() throws {
            let service = TestKeychain.service("Vamos Passwords Test ")
            defer { PasswordStore.removeAllKeychainItems(service: service) }
            let lost = UUID()
            let passwords = PasswordStore(file: directory.appending(path: "passwords.json"), service: service)
            passwords.save(profileID: lost, origin: PasswordOrigin("https://a.example")!, username: "a", password: "b")
            var record = passkey(1)
            record.profileID = lost
            PasskeyStore(file: directory.appending(path: "passkeys.json")).add(record)

            let session = AppSession(directory: directory, dataStores: .memory, passwordService: service)
            let first = session.browser.state.profiles[0].id
            #expect(session.runtime.passwords.store.entries.map(\.profileID) == [first])
            #expect(session.runtime.passkeys.store.records.map(\.profileID) == [first])
        }

        // MARK: - 履歴

        /// 途中で切れた履歴は、開けても書けず、以後ずっと記録されなかった。読める行を拾って作り直す
        @Test func 途中で切れた履歴から読める行を拾い_その後も記録できる() throws {
            let file = directory.appending(path: "history.sqlite")
            let profile = UUID()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            do {
                let store = HistoryStore(file: file, now: t0)
                for n in 0..<400 { store.record(profileID: profile, url: URL(string: "https://h\(n).example/\(String(repeating: "x", count: 200))")!, title: "\(n)", weight: 1, at: t0) }
                store.flush()
            }
            let data = try Data(contentsOf: file)
            try data.prefix(data.count / 2).write(to: file)

            let reopened = HistoryStore(file: file, now: t0)
            let count = reopened.all(profileID: profile).count
            #expect(count > 50 && count < 400)
            reopened.record(profileID: profile, url: URL(string: "https://after.example/")!, title: "あと", weight: 1, at: t0)
            reopened.flush()
            #expect(HistoryStore(file: file, now: t0).all(profileID: profile).contains { $0.title == "あと" })
            #expect(directoryContains(directory, data.prefix(data.count / 2)))
        }

        /// -wal が読めないと履歴をまったく開けず、記録もできなかった。本体の行は残す
        @Test func 読めないwalがあっても本体の履歴は残る() throws {
            let file = directory.appending(path: "history.sqlite")
            let profile = UUID()
            let t0 = Date(timeIntervalSince1970: 1_800_000_000)
            do {
                let store = HistoryStore(file: file, now: t0)
                for n in 0..<50 { store.record(profileID: profile, url: URL(string: "https://h\(n).example/")!, title: "\(n)", weight: 1, at: t0) }
                store.flush()
            }
            let wal = URL(fileURLWithPath: file.path + "-wal")
            try Data(repeating: 7, count: 4096).write(to: wal)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: wal.path)

            let reopened = HistoryStore(file: file, now: t0)
            #expect(reopened.all(profileID: profile).count == 50)
            reopened.record(profileID: profile, url: URL(string: "https://after.example/")!, title: "あと", weight: 1, at: t0)
            reopened.flush()
            #expect(HistoryStore(file: file, now: t0).all(profileID: profile).count == 51)
        }
    }
}
