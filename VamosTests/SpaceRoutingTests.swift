import AppKit
import Foundation
import Testing
import WebKit
@testable import Vamos

/// 外部リンクの振り分け（9.15）：使い方から、ほかのアプリで開いたリンクの Space を決める
@MainActor
struct SpaceRouterTests {
    /// 趣味（プロファイル A）と技術（プロファイル B）の 2 つの Space
    struct Fixture {
        var state: BrowserState
        var hobby: UUID
        var tech: UUID
        var hobbyProfile: UUID
        var techProfile: UUID
    }

    static func fixture() -> Fixture {
        let browser = Browser(state: .initial())
        let hobbyProfile = browser.state.profiles[0].id
        let hobby = browser.state.spaces[0].id
        let techProfile = browser.createProfile(name: "仕事")
        let tech = browser.createSpace(name: "技術", color: "#3478f6", profileID: techProfile)
        return Fixture(state: browser.state, hobby: hobby, tech: tech, hobbyProfile: hobbyProfile, techProfile: techProfile)
    }

    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func router() -> SpaceRouter {
        let router = SpaceRouter(file: nil)
        let start = start
        router.now = { start }
        return router
    }

    @Test func ドメインは登録可能なドメインにまとめる() {
        #expect(SpaceRouter.domain(of: URL(string: "https://docs.github.com/a?b#c")!) == "github.com")
        #expect(SpaceRouter.domain(of: URL(string: "https://www.example.co.jp/")!) == "example.co.jp")
        #expect(SpaceRouter.domain(of: URL(string: "http://localhost:3000/")!) == "localhost")
        #expect(SpaceRouter.domain(of: URL(string: "mailto:a@b.c")!) == nil)
        #expect(SpaceRouter.domain(of: URL(string: "file:///tmp/a")!) == nil)
    }

    @Test func 初めてのサイトは今のSpaceで開く() {
        let f = Self.fixture()
        let decision = router().decide(url: URL(string: "https://new.example/")!, state: f.state, current: f.hobby, source: nil, evidence: .init())
        #expect(decision.spaceID == f.hobby && !decision.routed)
    }

    @Test func 趣味のサイトと技術のサイトを別のSpaceで開く() {
        let f = Self.fixture()
        let router = router()
        for _ in 0..<5 { router.recordVisit(domain: "youtube.com", spaceID: f.hobby) }
        for _ in 0..<5 { router.recordVisit(domain: "github.com", spaceID: f.tech) }
        router.recordVisit(domain: "github.com", spaceID: f.hobby)

        let tech = router.decide(url: URL(string: "https://github.com/a/b")!, state: f.state, current: f.hobby, source: nil, evidence: .init())
        #expect(tech.spaceID == f.tech && tech.routed)
        let hobby = router.decide(url: URL(string: "https://www.youtube.com/watch?v=1")!, state: f.state, current: f.tech, source: nil, evidence: .init())
        #expect(hobby.spaceID == f.hobby && hobby.routed)
        // すでに合う Space にいるなら、そのまま
        let stay = router.decide(url: URL(string: "https://github.com/")!, state: f.state, current: f.tech, source: nil, evidence: .init())
        #expect(stay.spaceID == f.tech && !stay.routed)
    }

    @Test func 手がかりが少ないか差が小さければ動かさない() {
        let f = Self.fixture()
        let router = router()
        // 2 回だけ：最低の量に届かない
        router.recordVisit(domain: "a.example", spaceID: f.tech)
        router.recordVisit(domain: "a.example", spaceID: f.tech)
        #expect(!router.decide(url: URL(string: "https://a.example/")!, state: f.state, current: f.hobby, source: nil, evidence: .init()).routed)
        // 両方でよく使う：差が小さい
        for _ in 0..<10 { router.recordVisit(domain: "b.example", spaceID: f.tech) }
        for _ in 0..<9 { router.recordVisit(domain: "b.example", spaceID: f.hobby) }
        #expect(!router.decide(url: URL(string: "https://b.example/")!, state: f.state, current: f.hobby, source: nil, evidence: .init()).routed)
    }

    @Test func 同点なら今のSpace_次に今と同じプロファイル() {
        var f = Self.fixture()
        let router = router()
        // 同じプロファイルの Space をもう 1 つ（趣味 2）
        let browser = Browser(state: f.state)
        let hobby2 = browser.createSpace(name: "趣味 2", color: "#30a46c", profileID: f.hobbyProfile)
        f.state = browser.state
        // 技術と趣味 2 が同点：今（趣味）と同じプロファイルの趣味 2 を選ぶ
        for _ in 0..<6 {
            router.recordVisit(domain: "c.example", spaceID: f.tech)
            router.recordVisit(domain: "c.example", spaceID: hobby2)
        }
        let decision = router.decide(url: URL(string: "https://c.example/")!, state: f.state, current: f.hobby, source: nil, evidence: .init())
        #expect(decision.spaceID == hobby2)
        // 今の Space も同点なら動かさない
        for _ in 0..<6 { router.recordVisit(domain: "c.example", spaceID: f.hobby) }
        #expect(!router.decide(url: URL(string: "https://c.example/")!, state: f.state, current: f.hobby, source: nil, evidence: .init()).routed)
    }

    @Test func ピン留めがいちばん強い() {
        let f = Self.fixture()
        let browser = Browser(state: f.state)
        browser.switchSpace(f.tech)
        let tab = browser.openTab(url: URL(string: "https://mail.corp.example/inbox")!, origin: .user, select: true)
        browser.togglePin(tab)
        let router = router()
        // 趣味でも何度か開いているが、技術にピン留めがある
        for _ in 0..<5 { router.recordVisit(domain: "corp.example", spaceID: f.hobby) }
        let decision = router.decide(url: URL(string: "https://corp.example/x")!, state: browser.state, current: f.hobby, source: nil, evidence: .init())
        #expect(decision.spaceID == f.tech && decision.routed)
    }

    @Test func 保存したパスワードとログインのCookieはプロファイルの手がかり() {
        let f = Self.fixture()
        let router = router()
        let url = URL(string: "https://bank.example/login")!
        // 何も使っていなくても、パスワードを保存したプロファイルの Space へ
        let credential = router.decide(url: url, state: f.state, current: f.hobby, source: nil, evidence: .init(credentialProfiles: [f.techProfile]))
        #expect(credential.spaceID == f.tech && credential.routed)
        // Cookie だけでも動かす（最低の量 3 に届く）
        let cookie = router.decide(url: url, state: f.state, current: f.hobby, source: nil, evidence: .init(cookieProfiles: [f.techProfile]))
        #expect(cookie.spaceID == f.tech)
        // 両方のプロファイルでログインしていれば決められない
        let both = router.decide(url: url, state: f.state, current: f.hobby, source: nil, evidence: .init(cookieProfiles: [f.techProfile, f.hobbyProfile]))
        #expect(!both.routed)
    }

    @Test func ログインらしいCookieを見分ける() {
        let now = start
        func cookie(_ name: String, _ domain: String, expires: Date? = nil) -> HTTPCookie {
            var p: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "1", .domain: domain, .path: "/"]
            if let expires { p[.expires] = expires }
            return HTTPCookie(properties: p)!
        }
        #expect(SpaceRouter.hasSessionCookie([cookie("session_id", ".github.com")], domain: "github.com", now: now))
        #expect(SpaceRouter.hasSessionCookie([cookie("user_session", "github.com", expires: now + 3600)], domain: "github.com", now: now))
        // 期限切れ、別のサイト、ログインと関係ない名前
        #expect(!SpaceRouter.hasSessionCookie([cookie("user_session", "github.com", expires: now - 1)], domain: "github.com", now: now))
        #expect(!SpaceRouter.hasSessionCookie([cookie("session", "example.com")], domain: "github.com", now: now))
        #expect(!SpaceRouter.hasSessionCookie([cookie("_ga", "github.com")], domain: "github.com", now: now))
    }

    @Test func 訂正で判定が入れ替わる() {
        let f = Self.fixture()
        let router = router()
        for _ in 0..<5 { router.recordVisit(domain: "news.example", spaceID: f.tech) }
        let url = URL(string: "https://news.example/")!
        #expect(router.decide(url: url, state: f.state, current: f.hobby, source: nil, evidence: .init()).spaceID == f.tech)
        // 技術へ振り分けたが、利用者が趣味で開き直した
        router.recordCorrection(domain: "news.example", source: nil, from: f.tech, to: f.hobby)
        #expect(router.decide(url: url, state: f.state, current: f.tech, source: nil, evidence: .init()).spaceID == f.hobby)
        #expect(!router.decide(url: url, state: f.state, current: f.hobby, source: nil, evidence: .init()).routed)
    }

    @Test func 送り元のアプリも手がかりにする() {
        let f = Self.fixture()
        let router = router()
        // Slack から開いたものは、いつも技術で使っている
        for _ in 0..<8 { router.recordSource("com.tinyspeck.slackmacgap", spaceID: f.tech) }
        router.recordVisit(domain: "docs.example", spaceID: f.tech)
        let url = URL(string: "https://docs.example/")!
        let fromSlack = router.decide(url: url, state: f.state, current: f.hobby, source: "com.tinyspeck.slackmacgap", evidence: .init())
        #expect(fromSlack.spaceID == f.tech && fromSlack.routed)
        // ほかのアプリからなら、手がかりが足りない
        #expect(!router.decide(url: url, state: f.state, current: f.hobby, source: "com.apple.mail", evidence: .init()).routed)
    }

    @Test func 古い使い方は薄れる() {
        let f = Self.fixture()
        let router = router()
        var clock = start
        router.now = { clock }
        for _ in 0..<6 { router.recordVisit(domain: "old.example", spaceID: f.tech) }
        let url = URL(string: "https://old.example/")!
        #expect(router.decide(url: url, state: f.state, current: f.hobby, source: nil, evidence: .init()).routed)
        // 30 日で半分、90 日で 1/8（6 → 0.75）。最低の量を下回る
        clock = start + SpaceRouter.halfLife
        #expect(abs((router.decide(url: url, state: f.state, current: f.hobby, source: nil, evidence: .init()).scores[f.tech] ?? 0) - 3) < 0.001)
        clock = start + 3 * SpaceRouter.halfLife
        #expect(!router.decide(url: url, state: f.state, current: f.hobby, source: nil, evidence: .init()).routed)
        // 新しく使うと、その時点の値に足す
        router.recordVisit(domain: "old.example", spaceID: f.hobby)
        #expect(abs((router.data.domains["old.example"]?[f.hobby.uuidString]?.value(at: clock) ?? 0) - 1) < 0.001)
    }

    @Test func 切ったら振り分けない() {
        let f = Self.fixture()
        let router = router()
        for _ in 0..<10 { router.recordVisit(domain: "github.com", spaceID: f.tech) }
        router.isEnabled = false
        #expect(!router.decide(url: URL(string: "https://github.com/")!, state: f.state, current: f.hobby, source: nil, evidence: .init()).routed)
        // 切っている間は覚えない
        router.recordVisit(domain: "off.example", spaceID: f.tech)
        #expect(router.data.domains["off.example"] == nil)
        router.isEnabled = true
        router.clear()
        #expect(router.data.domains.isEmpty && router.isEnabled)
    }

    @Test func なくなったSpaceは忘れる() {
        let f = Self.fixture()
        let router = router()
        router.recordVisit(domain: "a.example", spaceID: f.tech)
        router.recordVisit(domain: "a.example", spaceID: UUID())
        router.forgetSpaces(except: [f.tech, f.hobby])
        #expect(router.data.domains["a.example"]?.keys.sorted() == [f.tech.uuidString])
    }

    // MARK: 保存

    @Test func 保存して読み直す_読めないファイルは残して空から() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRouting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "routing.json")
        let space = UUID()
        let router = SpaceRouter(file: file)
        router.recordVisit(domain: "github.com", spaceID: space)
        router.isEnabled = false
        router.saveNow()
        let json = try String(contentsOf: file, encoding: .utf8)
        // 覚えるのはドメインと数だけ
        #expect(json.contains("github.com") && !json.contains("https://"))
        let reloaded = SpaceRouter(file: file)
        #expect(reloaded.data.domains["github.com"]?[space.uuidString]?.value == 1)
        #expect(abs((reloaded.data.domains["github.com"]?[space.uuidString]?.at.timeIntervalSince1970 ?? 0) - Date().timeIntervalSince1970) < 60)
        #expect(!reloaded.isEnabled)

        // 壊れたファイル：改名して残し、控えから戻す
        try Data("{\"domains\": [".utf8).write(to: file)
        let recovered = SpaceRouter(file: file)
        #expect(recovered.data.domains["github.com"] != nil)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names.contains { $0.hasPrefix("routing.broken-") })

        // 控えもなければ空から
        try FileManager.default.removeItem(at: directory.appending(path: "backups"))
        try Data([0xff, 0x00, 0x13]).write(to: file)
        let empty = SpaceRouter(file: file)
        #expect(empty.data.domains.isEmpty && empty.isEnabled)
    }

    @Test func 新しい版のファイルは上書きしない() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRouting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "routing.json")
        let future = Data("{\"version\": 99, \"enabled\": true, \"domains\": {}, \"sources\": {}}".utf8)
        try future.write(to: file)
        let router = SpaceRouter(file: file)
        router.recordVisit(domain: "a.example", spaceID: UUID())
        router.saveNow()
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let broken = try #require(names.first { $0.hasPrefix("routing.broken-") })
        #expect(try Data(contentsOf: directory.appending(path: broken)) == future)
    }

    @Test func 大きさに上限を置く() {
        var data = SpaceRouter.Learned()
        let now = start
        for i in 0..<(SpaceRouter.maxDomains + 300) {
            data.domains["d\(i).example"] = [UUID().uuidString: .init(value: 1, at: now + Double(i))]
        }
        // 薄れきった数は捨てる
        data.domains["faded.example"] = [UUID().uuidString: .init(value: 1, at: now - 20 * SpaceRouter.halfLife)]
        var many: [String: SpaceRouter.Affinity] = [:]
        for i in 0..<40 { many[UUID().uuidString] = .init(value: Double(i + 1), at: now) }
        data.sources["app"] = many
        let pruned = SpaceRouter.pruned(data, now: now + Double(SpaceRouter.maxDomains + 300))
        #expect(pruned.domains.count == SpaceRouter.maxDomains)
        #expect(pruned.domains["faded.example"] == nil)
        // 新しいものを残す
        #expect(pruned.domains["d\(SpaceRouter.maxDomains + 299).example"] != nil)
        #expect(pruned.domains["d0.example"] == nil)
        #expect(pruned.sources["app"]?.count == SpaceRouter.maxSpacesPerEntry)
        #expect(pruned.sources["app"]?.values.map(\.value).min() == Double(40 - SpaceRouter.maxSpacesPerEntry + 1))
    }

    @Test func 数でない値は読むときに捨てる() throws {
        let json = """
        {"version":1,"enabled":true,"domains":{"a.example":{"\(UUID().uuidString)":{"value":"nan","at":1800000000},"not-a-uuid":{"value":1,"at":1800000000}}},"sources":{}}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        let data = try decoder.decode(SpaceRouter.Learned.self, from: Data(json.utf8))
        #expect(SpaceRouter.sanitized(data).domains.isEmpty)
    }
}

/// 送り元のアプリ（GetURL の Apple Event の送り元）
final class AppleEventProbe: NSObject {
    var sender: pid_t?
    var urls: [URL] = []
    @objc func handle(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        sender = LinkSource.senderPID(of: event)
        urls = LinkSource.urls(of: event)
    }
}

@MainActor
struct LinkSourceTests {
    /// システムが届けた Apple Event には送り元のプロセス ID が付き、サンドボックスの中から読める（自分宛てに送って確かめる）
    @Test func 届いたApple_Eventから送り元とURLを読める() throws {
        let probe = AppleEventProbe()
        let eventClass: AEEventClass = 0x5654_5354 // 'VTST'（本物の GetURL の受け口には触れない）
        let manager = NSAppleEventManager.shared()
        manager.setEventHandler(probe, andSelector: #selector(AppleEventProbe.handle(_:withReplyEvent:)), forEventClass: eventClass, andEventID: AEEventID(kAEGetURL))
        defer { manager.removeEventHandler(forEventClass: eventClass, andEventID: AEEventID(kAEGetURL)) }
        let event = NSAppleEventDescriptor(eventClass: eventClass, eventID: AEEventID(kAEGetURL), targetDescriptor: .currentProcess(),
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: " https://github.com/a/b \n"), forKeyword: keyDirectObject)
        _ = try event.sendEvent(options: [.noReply], timeout: 2)
        #expect(probe.sender == ProcessInfo.processInfo.processIdentifier)
        #expect(probe.urls == [URL(string: "https://github.com/a/b")!])
        // 自分から開いたものは、送り元のアプリとしない
        #expect(LinkSource.bundleID(senderPID: try #require(probe.sender)) == nil)
    }

    @Test func プロセスIDからバンドルIDを得る() throws {
        let dock = try #require(NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.dock" })
        #expect(LinkSource.bundleID(senderPID: dock.processIdentifier) == "com.apple.dock")
        #expect(LinkSource.bundleID(senderPID: 0) == nil)
        #expect(LinkSource.bundleID(senderPID: -1) == nil)
    }
}

/// 組み立てた全体：外部リンクを開く道筋（AppSession）で、Space を選び、知らせ、開き直しを訂正として覚える
@MainActor
final class ExternalLinkRoutingTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRoutingE2E-\(UUID().uuidString)")
    let service = "Vamos Passwords Routing \(UUID().uuidString)"
    var stores: [UUID: WKWebsiteDataStore] = [:]

    deinit {
        try? FileManager.default.removeItem(at: directory)
        PasswordStore.removeAllKeychainItems(service: service)
    }

    func makeSession() -> AppSession {
        let access = TabRuntime.DataStoreAccess(make: { [unowned self] identifier in
            if let store = stores[identifier] { return store }
            let store = WKWebsiteDataStore.nonPersistent()
            stores[identifier] = store
            return store
        }, remove: { _ in })
        return AppSession(directory: directory, dataStores: access, passwordService: service)
    }

    @Test func よく使うSpaceで開き_開き直すと覚え直す() async throws {
        let session = makeSession()
        let browser = session.browser
        let hobby = browser.state.spaces[0].id
        let work = browser.createProfile(name: "仕事")
        let tech = browser.createSpace(name: "技術", color: "#3478f6", profileID: work)
        // 技術の Space で github.com を何度も見る
        browser.switchSpace(tech)
        let seen = browser.openTab(url: URL(string: "https://github.com/")!, origin: .user, select: true)
        for path in ["a", "b", "c", "d"] {
            session.routing.pageCommitted(seen, url: URL(string: "https://example.org/\(path)")!)
            session.routing.pageCommitted(seen, url: URL(string: "https://github.com/\(path)")!)
        }
        browser.switchSpace(hobby)

        var notices: [(UUID, String)] = []
        var undo: (() -> Void)?
        session.routing.showNotice = { id, name, action in notices.append((id, name)); undo = action }
        let opened = await session.routing.open([URL(string: "https://github.com/owner/repo/pull/1")!], source: "com.tinyspeck.slackmacgap")
        let (tabID, decision) = try #require(opened.first)
        #expect(decision.routed && decision.spaceID == tech)
        #expect(browser.state.activeSpaceID == tech && browser.selectedTabID == tabID)
        #expect(browser.state.place(of: tabID) == .tab(spaceID: tech))
        #expect(notices.map(\.1) == ["技術"])
        // 振り分けて開いたこと自体は数えない
        let before = session.routing.router.data.domains["github.com"]?[tech.uuidString]?.value
        session.routing.pageCommitted(tabID, url: URL(string: "https://github.com/owner/repo/pull/1")!)
        #expect(session.routing.router.data.domains["github.com"]?[tech.uuidString]?.value == before)

        // 「今のSpaceで開き直す」：趣味へ移って表示し、訂正として覚える
        let undoAction = try #require(undo)
        undoAction()
        #expect(browser.state.place(of: tabID) == .tab(spaceID: hobby))
        #expect(browser.state.activeSpaceID == hobby && browser.selectedTabID == tabID)
        let learned = session.routing.router.data.domains["github.com"] ?? [:]
        #expect((learned[hobby.uuidString]?.value ?? 0) >= SpaceRouter.Weight.correction)
        // 送り元のアプリの数も、趣味へ寄る
        let sources = session.routing.router.data.sources["com.tinyspeck.slackmacgap"] ?? [:]
        #expect((sources[hobby.uuidString]?.value ?? 0) > (sources[tech.uuidString]?.value ?? 0))

        // 保存して読み直しても残る
        session.saveEverything()
        let next = makeSession()
        #expect(next.routing.router.data.domains["github.com"] != nil)
    }

    @Test func 振り分けたタブを手で別のSpaceへ移したら訂正として覚える() async throws {
        let session = makeSession()
        let browser = session.browser
        let hobby = browser.state.spaces[0].id
        let work = browser.createProfile(name: "仕事")
        let tech = browser.createSpace(name: "技術", color: "#3478f6", profileID: work)
        for _ in 0..<6 { session.routing.router.recordVisit(domain: "news.example", spaceID: tech) }
        let opened = await session.routing.open([URL(string: "https://news.example/today")!], source: nil, current: hobby)
        let tabID = try #require(opened.first?.tabID)
        #expect(browser.state.place(of: tabID) == .tab(spaceID: tech))
        browser.move(tabID, to: .space(hobby))
        #expect(session.routing.routes[tabID] == nil)
        #expect((session.routing.router.data.domains["news.example"]?[hobby.uuidString]?.value ?? 0) >= SpaceRouter.Weight.correction)
        // 次からは趣味のまま
        let again = await session.routing.open([URL(string: "https://news.example/tomorrow")!], source: nil, current: hobby)
        #expect(again.first?.decision.routed == false)
    }

    @Test func ログインのCookieがあるプロファイルのSpaceで開く() async throws {
        let session = makeSession()
        let browser = session.browser
        let hobby = browser.state.spaces[0].id
        let work = browser.createProfile(name: "仕事")
        let tech = browser.createSpace(name: "技術", color: "#3478f6", profileID: work)
        // ほかのテストと並ぶと Cookie の読み出しが遅いので、ここでは待つ上限を延ばす
        session.routing.cookieTimeout = .seconds(20)
        // 仕事のプロファイルのデータストアに、ログインの Cookie を置く
        let workStore = try #require(browser.state.profile(work)?.dataStoreID)
        _ = await session.runtime.cookies(profileID: work)
        let store = try #require(stores[workStore])
        await store.httpCookieStore.setCookie(HTTPCookie(properties: [.name: "session_token", .value: "x", .domain: ".intra.example", .path: "/", .secure: true])!)
        let evidence = await session.routing.gatherEvidence(for: URL(string: "https://app.intra.example/")!)
        #expect(evidence.cookieProfiles == [work])
        let opened = await session.routing.open([URL(string: "https://app.intra.example/doc")!], source: nil, current: hobby)
        #expect(opened.first?.decision.spaceID == tech)
        // 保存したパスワードも手がかり
        session.runtime.passwords.store.save(profileID: browser.state.profiles[0].id, origin: PasswordOrigin("https://shop.example")!, username: "a", password: "p")
        let credential = await session.routing.gatherEvidence(for: URL(string: "https://www.shop.example/")!)
        #expect(credential.credentialProfiles == [browser.state.profiles[0].id])
    }

    @Test func Cookieが遅くても待ちすぎない() async {
        let session = makeSession()
        let browser = session.browser
        _ = browser.createProfile(name: "仕事")
        session.routing.cookieTimeout = .milliseconds(50)
        session.routing.cookieSource = { _ in
            try? await Task.sleep(for: .seconds(60))
            return []
        }
        let clock = ContinuousClock()
        let started = clock.now
        let evidence = await session.routing.gatherEvidence(for: URL(string: "https://slow.example/")!)
        #expect(evidence.cookieProfiles.isEmpty)
        // Cookie を待ち切らない（ほかのテストでメインが混んでいても、60 秒よりずっと前に返る）
        #expect(clock.now - started < .seconds(15))
    }

    @Test func プライベートのタブは覚えない() {
        let session = makeSession()
        let browser = session.browser
        let tab = browser.openTab(url: URL(string: "https://secret.example/")!, origin: .user, select: true)
        session.routing.isPrivateTab = { $0 == tab }
        session.routing.pageCommitted(tab, url: URL(string: "https://secret.example/a")!)
        #expect(session.routing.router.data.domains["secret.example"] == nil)
    }
}
