import Foundation
import Testing
import WebKit
@testable import Vamos

/// パスワードの保管庫：記録とキーチェーン（9.7）。キーチェーンは毎回別のサービス名を使い、終わったら消す（利用者の項目には触れない）
@MainActor
final class PasswordStoreTests {
    let directory: URL
    let service = TestKeychain.service("Vamos Passwords Test ")
    let site = PasswordOrigin("https://example.com")!

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "VamosPasswords-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
        PasswordStore.removeAllKeychainItems(service: service)
    }

    private var file: URL { directory.appending(path: "passwords.json") }

    @Test func 保存して読み直せる_パスワードはキーチェーンにだけ置く() throws {
        let profile = UUID()
        let store = PasswordStore(file: file, service: service)
        let entry = try #require(store.save(profileID: profile, origin: site, username: "tao", password: "s3cret,\"日本語\""))
        #expect(store.password(of: entry.id) == "s3cret,\"日本語\"")
        #expect(PasswordStore.keychainItemCount(service: service) == 1)
        // JSON にはパスワードを書かない
        let json = try String(contentsOf: file, encoding: .utf8)
        #expect(!json.contains("s3cret"))
        #expect(json.contains("https://example.com") && json.contains("tao"))

        let reloaded = PasswordStore(file: file, service: service)
        #expect(reloaded.entries == [entry])
        #expect(reloaded.password(of: entry.id) == "s3cret,\"日本語\"")
        // 同じユーザー名で保存し直すと、パスワードを替える（件数は増えない）
        reloaded.save(profileID: profile, origin: site, username: "tao", password: "new")
        #expect(reloaded.entries.count == 1)
        #expect(reloaded.password(of: entry.id) == "new")
        reloaded.markUsed(entry.id, at: Date(timeIntervalSince1970: 100))
        // 使った日時はまとめて書く（終了・スリープの flush で書き切る。AuditFixTests）
        reloaded.flush()
        #expect(PasswordStore(file: file, service: service).entry(entry.id)?.lastUsedAt == Date(timeIntervalSince1970: 100))
        reloaded.delete(entry.id)
        #expect(reloaded.entries.isEmpty)
        #expect(PasswordStore.keychainItemCount(service: service) == 0)
        #expect(reloaded.password(of: entry.id) == nil)
    }

    /// 読めない passwords.json を空の一覧で上書きしない（改名して残す）
    @Test func 読めない記録は上書きせず改名して残す() throws {
        let original = Data("{\"未来の形式\": true}".utf8)
        try original.write(to: file)
        let store = PasswordStore(file: file, service: service)
        #expect(store.entries.isEmpty)
        store.save(profileID: UUID(), origin: site, username: "a", password: "b")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let broken = try #require(names.first { $0.hasPrefix("passwords.broken-") })
        #expect(try Data(contentsOf: directory.appending(path: broken)) == original)
        #expect(PasswordStore(file: file, service: service).entries.count == 1)
    }

    @Test func プロファイルごとに分かれ_プロファイルを消すとキーチェーンからも消える() throws {
        let a = UUID(), b = UUID()
        let store = PasswordStore(file: file, service: service)
        let kept = try #require(store.save(profileID: a, origin: site, username: "tao", password: "1"))
        let gone = try #require(store.save(profileID: b, origin: site, username: "tao", password: "2"))
        store.addNeverSave(profileID: b, origin: PasswordOrigin("https://never.example")!)
        #expect(store.entries(profileID: a).map(\.id) == [kept.id])
        #expect(store.entries(profileID: b, origin: site).map(\.id) == [gone.id])
        #expect(store.isNeverSave(profileID: b, origin: PasswordOrigin("https://never.example")!))
        #expect(!store.isNeverSave(profileID: a, origin: PasswordOrigin("https://never.example")!))

        store.deleteAll(profileID: b)
        #expect(store.entries.map(\.id) == [kept.id])
        #expect(store.neverSave.isEmpty)
        #expect(store.password(of: gone.id) == nil)
        #expect(store.password(of: kept.id) == "1")
        #expect(PasswordStore.keychainItemCount(service: service) == 1)
    }

    /// アプリの流れ：Browser がプロファイルを消すと、そのパスワードとキーチェーンの項目も消える（9.2）
    @Test func プロファイルを消すとパスワードも消える() throws {
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: service)
        let browser = session.browser
        let keep = browser.state.profiles[0].id
        let gone = browser.createProfile(name: "消す")
        let store = session.runtime.passwords.store
        store.save(profileID: keep, origin: site, username: "keep", password: "1")
        let removed = try #require(store.save(profileID: gone, origin: site, username: "gone", password: "2"))
        browser.deleteProfile(gone)
        #expect(store.entries.map(\.profileID) == [keep])
        #expect(store.password(of: removed.id) == nil)
        #expect(PasswordStore(file: file, service: service).entries.map(\.username) == ["keep"])
    }

    @Test func CSVの取り込み_重なりは飛ばして数える() throws {
        let profile = UUID()
        let store = PasswordStore(file: nil, service: service)
        store.save(profileID: profile, origin: site, username: "tao", password: "old")
        let parsed = try PasswordCSV.parse("""
            Title,URL,Username,Password,Notes,OTPAuth
            Example,https://example.com/login,tao,new,,
            Example 2,https://example.com/,hana,pw1,,
            Example 2 again,https://example.com/other,hana,pw2,,
            Bare,shop.example.org,ken,pw3,,
            NoPassword,https://x.example,ken,,,
            FTP,ftp://files.example,ken,pw4,,
            """)
        let result = store.importCSV(parsed, into: profile)
        #expect(result == PasswordStore.ImportResult(added: 2, duplicates: 2, skipped: 2))
        // 今あるものは替えない
        let tao = try #require(store.entries(profileID: profile, origin: site).first { $0.username == "tao" })
        #expect(store.password(of: tao.id) == "old")
        #expect(Set(store.entries(profileID: profile).map(\.origin)) == ["https://example.com", "https://shop.example.org"])
    }
}

/// 候補の突き合わせと、保存を尋ねるかの判定（9.7）
@MainActor
struct PasswordMatchingTests {
    private func origin(_ text: String) -> PasswordOrigin { PasswordOrigin(text)! }

    private func entry(_ text: String, user: String = "tao", used: TimeInterval? = nil) -> PasswordEntry {
        PasswordEntry(id: UUID(), profileID: UUID(), origin: origin(text).description, username: user,
                      createdAt: Date(timeIntervalSince1970: 0), lastUsedAt: used.map(Date.init(timeIntervalSince1970:)))
    }

    @Test func オリジンの形() {
        #expect(origin("HTTPS://Example.COM:443/path?q").description == "https://example.com")
        #expect(origin("http://localhost:3000/").description == "http://localhost:3000")
        #expect(origin("http://[::1]:8080/").description == "http://[::1]:8080")
        #expect(PasswordOrigin("about:blank") == nil)
        #expect(PasswordOrigin("example.com") == nil)
    }

    @Test func 完全一致と同じサイト() {
        #expect(PasswordMatching.rank(entry: origin("https://example.com"), target: origin("https://example.com")) == .exact)
        #expect(PasswordMatching.rank(entry: origin("https://example.com"), target: origin("https://login.example.com")) == .sameSite)
        #expect(PasswordMatching.rank(entry: origin("https://www.example.co.jp"), target: origin("https://id.example.co.jp")) == .sameSite)
    }

    @Test func 別のサイトには使わない() {
        #expect(PasswordMatching.rank(entry: origin("https://example.com"), target: origin("https://example.org")) == nil)
        #expect(PasswordMatching.rank(entry: origin("https://example.com"), target: origin("https://example.com.evil.net")) == nil)
        // github.io は公開サフィックスなので、利用者ごとに別のサイト
        #expect(PasswordMatching.rank(entry: origin("https://alice.github.io"), target: origin("https://bob.github.io")) == nil)
        #expect(PasswordMatching.rank(entry: origin("https://a.co.jp"), target: origin("https://b.co.jp")) == nil)
        // https で保存したものを http の欄には入れない
        #expect(PasswordMatching.rank(entry: origin("https://example.com"), target: origin("http://example.com")) == nil)
    }

    @Test func ポートが違えば使わない() {
        #expect(PasswordMatching.rank(entry: origin("https://example.com:8443"), target: origin("https://example.com")) == nil)
        #expect(PasswordMatching.rank(entry: origin("https://example.com:8443"), target: origin("https://login.example.com:8443")) == .sameSite)
        #expect(PasswordMatching.rank(entry: origin("http://localhost:3000"), target: origin("http://localhost:3000")) == .exact)
        #expect(PasswordMatching.rank(entry: origin("http://localhost:3000"), target: origin("http://localhost:4000")) == nil)
        // IP アドレスは同じサイトにまとめない
        #expect(PasswordMatching.rank(entry: origin("http://10.0.0.1"), target: origin("http://10.0.0.2")) == nil)
    }

    @Test func 候補の並び_完全一致が先_同じ順位は最近使った順() {
        let site = entry("https://login.example.com", user: "site", used: 500)
        let exactOld = entry("https://example.com", user: "old", used: 10)
        let exactNew = entry("https://example.com", user: "new", used: 20)
        let other = entry("https://example.org", user: "other", used: 900)
        let list = PasswordMatching.candidates([site, exactOld, other, exactNew], for: origin("https://example.com"))
        #expect(list.map(\.username) == ["new", "old", "site"])
    }

    @Test func 埋め込みの枠は同じサイトだけ() {
        let main = origin("https://www.example.com")
        #expect(PasswordMatching.frameAllowed(frame: origin("https://evil.net"), isMainFrame: true, main: main))
        #expect(PasswordMatching.frameAllowed(frame: origin("https://login.example.com"), isMainFrame: false, main: main))
        #expect(!PasswordMatching.frameAllowed(frame: origin("https://evil.net"), isMainFrame: false, main: main))
        #expect(!PasswordMatching.frameAllowed(frame: origin("https://login.example.com"), isMainFrame: false, main: nil))
    }

    // MARK: 保存を尋ねるか

    private func decide(_ frame: String = "https://example.com", main: String? = nil, isMainFrame: Bool = true, username: String = "tao",
                        password: String = "pw", existing: [(PasswordEntry, String)] = [], neverSave: Bool = false) -> PasswordSaveDecision {
        PasswordSaveDecision.decide(frame: origin(frame), isMainFrame: isMainFrame, main: origin(main ?? frame), username: username, password: password,
                                    existing: existing.map(\.0), neverSave: neverSave,
                                    storedPassword: { entry in existing.first { $0.0.id == entry.id }?.1 })
    }

    @Test func 新しいサイトは保存を尋ねる() {
        #expect(decide() == .save)
        #expect(decide(existing: [(entry("https://example.com", user: "hana"), "x")]) == .save)
    }

    @Test func 同じユーザー名で別のパスワードなら更新を尋ねる_同じなら尋ねない() {
        let known = entry("https://example.com")
        #expect(decide(password: "new", existing: [(known, "old")]) == .update(known.id))
        #expect(decide(password: "old", existing: [(known, "old")]) == PasswordSaveDecision.none)
        // ユーザー名のない送信で、同じパスワードがあれば尋ねない
        #expect(decide(username: "", password: "old", existing: [(known, "old")]) == PasswordSaveDecision.none)
    }

    @Test func 保存しないサイト_空のパスワードは尋ねない() {
        #expect(decide(neverSave: true) == PasswordSaveDecision.none)
        #expect(decide(password: "") == PasswordSaveDecision.none)
    }

    @Test func httpでは尋ねない_localhostは尋ねる() {
        #expect(decide("http://example.com") == PasswordSaveDecision.none)
        #expect(decide("http://localhost:3000") == .save)
        #expect(decide("http://127.0.0.1:8080") == .save)
    }

    @Test func 別サイトの枠からは尋ねない() {
        #expect(decide("https://evil.net", main: "https://example.com", isMainFrame: false) == PasswordSaveDecision.none)
        #expect(decide("https://login.example.com", main: "https://www.example.com", isMainFrame: false) == .save)
    }
}

/// Apple のパスワードアプリの CSV（9.7）
struct PasswordCSVTests {
    @Test func 引用符_カンマと改行を含む欄_重ねた引用符() throws {
        let rows = PasswordCSV.records("a,\"b,c\",\"d\ne\",\"say \"\"hi\"\"\"\r\nx,,z\n")
        #expect(rows == [["a", "b,c", "d\ne", "say \"hi\""], ["x", "", "z"]])
    }

    @Test func 先頭のBOMとCRLF() throws {
        let parsed = try PasswordCSV.parse("\u{FEFF}Title,URL,Username,Password,Notes,OTPAuth\r\nEx,https://example.com/,tao,\"p,w\",\"メモ\r\n2 行目\",\r\n")
        #expect(parsed.items == [.init(title: "Ex", url: "https://example.com/", username: "tao", password: "p,w")])
        #expect(parsed.skipped == 0)
    }

    @Test func 列が足りない行と_URLかパスワードのない行は飛ばす() throws {
        let parsed = try PasswordCSV.parse("""
            Title,URL,Username,Password
            A,https://a.example,u
            B,,u,pw
            C,https://c.example,,pw

            """)
        #expect(parsed.items.map(\.url) == ["https://c.example"])
        #expect(parsed.items.first?.username == "")
        #expect(parsed.skipped == 2)
    }

    @Test func 列の名前で探す_Chromeの書き出しも読める() throws {
        let parsed = try PasswordCSV.parse("name,url,username,password,note\nEx,https://example.com,tao,pw,\n")
        #expect(parsed.items.first?.password == "pw")
        #expect(parsed.items.first?.origin?.description == "https://example.com")
    }

    @Test func URLかPasswordの列がなければ読めない() {
        #expect(throws: PasswordCSV.Failure.missingColumns) { try PasswordCSV.parse("Title,Username\nA,b\n") }
        #expect(throws: PasswordCSV.Failure.empty) { try PasswordCSV.parse("") }
    }
}
