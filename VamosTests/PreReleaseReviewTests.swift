import Foundation
import Security
import Testing
@testable import Vamos

// 配布前の独立レビュー（2026-12-03）で見つけた道の再現。どれも今は失敗する（直したら通る）

@MainActor @Suite(.serialized)
final class PreReleaseReviewTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "VamosPreRelease-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { removeTree(directory) }

    private func passkey(_ n: UInt8, profile: UUID = UUID()) -> PasskeyRecord {
        PasskeyRecord(id: Data([n]), profileID: profile, rpID: "example.com", userHandle: Data([n]), userName: "u", userDisplayName: "U",
                      createdAt: Date(timeIntervalSince1970: 1_800_000_000), publicKey: Data([4]), storage: .secureEnclave(Data(repeating: n, count: 32)))
    }

    // MARK: - パスキー：書けなかったのにサイトへ成功を返す

    /// PasskeyService.create は `store.add` のあと、書けたかを確かめずにサイトへ登録の成功を返していた（PasskeyService.swift:83-86）。
    /// Secure Enclave の鍵（dataRepresentation）は passkeys.json の中にしかないので、ディスクが一杯・書けない権限のときは
    /// メモリの上だけにあり、終了すると永久に失う。サイトには公開鍵が登録されたままで、ログインできなくなる。
    /// 直したあと：書けなければ `add` が false を返して記録を戻し、PasskeyService はサイトに NotAllowedError を返して鍵を捨てる
    @Test func パスキーの記録を書けなければ_追加は失敗として分かる() throws {
        let file = directory.appending(path: "passkeys.json")
        let store = PasskeyStore(file: file)
        #expect(store.add(passkey(1)))
        // ディスクが一杯・書けない（ここでは書けない権限で代える）
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        #expect(!store.add(passkey(2)), "書けなかったパスキーを、成功として返した")
        // メモリの記録も戻す（一覧にも出さず、サイトへの成功も返さない）
        #expect(store.records.map(\.id) == [Data([1])])
        // 消すのも、書けなければ消さない（記録と鍵を食い違わせない）
        #expect(!store.delete(Data([1])))
        #expect(!store.deleteAll(profileID: store.records[0].profileID))
        #expect(store.records.map(\.id) == [Data([1])])
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        // 次の起動：ファイルとメモリが食い違わない
        let reopened = PasskeyStore(file: file)
        #expect(reopened.records.map(\.id) == [Data([1])])
        // 書けるようになれば、また足せる
        #expect(reopened.add(passkey(2)))
        #expect(PasskeyStore(file: file).records.count == 2)
    }

    // MARK: - 時計

    /// 履歴は起動のたびに「今から 1 年より前」を消す（HistoryStore.swift:57、:508-516）。時計が 1 年以上進んだ起動が 1 回あると、
    /// Arc から取り込んだものを含む履歴をすべて消し、時計を戻しても戻らない（控えもない）
    @Test func 時計が先へ飛んだ起動が1回あっても_履歴を消し去らない() throws {
        let file = directory.appending(path: "history.sqlite")
        let profile = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let store = HistoryStore(file: file, now: t0)
            for n in 0..<100 { store.record(profileID: profile, url: URL(string: "https://h\(n).example/")!, title: "\(n)", weight: 1, at: t0) }
            store.flush()
        }
        // 時計が 400 日先を指した起動（電池切れ・手で合わせ間違い・NTP の誤り）
        do {
            let skewed = HistoryStore(file: file, now: t0.addingTimeInterval(400 * 24 * 3600))
            _ = skewed.all(profileID: profile)
            skewed.flush()
        }
        // 時計を直した次の起動
        let fixed = HistoryStore(file: file, now: t0)
        #expect(fixed.all(profileID: profile).count == 100, "時計が 1 回飛んだだけで履歴がすべて消えた")
    }

    /// 世代の控えの新しさは名前の日時で決める（DurableFile.swift:97-108）。時計が先へ飛んでいたときに書いた控えは、
    /// 時計を直したあとも「いちばん新しい」とみなされ、passkeys.json が読めないときにそれから戻す。そのあとに作ったパスキーを失う
    @Test func 時計が先へ飛んでいたときの控えより_あとで書いた控えから戻す() throws {
        let file = directory.appending(path: "passkeys.json")
        let backups = directory.appending(path: "backups", directoryHint: .isDirectory)
        let snapshots = Snapshots(directory: backups, name: "passkeys")
        let encoder = JSONEncoder()
        let profile = UUID()
        // 時計が 2031 年を指していたとき（パスキー 1 件）
        snapshots.take(try encoder.encode([passkey(1, profile: profile)]), at: Date(timeIntervalSince1970: 1_950_000_000))
        // 時計を直したあと：パスキーを 2 件目まで作った（実際の新しい控え）
        snapshots.take(try encoder.encode([passkey(1, profile: profile), passkey(2, profile: profile)]), at: Date(timeIntervalSince1970: 1_800_000_000))
        // passkeys.json が壊れた
        try Data("{".utf8).write(to: file)
        let reopened = PasskeyStore(file: file)
        #expect(reopened.records.count == 2, "先の日付の古い控えから戻し、あとで作ったパスキーを失った")
    }

    /// 時計が戻っているあいだに書いた控えは、書いたその場で間引きに消される（DurableFile.swift:144-168）。
    /// 24 時間・7 日ぶんの「より新しい名前」の控えがあると、今の中身の控えが 1 つも残らない
    @Test func 時計が戻っているあいだに書いた控えも残る() throws {
        let backups = directory.appending(path: "backups", directoryHint: .isDirectory)
        let snapshots = Snapshots(directory: backups, name: "passkeys")
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        // ふだんの 8 日ぶん（1 時間ごと）
        for h in 0..<(8 * 24) { snapshots.take(Data("old-\(h)".utf8), at: t0.addingTimeInterval(Double(h) * 3600)) }
        // 時計が 1 か月戻った：今の中身を控えに書く
        let latest = Data("latest".utf8)
        snapshots.take(latest, at: t0.addingTimeInterval(-30 * 24 * 3600))
        let kept = snapshots.list().compactMap { try? Data(contentsOf: $0) }
        #expect(kept.contains(latest), "今の中身の控えを、書いたその場で消した")
    }

    /// 本人確認を聞き直さない 5 分を、壁時計の差で測る（PasswordService.swift:19）。時計が戻ると差が負になり、
    /// 戻した分だけ（1 日戻れば 1 日）同じオリジンへの入力で Touch ID を聞かない
    @Test func 時計が戻っても_本人確認の猶予は5分を超えない() async {
        let authenticator = PasswordAuthenticator()
        var asked = 0
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        authenticator.now = { clock }
        authenticator.evaluate = { _, _ in asked += 1; return true }
        _ = await authenticator.authenticate(reason: "", scope: "https://bank.example")
        #expect(asked == 1)
        // 時計が 1 日戻った（手で直した・NTP）。そのあと実時間で 6 時間たった
        clock = clock.addingTimeInterval(-24 * 3600 + 6 * 3600)
        _ = await authenticator.authenticate(reason: "", scope: "https://bank.example")
        #expect(asked == 2, "時計が戻ったため、6 時間後も本人確認なしでパスワードを入れた")
    }

    // MARK: - 起動の順番

    /// AppSession の init が記録の持ち主を付け替えた（adoptOrphans）あとで、AppDelegate がキーチェーンから記録を戻す
    /// （AppDelegate.swift:78-82）。passwords.json と状態を両方失った起動では、戻した記録の持ち主が今のどのプロファイルにも当たらず、
    /// 一覧にも候補にも出ない（次の起動までパスワードがないように見える）
    @Test func キーチェーンから戻したパスワードは_その起動のうちに先頭のプロファイルで見える() throws {
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let lostProfile = UUID()
        do {
            let store = PasswordStore(file: directory.appending(path: "passwords.json"), service: service)
            store.save(profileID: lostProfile, origin: PasswordOrigin("https://bank.example")!, username: "tao", password: "秘密")
        }
        // passwords.json と控えを失った（状態もない：プロファイルは作り直される）
        try FileManager.default.removeItem(at: directory.appending(path: "passwords.json"))
        try FileManager.default.removeItem(at: directory.appending(path: "backups"))
        // AppDelegate.applicationDidFinishLaunching と同じ順
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: service)
        let first = session.browser.state.profiles[0].id
        #expect(session.runtime.passwords.store.recoverFromKeychain(fallbackProfileID: first) == 1)
        #expect(session.runtime.passwords.store.entries(profileID: first).count == 1, "戻したパスワードが、どのプロファイルにも見えない")
    }

    // MARK: - CSV の取り込み

    /// CSV の取り込みは 1 件ごとに passwords.json と控えを F_FULLFSYNC で書き、メインで回していた（PasswordStore.swift:253-268、:272-285）。
    /// Arc から書き出した数百件で、その間 Vamos が止まった（300 件で約 50 秒）。
    /// 直したあと：passwords.json と控えは最後に 1 回だけ書き、キーチェーンへの追加は裏のスレッドで行う。
    /// キーチェーン（ファイルのキーチェーン）への追加は 1 件で数十〜百ミリ秒かかり、securityd が 1 件ずつ並べるので
    /// 全体の時間は件数に比例するが、そのあいだもメインは止まらない
    @Test(.timeLimit(.minutes(5))) func 数百件のCSVを読み込んでもメインを数秒以上止めない() async throws {
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let file = directory.appending(path: "passwords.json")
        let store = PasswordStore(file: file, service: service)
        var lines = ["name,url,username,password,note"]
        for n in 0..<300 { lines.append("site\(n),https://site\(n).example/login,user\(n),pass-\(n),") }
        let parsed = try PasswordCSV.parse(lines.joined(separator: "\n"))
        // 取り込みがメインで続けて動いた区切りのうち、一番長いもの（ほかのテストがメインを使っていても、取り込みの分だけを測る）
        var worst = Duration.zero
        var segments = 0
        let start = ContinuousClock.now
        var writes = 0
        store.onChange = { writes += 1 }
        let result = await store.importCSV(parsed, into: UUID(), chunk: 10, progress: { _, _ in }) { segment in
            worst = max(worst, segment)
            segments += 1
        }
        let elapsed = ContinuousClock.now - start
        print("CSV 300 件の取り込み：全体 \(elapsed)、メインで続けて動いた一番長い区切り \(worst)")
        #expect(segments == 31)
        #expect(result.added == 300)
        #expect(worst < .milliseconds(500), "300 件の取り込みで \(worst) メインを止めた")
        // passwords.json は最後に 1 回だけ書き、300 件すべてが残る
        #expect(writes == 1)
        #expect(PasswordStore(file: file, service: service).entries.count == 300)
    }

    /// 取り込みを少しずつ進める版も、同じ結果で、進みを知らせ、最後に 1 回だけ書く
    @Test func CSVの読み込みは進みを知らせながら少しずつ進める() async throws {
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let file = directory.appending(path: "passwords.json")
        let store = PasswordStore(file: file, service: service)
        var lines = ["name,url,username,password,note"]
        for n in 0..<50 { lines.append("site\(n),https://site\(n).example/login,user\(n),pass-\(n),") }
        lines.append("dup,https://site0.example/,user0,other,")
        let parsed = try PasswordCSV.parse(lines.joined(separator: "\n"))
        var steps: [Int] = []
        let result = await store.importCSV(parsed, into: UUID(), chunk: 20, progress: { done, total in
            #expect(total == 51)
            steps.append(done)
        })
        #expect(result == PasswordStore.ImportResult(added: 50, duplicates: 1, skipped: 0))
        #expect(steps.last == 51)
        #expect(steps.count >= 3)
        #expect(PasswordStore(file: file, service: service).entries.count == 50)
        // 控えは 1 つ（1 件ごとには書かない）
        #expect(Snapshots(directory: directory.appending(path: "backups"), name: "passwords").list().count == 1)
    }

    // MARK: - 書き出し

    /// 書き出した CSV は、引用符・カンマ・改行・前後の空白を含んでも、Vamos の読み込みでそのまま戻る
    @Test func 書き出したCSVを読み込むと同じパスワードに戻る() throws {
        let tricky = [
            PasswordCSV.Item(title: "a.example", url: "https://a.example", username: "tao", password: "p,a\"ss\nword"),
            PasswordCSV.Item(title: "b.example", url: "https://b.example:8443", username: " 空白 ", password: " lead"),
            PasswordCSV.Item(title: "c.example", url: "https://c.example", username: "", password: "\"quoted\""),
        ]
        let text = PasswordCSV.export(tricky)
        #expect(text.hasPrefix("name,url,username,password,note,vamos_escaped\n"))
        let parsed = try PasswordCSV.parse(text)
        #expect(parsed.skipped == 0)
        #expect(parsed.items == tricky)
    }

    @Test func 設定から書き出すと_本人確認のあと持ち主だけが読めるCSVになり_読み込める() async throws {
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: service)
        let profile = session.browser.state.profiles[0].id
        let store = session.runtime.passwords.store
        store.save(profileID: profile, origin: PasswordOrigin("https://bank.example")!, username: "tao", password: "秘密,\"と\"改行\nも")
        store.save(profileID: profile, origin: PasswordOrigin("https://mail.example")!, username: "t@example.com", password: "two")
        let model = SettingsModel(browser: session.browser, runtime: session.runtime, history: nil, dataDirectory: directory)
        var alerts: [String] = []
        model.presentAlert = { alerts.append($0.messageText) }
        let target = directory.appending(path: "export.csv")
        model.chooseExportURL = { _ in target }
        var asked = 0
        let authenticator = session.runtime.passwords.authenticator

        // 本人確認を通さなければ書かない
        authenticator.evaluate = { _, _ in asked += 1; return false }
        #expect(await model.exportPasswordsCSV() == .cancelled)
        #expect(asked == 1)
        #expect(!FileManager.default.fileExists(atPath: target.path))

        // 前からあったファイル（誰でも読める）を上書きしても 0600 になる
        try Data("old".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        authenticator.evaluate = { _, _ in asked += 1; return true }
        #expect(await model.exportPasswordsCSV() == .exported(2, failed: 0))
        #expect(asked == 2)
        let permissions = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        // 続けて書き出しても、本人確認は毎回聞く
        #expect(await model.exportPasswordsCSV() == .exported(2, failed: 0))
        #expect(asked == 3)
        #expect(alerts.count == 2)

        // 書き出したものを別のプロファイル（別の保管庫）へ読み込むと、同じパスワードになる
        let otherService = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: otherService) }
        let other = PasswordStore(file: nil, service: otherService)
        let parsed = try PasswordCSV.parse(String(contentsOf: target, encoding: .utf8))
        let into = UUID()
        #expect(other.importCSV(parsed, into: into) == PasswordStore.ImportResult(added: 2, duplicates: 0, skipped: 0))
        let bank = try #require(other.entries(profileID: into, origin: PasswordOrigin("https://bank.example")!).first)
        #expect(bank.username == "tao")
        #expect(other.password(of: bank.id) == "秘密,\"と\"改行\nも")
        let mail = try #require(other.entries(profileID: into, origin: PasswordOrigin("https://mail.example")!).first)
        #expect(other.password(of: mail.id) == "two")
    }

    // MARK: - プロファイルの削除

    /// 削除の確かめに出す数：そのプロファイルが持ち主のパスワードとパスキー
    @Test func プロファイルを消すと消えるパスワードとパスキーの数を数える() throws {
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let passwords = PasswordStore(file: nil, service: service)
        let passkeys = PasskeyStore(file: nil)
        let a = UUID(), b = UUID()
        passwords.save(profileID: a, origin: PasswordOrigin("https://a.example")!, username: "1", password: "x")
        passwords.save(profileID: a, origin: PasswordOrigin("https://b.example")!, username: "2", password: "x")
        passwords.save(profileID: b, origin: PasswordOrigin("https://a.example")!, username: "3", password: "x")
        passkeys.add(passkey(1, profile: a))
        #expect(passwords.ownedCount(profileID: a) == 2)
        #expect(passwords.ownedCount(profileID: b) == 1)
        #expect(passkeys.ownedCount(profileID: a) == 1)
        #expect(passkeys.ownedCount(profileID: b) == 0)
    }
}
