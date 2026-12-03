import Foundation
import Testing
@testable import Vamos

@MainActor
final class StateStoreTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "VamosTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// 試験で進める時計
    final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// UTC の暦と、決めた時計で書く
    private func store(_ clock: Clock) -> StateStore {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return StateStore(directory: directory, calendar: calendar, now: { clock.now })
    }

    /// 保存場所にあるファイルの中身すべて
    private func contents() throws -> [Data] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { !$0.hasDirectoryPath }
            .map { try Data(contentsOf: $0) }
    }

    private func sampleState() -> BrowserState {
        var state = BrowserState.initial()
        state.spaces[0].tabs = [Tab(id: UUID(), url: URL(string: "https://example.com/")!, title: "E", customTitle: nil, savedURL: nil, lastActiveAt: Date(timeIntervalSince1970: 1_800_000_000))]
        return state
    }

    @Test func ファイルがなければ初期状態() {
        let result = StateStore(directory: directory).load()
        #expect(result.state.profiles.count == 1)
        #expect(result.notice == nil)
    }

    @Test func 書いて読むと一致し_控えができる() {
        let state = sampleState()
        let store = StateStore(directory: directory)
        store.saveNow(state)
        let result = StateStore(directory: directory).load()
        #expect(result.state == state)
        #expect(result.notice == nil)
        #expect(FileManager.default.fileExists(atPath: store.prevURL.path))
    }

    @Test func 予約した書き込みは0_5秒後にまとめて行う() async throws {
        let store = StateStore(directory: directory)
        var state = sampleState()
        store.scheduleSave(state)
        state.spaces[0].name = "最後"
        store.scheduleSave(state)
        #expect(!FileManager.default.fileExists(atPath: store.stateURL.path))
        // 負荷が高いと予約が遅れるので、最大 3 秒まで待つ（0.5 秒より前に書かないことは上で確かめた）
        for _ in 0..<30 where !FileManager.default.fileExists(atPath: store.stateURL.path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        store.waitForWrites()
        #expect(StateStore(directory: directory).load().state.spaces[0].name == "最後")
    }

    @Test func 壊れたファイルなら控えから読む() throws {
        let state = sampleState()
        let store = StateStore(directory: directory)
        store.saveNow(state)
        _ = store.load() // prev を作る
        try Data("{壊れた".utf8).write(to: store.stateURL)
        try Data("{壊れた".utf8).write(to: store.mirrorURL) // 同じ中身の写しも壊れた
        let result = StateStore(directory: directory).load()
        #expect(result.state == state)
        #expect(result.notice != nil)
    }

    /// 控えから読んだあとの書き込みが、壊れた state.json を日ごとの控えへ写して、読める控えを潰さない
    @Test func 控えから読んだあとも日ごとの控えを壊さず_壊れたファイルを残す() throws {
        let state = sampleState()
        let store = StateStore(directory: directory)
        store.saveNow(state)
        store.saveNow(state) // 2 回目で state.daily.json ができる
        // 日ごとの控えを前日のものにして、次の書き込みが「その日の最初」になるようにする
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * 86_400)], ofItemAtPath: store.dailyURL.path)
        try? FileManager.default.removeItem(at: store.prevURL) // 控えの片方（前回分）はない状態にする
        try Data("{壊れた".utf8).write(to: store.stateURL)

        let reopened = StateStore(directory: directory)
        let result = reopened.load()
        #expect(result.state == state)
        var next = result.state
        next.spaces[0].name = "あと"
        reopened.saveNow(next)

        let daily = try StateCoding.decoder().decode(BrowserState.self, from: Data(contentsOf: store.dailyURL))
        #expect(daily == state)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names.contains { $0.hasPrefix("state.broken-") })
    }

    @Test func どれも読めなければ空で始め_元のファイルを改名して残す() throws {
        let store = StateStore(directory: directory)
        try Data("{壊れた".utf8).write(to: store.stateURL)
        let result = store.load()
        #expect(result.state.spaces.count == 1)
        #expect(result.notice != nil)
        #expect(!FileManager.default.fileExists(atPath: store.stateURL.path))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names.contains { $0.hasPrefix("state.broken-") })
    }

    @Test func その日の最初の書き込みの前に日ごとの控えを作る() throws {
        // 日付の変わり目の直前から始める（実際の時計に頼ると、真夜中をまたいだときに結果が変わる）
        let clock = Clock(Date(timeIntervalSince1970: 1_800_057_590)) // UTC 23:59:50
        let store = store(clock)
        var state = sampleState()
        store.saveNow(state)
        #expect(!FileManager.default.fileExists(atPath: store.dailyURL.path)) // 最初の書き込みには写すものがない
        state.spaces[0].name = "二回目"
        store.saveNow(state)
        let daily = try StateCoding.decoder().decode(BrowserState.self, from: Data(contentsOf: store.dailyURL))
        #expect(daily.spaces[0].name == sampleState().spaces[0].name)
        state.spaces[0].name = "三回目"
        store.saveNow(state)
        let again = try StateCoding.decoder().decode(BrowserState.self, from: Data(contentsOf: store.dailyURL))
        #expect(again.spaces[0].name == daily.spaces[0].name) // 同じ日のうちは作り直さない

        // 日付が変わった最初の書き込みで、その前の state.json（三回目）を写す
        clock.now.addTimeInterval(20)
        state.spaces[0].name = "翌日"
        store.saveNow(state)
        let next = try StateCoding.decoder().decode(BrowserState.self, from: Data(contentsOf: store.dailyURL))
        #expect(next.spaces[0].name == "三回目")
        state.spaces[0].name = "翌日の二回目"
        store.saveNow(state)
        #expect(try StateCoding.decoder().decode(BrowserState.self, from: Data(contentsOf: store.dailyURL)).spaces[0].name == "三回目")
    }

    /// 新しい版のアプリが書いた state.json を、古いアプリの読み込みと保存で失わない（あとで新しい版に戻せる）
    @Test(arguments: [false, true]) func 新しい版のstate_jsonは読み込みと保存のあとも元のまま残る(withBackup: Bool) throws {
        let store = StateStore(directory: directory)
        if withBackup {
            store.saveNow(sampleState())
            _ = store.load() // 読める控え（prev）を作る
        }
        var json = try JSONSerialization.jsonObject(with: StateCoding.encoder().encode(sampleState())) as! [String: Any]
        json["formatVersion"] = BrowserState.currentFormatVersion + 1
        json["未来の項目"] = "x"
        let newer = try JSONSerialization.data(withJSONObject: json)
        // 新しい版の Vamos は、保存のたびに state.json と写しの両方を書く（片方だけが新しいのは、版の数字が傷んだとき）
        try newer.write(to: store.stateURL)
        try newer.write(to: store.mirrorURL)

        let before = try contents()
        let reopened = StateStore(directory: directory)
        let result = reopened.load()
        #expect(result.notice != nil)
        // 控えへ落ちない・改名しない・書かない（アプリは知らせて終わる。13 章）
        #expect(result.newerVersion == BrowserState.currentFormatVersion + 1 && result.recovered && reopened.isReadOnly)
        var state = result.state
        state.spaces[0].name = "古いアプリで変えた"
        reopened.scheduleSave(state)
        reopened.saveNow(state)

        #expect(try Data(contentsOf: reopened.stateURL) == newer)
        #expect(Set(try contents()) == Set(before))
        #expect(StateStore.newerVersion(in: directory) == BrowserState.currentFormatVersion + 1)
    }

    /// 同じ秒のうちに 2 回読めなかったときも、先に残したファイルを上書きしない（N-14）
    @Test func 読めないファイルの改名が同じ秒に重なっても失わない() throws {
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let first = Data("{壊れた 1".utf8), second = Data("{壊れた 2".utf8)
        try first.write(to: store(clock).stateURL)
        _ = store(clock).load()
        try second.write(to: store(clock).stateURL)
        let result = store(clock).load()
        #expect(result.notice != nil)
        let reopened = store(clock)
        reopened.saveNow(result.state)
        // 使い続けて日が変わり、日ごとの控えも入れ替わったあとでも残っている
        clock.now.addTimeInterval(86_400)
        reopened.saveNow(result.state)

        let kept = try contents()
        #expect(kept.contains(first))
        #expect(kept.contains(second))
    }

    /// 書けない（権限・ディスクがいっぱい）ときも落ちず、前の state.json を壊さない。書けるようになれば次で書く
    @Test func 書き込めなくても落ちず_前の状態ファイルを壊さない() throws {
        let store = StateStore(directory: directory)
        let before = sampleState()
        store.saveNow(before)
        var after = before
        after.spaces[0].name = "書けなかった変更"

        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        store.saveNow(after)
        store.scheduleSave(after)
        store.waitForWrites()
        #expect(StateStore(directory: directory).load().state == before)

        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        store.saveNow(after)
        #expect(StateStore(directory: directory).load().state == after)
    }

    @Test func 版の移行は順に適用し_移行前に元の版を残す() throws {
        var json = try JSONSerialization.jsonObject(with: StateCoding.encoder().encode(sampleState())) as! [String: Any]
        json["formatVersion"] = 1
        json["spaces"] = (json["spaces"] as! [[String: Any]]).map { var s = $0; s["title"] = s.removeValue(forKey: "name"); return s }
        let old = try JSONSerialization.data(withJSONObject: json)
        var kept: Int?
        let steps: [Int: StateMigration.Step] = [
            1: { json in
                var json = json
                json["spaces"] = (json["spaces"] as! [[String: Any]]).map { var s = $0; s["name"] = s.removeValue(forKey: "title"); return s }
                return json
            },
        ]
        let state = try StateMigration.decode(old, current: 2, steps: steps) { kept = $0 }
        #expect(kept == 1)
        #expect(state.spaces[0].name == "ホーム")
        #expect(state.formatVersion == 2)
    }

    @Test func 新しい版のファイルは読まない() throws {
        var json = try JSONSerialization.jsonObject(with: StateCoding.encoder().encode(sampleState())) as! [String: Any]
        json["formatVersion"] = BrowserState.currentFormatVersion + 1
        let data = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: StateMigration.Failure.self) { try StateMigration.decode(data) { _ in } }
    }
}
