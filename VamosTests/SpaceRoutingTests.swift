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

    /// `space` で `url` を `times` 回使った
    func use(_ router: SpaceRouter, _ url: String, in space: UUID, state: BrowserState, times: Int = 1, title: String? = nil,
             source: String? = nil, weight: Double = 1, calibrate: Bool = false) {
        for _ in 0..<times {
            let example = router.example(url: URL(string: url)!, content: .init(title: title), source: source, state: state)
            router.learn(example, space: space, weight: weight, calibrate: calibrate)
        }
    }

    func decide(_ router: SpaceRouter, _ url: String, state: BrowserState, current: UUID, content: RoutingFeatures.Content? = nil,
                source: String? = nil, evidence: SpaceRouter.Evidence = .init()) -> SpaceRouter.Decision {
        let url = URL(string: url)!
        return router.decide(router.example(url: url, content: content, source: source, state: state, evidence: evidence), url: url, state: state, current: current)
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
        let decision = decide(router(), "https://new.example/", state: f.state, current: f.hobby)
        #expect(decision.spaceID == f.hobby && !decision.routed)
    }

    @Test func 趣味のサイトと技術のサイトを別のSpaceで開く() {
        let f = Self.fixture()
        let router = router()
        use(router, "https://www.youtube.com/watch?v=1", in: f.hobby, state: f.state, times: 15)
        use(router, "https://github.com/a/b", in: f.tech, state: f.state, times: 15)
        use(router, "https://github.com/a/b", in: f.hobby, state: f.state)

        let tech = decide(router, "https://github.com/a/b/pull/1", state: f.state, current: f.hobby)
        #expect(tech.spaceID == f.tech && tech.routed, "\(tech)")
        let hobby = decide(router, "https://www.youtube.com/watch?v=2", state: f.state, current: f.tech)
        #expect(hobby.spaceID == f.hobby && hobby.routed, "\(hobby)")
        // すでに合う Space にいるなら、そのまま
        let stay = decide(router, "https://github.com/", state: f.state, current: f.tech)
        #expect(stay.spaceID == f.tech && !stay.routed)
    }

    /// 同じ YouTube でも、チャンネルで Space が分かれる（ドメインだけでは決められないもの）
    @Test func 同じサイトでもチャンネルで分ける() {
        let f = Self.fixture()
        let router = router()
        for i in 0..<15 {
            let hobbyExample = router.example(url: URL(string: "https://www.youtube.com/watch?v=h\(i)")!,
                                              content: .init(title: "作業用BGM ジャズ \(i)", channel: "youtube:@jazzcafe"), state: f.state)
            router.learn(hobbyExample, space: f.hobby, weight: 1)
            let techExample = router.example(url: URL(string: "https://www.youtube.com/watch?v=t\(i)")!,
                                             content: .init(title: "Swift Concurrency 解説 \(i)", channel: "youtube:@appledeveloper"), state: f.state)
            router.learn(techExample, space: f.tech, weight: 1)
        }
        let tech = decide(router, "https://www.youtube.com/watch?v=new1", state: f.state, current: f.hobby,
                          content: .init(title: "WWDC Swift の新機能", channel: "youtube:@appledeveloper"))
        #expect(tech.spaceID == f.tech && tech.routed, "\(tech)")
        let hobby = decide(router, "https://www.youtube.com/watch?v=new2", state: f.state, current: f.tech,
                           content: .init(title: "カフェ ジャズ 3時間", channel: "youtube:@jazzcafe"))
        #expect(hobby.spaceID == f.hobby && hobby.routed, "\(hobby)")
        // 中身が分からなければ決めない
        #expect(!decide(router, "https://www.youtube.com/watch?v=new3", state: f.state, current: f.hobby).routed)
    }

    /// L0：URL のアカウントの印（authuser=1）が 1 つの Space でだけ使われてきたら、それで決める
    @Test func アカウントの印は確かな手がかり() {
        let f = Self.fixture()
        let router = router()
        use(router, "https://docs.google.com/document/d/abc/edit?authuser=1", in: f.tech, state: f.state, times: 2)
        use(router, "https://docs.google.com/document/d/xyz/edit?authuser=0", in: f.hobby, state: f.state, times: 2)
        let work = decide(router, "https://docs.google.com/spreadsheets/d/new/edit?authuser=1", state: f.state, current: f.hobby)
        #expect(work.spaceID == f.tech && work.routed && work.anchored)
        let personal = decide(router, "https://mail.google.com/mail/u/0/#inbox", state: f.state, current: f.tech)
        #expect(personal.spaceID == f.hobby && personal.anchored)
        // 両方で使った印は確かではない
        use(router, "https://docs.google.com/document/d/q/edit?authuser=1", in: f.hobby, state: f.state, times: 2)
        #expect(!decide(router, "https://docs.google.com/document/d/r/edit?authuser=1", state: f.state, current: f.hobby).anchored)
    }

    /// L0：会議の予定のカレンダー（アカウント）
    @Test func 会議は予定のカレンダーで決める() {
        let f = Self.fixture()
        let router = router()
        func content(_ title: String, _ calendar: String) -> RoutingFeatures.Content {
            .init(title: title, event: .init(title: title, notes: "", calendarID: calendar, account: calendar + "@example.com"))
        }
        for (i, title) in ["週次定例", "1on1", "設計レビュー"].enumerated() {
            router.learn(router.example(url: URL(string: "https://meet.google.com/aaa-bbbb-cc\(i)")!, content: content(title, "work"), state: f.state),
                         space: f.tech, weight: 1)
        }
        for (i, title) in ["歯医者", "家族の集まり", "友だちと通話"].enumerated() {
            router.learn(router.example(url: URL(string: "https://meet.google.com/ppp-qqqq-rr\(i)")!, content: content(title, "home"), state: f.state),
                         space: f.hobby, weight: 1)
        }
        let decision = decide(router, "https://meet.google.com/xyz-abcd-efg", state: f.state, current: f.hobby, content: content("採用面談", "work"))
        #expect(decision.spaceID == f.tech && decision.anchored)
        // 予定が分からなければ決めない（Meet はどの Space でも使う）
        #expect(!decide(router, "https://meet.google.com/xyz-abcd-efg", state: f.state, current: f.hobby).routed)
    }

    @Test func 手がかりが少ないか差が小さければ動かさない() {
        let f = Self.fixture()
        let router = router()
        use(router, "https://a.example/", in: f.tech, state: f.state, times: 2)
        #expect(!decide(router, "https://a.example/", state: f.state, current: f.hobby).routed)
        use(router, "https://b.example/", in: f.tech, state: f.state, times: 10)
        use(router, "https://b.example/", in: f.hobby, state: f.state, times: 9)
        #expect(!decide(router, "https://b.example/", state: f.state, current: f.hobby).routed)
    }

    @Test func ピン留めがいちばん強い() {
        let f = Self.fixture()
        let browser = Browser(state: f.state)
        browser.switchSpace(f.tech)
        let tab = browser.openTab(url: URL(string: "https://mail.corp.example/inbox")!, origin: .user, select: true)
        browser.togglePin(tab)
        let router = router()
        // ピン留めと同じ URL は L0
        let exact = decide(router, "https://mail.corp.example/inbox", state: browser.state, current: f.hobby)
        #expect(exact.spaceID == f.tech && exact.anchored)
        // 同じサイトの別のページ：ピン留めの事前の確率で振り分ける
        let site = decide(router, "https://corp.example/x", state: browser.state, current: f.hobby)
        #expect(site.spaceID == f.tech && site.routed)
    }

    @Test func 保存したパスワードとログインのCookieはプロファイルの手がかり() {
        let f = Self.fixture()
        let router = router()
        let url = "https://bank.example/login"
        // パスワードと Cookie の両方があるプロファイルの Space へ
        let both = decide(router, url, state: f.state, current: f.hobby, evidence: .init(credentialProfiles: [f.techProfile], cookieProfiles: [f.techProfile]))
        #expect(both.spaceID == f.tech && both.routed)
        // 両方のプロファイルでログインしていれば決められない
        let ambiguous = decide(router, url, state: f.state, current: f.hobby, evidence: .init(cookieProfiles: [f.techProfile, f.hobbyProfile]))
        #expect(!ambiguous.routed)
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
        #expect(!SpaceRouter.hasSessionCookie([cookie("user_session", "github.com", expires: now - 1)], domain: "github.com", now: now))
        #expect(!SpaceRouter.hasSessionCookie([cookie("session", "example.com")], domain: "github.com", now: now))
        #expect(!SpaceRouter.hasSessionCookie([cookie("_ga", "github.com")], domain: "github.com", now: now))
    }

    @Test func 訂正で判定が入れ替わる() {
        let f = Self.fixture()
        let router = router()
        use(router, "https://news.example/a", in: f.tech, state: f.state, times: 15)
        #expect(decide(router, "https://news.example/b", state: f.state, current: f.hobby).spaceID == f.tech)
        // 技術へ振り分けたが、利用者が趣味へ移した（強い訂正）
        use(router, "https://news.example/c", in: f.hobby, state: f.state, times: 4, weight: 3)
        #expect(!decide(router, "https://news.example/e", state: f.state, current: f.hobby).routed)
    }

    @Test func 送り元のアプリも手がかりにする() {
        let f = Self.fixture()
        let router = router()
        // Slack から開いたものは、いつも技術で使っている
        for i in 0..<15 { use(router, "https://site\(i).example/", in: f.tech, state: f.state, source: "com.tinyspeck.slackmacgap") }
        for i in 0..<15 { use(router, "https://other\(i).example/", in: f.hobby, state: f.state, source: "com.apple.mail") }
        use(router, "https://docs.example/", in: f.tech, state: f.state, times: 3)
        let fromSlack = decide(router, "https://docs.example/", state: f.state, current: f.hobby, source: "com.tinyspeck.slackmacgap")
        #expect(fromSlack.spaceID == f.tech)
        let fromMail = decide(router, "https://docs.example/", state: f.state, current: f.hobby, source: "com.apple.mail")
        #expect((fromSlack.probabilities[f.tech] ?? 0) > (fromMail.probabilities[f.tech] ?? 0))
    }

    @Test func 古い使い方は薄れる() {
        let f = Self.fixture()
        let router = router()
        var clock = start
        router.now = { clock }
        use(router, "https://old.example/", in: f.tech, state: f.state, times: 15)
        #expect(decide(router, "https://old.example/", state: f.state, current: f.hobby).routed)
        clock = start + 8 * router.tuning.halfLife
        #expect(!decide(router, "https://old.example/", state: f.state, current: f.hobby).routed)
    }

    @Test func しきい値は誤りで上がり_合っていれば少しずつ下がる() {
        let f = Self.fixture()
        let router = router()
        use(router, "https://x.example/", in: f.tech, state: f.state, times: 20)
        let before = router.model.tau
        // 自信を持って技術を選ぶところで、利用者は趣味で使った（誤り）
        use(router, "https://x.example/", in: f.hobby, state: f.state, calibrate: true)
        #expect(router.model.tau > before + 0.04)
        let raised = router.model.tau
        use(router, "https://x.example/", in: f.tech, state: f.state, times: 5, calibrate: true)
        #expect(router.model.tau < raised)
    }

    @Test func 切ったら振り分けない() {
        let f = Self.fixture()
        let router = router()
        use(router, "https://github.com/", in: f.tech, state: f.state, times: 15)
        router.isEnabled = false
        #expect(!decide(router, "https://github.com/", state: f.state, current: f.hobby).routed)
        let count = router.model.counts.count
        use(router, "https://off.example/", in: f.tech, state: f.state)
        #expect(router.model.counts.count == count)
        router.isEnabled = true
        let salt = router.model.salt
        router.clear()
        #expect(router.model.counts.isEmpty && router.model.totals.isEmpty && router.isEnabled && router.model.salt != salt)
    }

    @Test func なくなったSpaceは忘れる() {
        let f = Self.fixture()
        let router = router()
        let gone = UUID()
        var state = f.state
        state.spaces.append(Space(id: gone, name: "x", color: "#000000", profileID: f.hobbyProfile, pinned: [], tabs: [], selectedTabID: nil, split: nil))
        use(router, "https://a.example/", in: gone, state: state, times: 2)
        router.forgetSpaces(except: [f.tech, f.hobby])
        #expect(router.model.counts.values.allSatisfy { $0.c[gone.uuidString] == nil })
        #expect(router.model.totals[gone.uuidString] == nil)
    }

    // MARK: 特徴

    @Test func URLのアカウントとパスの特徴() {
        func keys(_ s: String, content: RoutingFeatures.Content? = nil) -> Set<String> {
            Set(RoutingFeatures.extract(url: URL(string: s)!, content: content, date: start).map { "\($0.group.rawValue)=\($0.key)" })
        }
        let docs = keys("https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUvWxYz0123456789/edit?authuser=1")
        #expect(docs.contains("domain=google.com") && docs.contains("host=docs.google.com") && docs.contains("account=google:1"))
        #expect(docs.contains("path=docs.google.com/document"))
        // ID らしいものはパスに入れない
        #expect(!docs.contains { $0.contains("1abcdefghijklmnopqrstuvwxyz") })
        #expect(keys("https://mail.google.com/mail/u/2/#inbox").contains("account=google:2"))
        let gh = keys("https://github.com/acme-corp/api/pull/12")
        #expect(gh.contains("account=github:acme-corp") && gh.contains("path=github.com/acme-corp/api"))
        #expect(keys("https://app.slack.com/client/T01ABCD/C02").contains("account=slack:t01abcd"))
        #expect(keys("https://www.youtube.com/@AppleDeveloper/videos").contains("channel=youtube:@appledeveloper"))
        let titled = keys("https://www.youtube.com/watch?v=1", content: .init(title: "Swift Concurrency の解説", channel: "youtube:@x"))
        #expect(titled.contains("title=swift") && titled.contains("title=concurrency") && titled.contains("channel=youtube:@x"))
        #expect(!titled.contains("title=の"))
        let tokens = RoutingFeatures.tokens("京都の紅葉 旅行Vlog")
        #expect(tokens.contains("京都") && tokens.contains("紅葉"))
        #expect(RoutingFeatures.meetingCode(URL(string: "https://meet.google.com/abc-defg-hij?authuser=1")!) == "abc-defg-hij")
        #expect(RoutingFeatures.meetingCode(URL(string: "https://acme.zoom.us/j/81234567890?pwd=x")!) == "81234567890")
        #expect(RoutingFeatures.meetingCode(URL(string: "https://meet.google.com/landing")!) == nil)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let monday10 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 10))!
        let saturday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 10))!
        #expect(RoutingFeatures.timeBucket(monday10, calendar: calendar) == "work")
        #expect(RoutingFeatures.timeBucket(saturday, calendar: calendar) == "weekend")
    }

    @Test func oEmbedは決まった窓口だけ() throws {
        let youtube = try #require(RoutingContentFetcher.oEmbedEndpoint(for: URL(string: "https://www.youtube.com/watch?v=abc&t=10")!))
        #expect(youtube.host() == "www.youtube.com" && youtube.path == "/oembed")
        #expect(RoutingContentFetcher.oEmbedEndpoint(for: URL(string: "https://youtu.be/abc")!) != nil)
        #expect(RoutingContentFetcher.oEmbedEndpoint(for: URL(string: "https://vimeo.com/123456")!)?.host() == "vimeo.com")
        #expect(RoutingContentFetcher.oEmbedEndpoint(for: URL(string: "https://www.youtube.com/@x")!) == nil)
        #expect(RoutingContentFetcher.oEmbedEndpoint(for: URL(string: "https://example.com/watch?v=1")!) == nil)
        let json = Data(#"{"title":"Swift の新機能","author_name":"Apple Developer","author_url":"https://www.youtube.com/@AppleDeveloper"}"#.utf8)
        let content = try #require(RoutingContentFetcher.parseOEmbed(json))
        #expect(content.title == "Swift の新機能" && content.channel == "youtube:@appledeveloper" && content.channelName == "Apple Developer")
        #expect(RoutingContentFetcher.parseOEmbed(Data("<html>".utf8)) == nil)
    }

    /// 決めるのは 1 ミリ秒未満（Apple Intelligence なし。特徴を取り出したあと）
    @Test func 判定は速い() {
        let f = Self.fixture()
        let router = router()
        for i in 0..<300 {
            use(router, "https://site\(i % 40).example/p\(i)", in: i % 2 == 0 ? f.hobby : f.tech, state: f.state, title: "題名 \(i) swift ジャズ")
        }
        let url = URL(string: "https://site3.example/x")!
        let example = router.example(url: url, content: .init(title: "Swift ジャズ"), state: f.state)
        let clock = ContinuousClock()
        let started = clock.now
        for _ in 0..<200 { _ = router.decide(example, url: url, state: f.state, current: f.hobby) }
        #expect((clock.now - started) / 200 < .milliseconds(1))
    }

    // MARK: 保存

    @Test func 保存して読み直す_読めないファイルは残して空から() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRouting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "routing.json")
        let f = Self.fixture()
        let router = SpaceRouter(file: file)
        let start = start
        router.now = { start }
        use(router, "https://github.com/secret-org/private-repo", in: f.tech, state: f.state, times: 3, title: "社外秘の計画")
        router.isEnabled = false
        router.calendarEnabled = true
        router.flush()
        let json = try String(contentsOf: file, encoding: .utf8)
        // 覚えるのはハッシュと数だけ：URL・ドメイン・題名は残さない
        #expect(!json.contains("github") && !json.contains("secret") && !json.contains("社外秘") && !json.contains("https"))
        let reloaded = SpaceRouter(file: file)
        #expect(reloaded.model == router.model)
        #expect(!reloaded.isEnabled && reloaded.calendarEnabled)

        // 壊れたファイル：改名して残し、控えから戻す
        try Data("{\"version\": 2, \"counts\": [".utf8).write(to: file)
        let recovered = SpaceRouter(file: file)
        #expect(!recovered.model.counts.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names.contains { $0.hasPrefix("routing.broken-") })

        // 控えもなければ空から
        try FileManager.default.removeItem(at: directory.appending(path: "backups"))
        try Data([0xff, 0x00, 0x13]).write(to: file)
        let empty = SpaceRouter(file: file)
        #expect(empty.model.counts.isEmpty && empty.isEnabled)
    }

    @Test func 新しい版のファイルは上書きしない() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRouting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "routing.json")
        let future = Data("{\"version\": 99, \"enabled\": true}".utf8)
        try future.write(to: file)
        let router = SpaceRouter(file: file)
        router.isEnabled = false
        router.flush()
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let broken = try #require(names.first { $0.hasPrefix("routing.broken-") })
        #expect(try Data(contentsOf: directory.appending(path: broken)) == future)
    }

    /// 版 1（ドメインごとの数）を、学ぶ前の数として引き継ぐ
    @Test func 以前の形式から引き継ぐ() throws {
        let f = Self.fixture()
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRouting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "routing.json")
        let at = Date().timeIntervalSince1970
        let v1 = """
        {"version":1,"enabled":true,"domains":{"github.com":{"\(f.tech.uuidString)":{"value":30,"at":\(at)}}},\
        "sources":{"com.tinyspeck.slackmacgap":{"\(f.tech.uuidString)":{"value":5,"at":\(at)}}}}
        """
        try Data(v1.utf8).write(to: file)
        let router = SpaceRouter(file: file)
        #expect(router.model.version == RoutingModel.currentVersion && router.model.counts.count == 2)
        let decision = decide(router, "https://github.com/a/b", state: f.state, current: f.hobby)
        #expect((decision.probabilities[f.tech] ?? 0) > 0.8)
    }

    @Test func 大きさに上限を置き_おかしな値は読むときに捨てる() {
        var model = RoutingModel()
        let now = start
        let space = UUID().uuidString
        for i in 0..<(RoutingModel.maxFeatures + 300) {
            model.counts[String(i)] = .init(c: [space: 1], at: now + Double(i))
        }
        model.counts["faded"] = .init(c: [space: 1], at: now - 30 * RoutingTuning.standard.halfLife)
        let pruned = model.pruned(now: now + Double(RoutingModel.maxFeatures + 300), tuning: .standard)
        #expect(pruned.counts.count == RoutingModel.maxFeatures)
        #expect(pruned.counts["faded"] == nil && pruned.counts["0"] == nil)
        #expect(pruned.counts[String(RoutingModel.maxFeatures + 299)] != nil)

        var bad = RoutingModel()
        bad.counts["a"] = .init(c: [space: .nan, "not-a-uuid": 1], at: now)
        bad.tau = .nan
        bad.experts["bayes"] = .nan
        let clean = bad.sanitized()
        #expect(clean.counts.isEmpty)
        #expect(clean.tau == RoutingTuning.standard.initialTau && clean.experts["bayes"] == 0)
    }

    /// FTRL を外す前の routing.json（`ftrl` の表と、専門家の重みの `ftrl`）も読め、学んだ数は残る。FTRL の分は捨てる
    @Test func FTRLのあった前の形式も読める() throws {
        let space = UUID().uuidString
        let json = """
        {"version":2,"enabled":true,"calendarEnabled":false,"salt":42,
         "counts":{"abc":{"c":{"\(space)":3},"at":1796083200}},
         "totals":{"\(space)":{"c":{"\(space)":3},"at":1796083200}},
         "ftrl":{"\(space)":{"7":{"z":1.5,"n":2}}},
         "experts":{"bayes":-0.2,"ftrl":-1.5,"rules":-0.1,"advisor":-0.7},
         "tau":0.9,"advisorKept":1,"advisorCorrected":0}
        """
        let model = try #require(SpaceRouter.decode(Data(json.utf8), now: Date()))
        #expect(model.salt == 42)
        #expect(model.counts["abc"]?.c[space] == 3)
        #expect(model.tau == 0.9)
        #expect(Set(model.experts.keys) == ["bayes", "rules", "advisor"])
        #expect(model.experts["bayes"] == -0.2)
        // 書き直したものに FTRL は残らない
        let written = String(decoding: try JSONEncoder.routing.encode(model), as: UTF8.self)
        #expect(!written.contains("ftrl"))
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

/// 組み立てた全体：外部リンクを開く道筋（AppSession）で、Space を選び、利用者のふだんの動きを訂正として学ぶ
@MainActor
final class ExternalLinkRoutingTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRoutingE2E-\(UUID().uuidString)")
    let service = TestKeychain.service("Vamos Passwords Routing ")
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

    /// その Space で、ページを `times` 回、40 秒ずつ見る
    func browse(_ session: AppSession, clock: TestClock, url: (Int) -> String, in space: UUID, times: Int) {
        let browser = session.browser
        browser.switchSpace(space)
        let tab = browser.openTab(url: URL(string: url(0))!, origin: .user, select: true)
        session.routing.stateChanged()
        for i in 0..<times {
            session.routing.pageCommitted(tab, url: URL(string: url(i))!)
            clock.date += 40
        }
        session.routing.pause()
        browser.closeTab(tab)
        session.routing.stateChanged()
    }

    func twoSpaces(_ session: AppSession) -> (hobby: UUID, tech: UUID, work: UUID) {
        let browser = session.browser
        let hobby = browser.state.spaces[0].id
        let work = browser.createProfile(name: "仕事")
        let tech = browser.createSpace(name: "技術", color: "#3478f6", profileID: work)
        return (hobby, tech, work)
    }

    @Test func よく使うSpaceで開き_移したら学び直す() async throws {
        let session = makeSession()
        let browser = session.browser
        let clock = TestClock()
        session.routing.now = { clock.date }
        session.routing.router.now = { clock.date }
        let (hobby, tech, _) = twoSpaces(session)
        browse(session, clock: clock, url: { "https://github.com/acme/repo\($0)" }, in: tech, times: 16)
        browser.switchSpace(hobby)

        let opened = await session.routing.open([URL(string: "https://github.com/acme/repo/pull/1")!], source: "com.tinyspeck.slackmacgap")
        let (tabID, decision) = try #require(opened.first)
        #expect(decision.routed && decision.spaceID == tech)
        #expect(browser.state.activeSpaceID == tech && browser.selectedTabID == tabID)
        // 振り分けて開いたこと自体は学ばない
        let before = session.routing.router.model
        session.routing.pageCommitted(tabID, url: URL(string: "https://github.com/acme/repo/pull/1")!)
        clock.date += 60
        session.routing.stateChanged()
        session.routing.pause()
        #expect(session.routing.router.model.counts == before.counts)

        // 利用者が趣味へ移した：訂正として学ぶ
        browser.move(tabID, to: .space(hobby))
        #expect(session.routing.routes[tabID] == nil)
        #expect(session.routing.router.model.counts != before.counts)

        // 保存して読み直しても残る
        session.saveEverything()
        let next = makeSession()
        #expect(!next.routing.router.model.counts.isEmpty)
    }

    @Test func すぐ閉じて別のSpaceで開き直したら訂正として学ぶ() async throws {
        let session = makeSession()
        let browser = session.browser
        let clock = TestClock()
        session.routing.now = { clock.date }
        session.routing.router.now = { clock.date }
        let (hobby, tech, _) = twoSpaces(session)
        browse(session, clock: clock, url: { "https://news.example/a\($0)" }, in: tech, times: 16)
        browser.switchSpace(hobby)
        let url = URL(string: "https://news.example/today")!
        let opened = await session.routing.open([url], source: nil, current: hobby)
        let routed = try #require(opened.first)
        #expect(routed.decision.spaceID == tech && routed.decision.routed)
        let before = session.routing.router.model.tau
        // すぐ閉じて、趣味で同じ URL を開き直した
        clock.date += 2
        browser.closeTab(routed.tabID)
        session.routing.stateChanged()
        browser.switchSpace(hobby)
        let again = browser.openTab(url: url, origin: .user, select: true)
        session.routing.pageCommitted(again, url: url)
        #expect(session.routing.routes.isEmpty)
        // 自信を持って間違えたので、しきい値が上がる
        #expect(session.routing.router.model.tau > before)
    }

    @Test func 短く見ただけのページは学ばない() {
        let session = makeSession()
        let browser = session.browser
        let clock = TestClock()
        session.routing.now = { clock.date }
        let (_, tech, _) = twoSpaces(session)
        browser.switchSpace(tech)
        let tab = browser.openTab(url: URL(string: "https://brief.example/")!, origin: .user, select: true)
        session.routing.stateChanged()
        session.routing.pageCommitted(tab, url: URL(string: "https://brief.example/a")!)
        clock.date += 4
        session.routing.pageCommitted(tab, url: URL(string: "https://brief.example/b")!)
        #expect(session.routing.router.model.counts.isEmpty)
        clock.date += 30
        session.routing.pause()
        #expect(!session.routing.router.model.counts.isEmpty)
    }

    @Test func 決めかねたらApple_Intelligenceに聞き_中身があるときだけ() async throws {
        final class FakeAdvisor: RoutingAdvisor {
            var calls: [RoutingAdvisorItem] = []
            var answer: Int?
            func pick(_ item: RoutingAdvisorItem, spaces: [RoutingAdvisorSpace]) async -> Int? {
                calls.append(item)
                return answer
            }
        }
        let session = makeSession()
        let browser = session.browser
        let (hobby, tech, _) = twoSpaces(session)
        let advisor = FakeAdvisor()
        advisor.answer = browser.state.spaces.firstIndex { $0.id == tech }
        session.routing.advisor = advisor
        // ほかのテストと並ぶと Cookie の読み出しが遅く、聞く時間が残らないので、ここでは上限を延ばす
        session.routing.cookieTimeout = .seconds(10)
        session.routing.decisionBudget = .seconds(20)
        let router = session.routing.router
        // YouTube は両方で使ってきた（サイトだけでは決めかねる）
        for (space, times) in [(tech, 3), (hobby, 2)] {
            for _ in 0..<times {
                router.learn(router.example(url: URL(string: "https://www.youtube.com/watch?v=x")!, state: browser.state), space: space, weight: 1)
            }
        }
        let probe = router.example(url: URL(string: "https://www.youtube.com/watch?v=0")!, content: .init(title: "WWDC Swift の新機能"), state: browser.state)
        #expect(router.isUncertain(router.decide(probe, url: URL(string: "https://www.youtube.com/watch?v=0")!, state: browser.state, current: hobby)))
        // 中身がない：聞かない
        _ = await session.routing.judge(URL(string: "https://www.youtube.com/watch?v=1")!, source: nil, origin: hobby)
        #expect(advisor.calls.isEmpty)
        // 中身がある：聞き、答えを手がかりに足す
        session.routing.contentSource = { _, _ in .init(title: "WWDC Swift の新機能", channel: "youtube:@appledeveloper", channelName: "Apple Developer") }
        let judged = await session.routing.judge(URL(string: "https://www.youtube.com/watch?v=2")!, source: nil, origin: hobby)
        #expect(advisor.calls.count == 1 && advisor.calls.first?.channel == "Apple Developer", "\(judged.decision)")
        #expect(judged.advisorPick == tech)
        #expect(judged.example.rules[.advisor] == [tech])
        // 遅い相手は待ち切らない
        final class SlowAdvisor: RoutingAdvisor {
            func pick(_ item: RoutingAdvisorItem, spaces: [RoutingAdvisorSpace]) async -> Int? {
                try? await Task.sleep(for: .seconds(30))
                return 0
            }
        }
        session.routing.advisor = SlowAdvisor()
        session.routing.decisionBudget = .milliseconds(500)
        session.routing.cookieTimeout = .milliseconds(100)
        let clock = ContinuousClock()
        let started = clock.now
        let slow = await session.routing.judge(URL(string: "https://www.youtube.com/watch?v=3")!, source: nil, origin: hobby)
        #expect(slow.advisorPick == nil)
        #expect(clock.now - started < .seconds(10))
    }

    @Test func ログインのCookieがあるプロファイルのSpaceで開く() async throws {
        let session = makeSession()
        let browser = session.browser
        let (hobby, tech, work) = twoSpaces(session)
        // ほかのテストと並ぶと Cookie の読み出しが遅いので、ここでは待つ上限を延ばす
        session.routing.cookieTimeout = .seconds(20)
        session.routing.decisionBudget = .seconds(20)
        let workStore = try #require(browser.state.profile(work)?.dataStoreID)
        _ = await session.runtime.cookies(profileID: work)
        let store = try #require(stores[workStore])
        await store.httpCookieStore.setCookie(HTTPCookie(properties: [.name: "session_token", .value: "x", .domain: ".intra.example", .path: "/", .secure: true])!)
        let evidence = await session.routing.gatherEvidence(for: URL(string: "https://app.intra.example/")!)
        #expect(evidence.cookieProfiles == [work])
        // パスワードも保存していれば、確かとみなして振り分ける
        session.runtime.passwords.store.save(profileID: work, origin: PasswordOrigin("https://app.intra.example")!, username: "a", password: "p")
        let opened = await session.routing.open([URL(string: "https://app.intra.example/doc")!], source: nil, current: hobby)
        #expect(opened.first?.decision.spaceID == tech)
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
        #expect(clock.now - started < .seconds(15))
    }

    @Test func プライベートのタブは学ばない() {
        let session = makeSession()
        let browser = session.browser
        let clock = TestClock()
        session.routing.now = { clock.date }
        _ = twoSpaces(session)
        let tab = browser.openTab(url: URL(string: "https://secret.example/")!, origin: .user, select: true)
        session.routing.isPrivateTab = { $0 == tab }
        session.routing.stateChanged()
        session.routing.pageCommitted(tab, url: URL(string: "https://secret.example/a")!)
        clock.date += 120
        session.routing.pause()
        #expect(session.routing.visits[tab] == nil)
        #expect(session.routing.router.model.counts.isEmpty)
    }
}

/// テストの時計（クロージャーから読み、テストから進める）
@MainActor
final class TestClock {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
}
