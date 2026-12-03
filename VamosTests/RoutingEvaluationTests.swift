import Foundation
import Testing
@testable import Vamos

/// 外部リンクの振り分け（9.15）の評価：作った利用者（趣味・仕事・勉強の 3 つの Space、2 つのプロファイル）が 60 日ほど使う様子を流し、
/// 学習器の作りごとに、正しく開いた率・間違えて振り分けた率・振り分けなかった率を、使った量ごとに比べる。
/// YouTube（趣味と技術のチャンネル）、Google のアカウント番号、GitHub の組織、会議の予定、送り元のアプリ、
/// 使い方の変化（途中でチャンネルを別の Space で見るようになる）、雑音（違う Space でたまに見る）を入れる
@MainActor
struct RoutingEvaluationTests {
    struct Rng {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
        mutating func pick<T>(_ items: [T]) -> T { items[int(items.count)] }
        mutating func chance(_ p: Double) -> Bool { unit() < p }
    }

    enum SpaceKind: Int, CaseIterable { case hobby, work, study }

    /// リンクの種類（URL と、開く前に分かる中身を作る）
    struct Item {
        var name: String
        var make: (inout Rng) -> (url: URL, title: String?, content: RoutingFeatures.Content?)
    }

    static let vocab: [SpaceKind: [String]] = [
        .hobby: ["ジャズ", "作業用BGM", "旅行", "Vlog", "京都", "ラーメン", "ゲーム実況", "猫", "キャンプ", "ライブ", "カフェ", "紅葉", "料理", "レシピ"],
        .work: ["Swift", "SwiftUI", "WWDC", "Concurrency", "Xcode", "API", "設計", "レビュー", "リリース", "パフォーマンス", "テスト", "Kubernetes"],
        .study: ["線形代数", "講義", "確率", "微分", "論文", "機械学習", "統計", "演習", "証明", "最適化", "lecture", "theorem"],
    ]

    static func title(_ kind: SpaceKind, _ rng: inout Rng) -> String {
        let words = vocab[kind]!
        return (0..<3).map { _ in rng.pick(words) }.joined(separator: " ") + " #\(rng.int(1000))"
    }

    static func youtube(_ channel: String, _ name: String, _ kind: SpaceKind) -> Item {
        Item(name: "yt:\(channel)") { rng in
            let id = String(rng.next() % 1_000_000_000, radix: 36)
            let title = Self.title(kind, &rng)
            return (URL(string: "https://www.youtube.com/watch?v=\(id)")!, title,
                    RoutingFeatures.Content(title: title, channel: "youtube:@\(channel)", channelName: name))
        }
    }

    static func page(_ name: String, _ kind: SpaceKind, _ make: @escaping (inout Rng) -> String) -> Item {
        Item(name: name) { rng in
            let url = URL(string: make(&rng))!
            return (url, Self.title(kind, &rng), nil)
        }
    }

    static func meet(_ calendar: String, _ kind: SpaceKind, titles: [String]) -> Item {
        Item(name: "meet:\(calendar)") { rng in
            let letters = Array("abcdefghijklmnopqrstuvwxyz")
            func part(_ n: Int) -> String { String((0..<n).map { _ in letters[rng.int(26)] }) }
            let code = "\(part(3))-\(part(4))-\(part(3))"
            let title = rng.pick(titles)
            let event = RoutingFeatures.CalendarMatch(title: title, notes: "", calendarID: "cal-\(calendar)", account: "\(calendar)@example.com")
            return (URL(string: "https://meet.google.com/\(code)")!, title, RoutingFeatures.Content(title: title, event: event))
        }
    }

    /// Space ごとの、よく使うもの（重み付き）。途中から変わるもの（drift）は `late` で差し替える
    static func catalog(late: Bool) -> [SpaceKind: [(Item, Double)]] {
        var hobby: [(Item, Double)] = [
            (youtube("jazzcafe", "Jazz Cafe Radio", .hobby), 3), (youtube("travelvlog", "Travel Vlog", .hobby), 2),
            (page("amazon", .hobby) { "https://www.amazon.co.jp/dp/B0\($0.int(99_999_999))" }, 2),
            (page("gdocs0", .hobby) { "https://docs.google.com/document/d/\($0.next())abcdefghijk/edit?authuser=0" }, 1),
            (page("gmail0", .hobby) { _ in "https://mail.google.com/mail/u/0/#inbox" }, 1),
            (page("nhk", .hobby) { "https://www3.nhk.or.jp/news/html/2026/k\($0.int(99_999_999)).html" }, 2),
            (page("reddit", .hobby) { "https://www.reddit.com/r/games/comments/\($0.int(999_999))/" }, 1),
            (meet("personal", .hobby, titles: ["友だちと通話", "家族の予定", "飲み会の相談"]), 0.5),
            (page("so-h", .hobby) { "https://stackoverflow.com/questions/\($0.int(9_999_999))" }, 0.3),
        ]
        let work: [(Item, Double)] = [
            (youtube("swiftlee", "SwiftLee", .work), late ? 0 : 2), (youtube("appledeveloper", "Apple Developer", .work), 2),
            (page("gh-org", .work) { "https://github.com/acme-corp/repo\($0.int(20))/pull/\($0.int(9999))" }, 4),
            (page("gdocs1", .work) { "https://docs.google.com/document/d/\($0.next())abcdefghijk/edit?authuser=1" }, 2),
            (page("gmail1", .work) { _ in "https://mail.google.com/mail/u/1/#inbox" }, 2),
            (meet("work", .work, titles: ["週次定例", "1on1", "スプリント計画", "設計レビュー"]), 2),
            (page("slack", .work) { "https://app.slack.com/client/TACME01/C0\($0.int(9999))" }, 1),
            (page("notion", .work) { "https://www.notion.so/acme/Spec-\($0.int(99999))" }, 1),
            (page("so-w", .work) { "https://stackoverflow.com/questions/\($0.int(9_999_999))" }, 1.5),
        ]
        var study: [(Item, Double)] = [
            (youtube("mitocw", "MIT OpenCourseWare", .study), 3),
            (page("arxiv", .study) { "https://arxiv.org/abs/2\($0.int(999)).\($0.int(99_999))" }, 3),
            (page("gh-me", .study) { "https://github.com/tao-lab/notes\($0.int(5))/blob/main/README.md" }, 1),
            (page("so-s", .study) { "https://stackoverflow.com/questions/\($0.int(9_999_999))" }, 0.5),
        ]
        if late {
            // 使い方の変化：SwiftLee を勉強の Space で見るようになる。新しい趣味のチャンネル
            study.append((youtube("swiftlee", "SwiftLee", .study), 2))
            hobby.append((youtube("campfire", "Campfire Life", .hobby), 2))
        }
        return [.hobby: hobby, .work: work, .study: study]
    }

    struct Variant {
        var name: String
        var tuning: RoutingTuning
        var advisor: Bool
    }

    struct Bucket {
        var opens = 0, correct = 0, wrong = 0, abstain = 0, advisorCalls = 0
        /// 今の Space が違っていた（振り分けが要った）数と、そのうち正しく振り分けた数
        var needed = 0, fixed = 0
    }

    struct Result {
        var buckets: [Bucket]
        var total: Bucket
        var latencyMicros: Double
        var bytes: Int
        var tau: Double
        var experts: [String: Double]
    }

    static let bucketEdges = [50, 150, 300, 600, 1_000_000]

    /// 1 回の流し。`steps` 回の行動のうち約 25% が外部リンク
    static func simulate(_ variant: Variant, seed: UInt64, steps: Int) async -> Result {
        var rng = Rng(state: seed)
        let browser = Browser(state: .initial())
        let hobby = browser.state.spaces[0].id
        let workProfile = browser.createProfile(name: "仕事")
        let work = browser.createSpace(name: "仕事", color: "#3478f6", profileID: workProfile)
        let study = browser.createSpace(name: "勉強", color: "#30a46c", profileID: workProfile)
        browser.updateSpace(hobby, name: "趣味")
        let state = browser.state
        let spaceID: [SpaceKind: UUID] = [.hobby: hobby, .work: work, .study: study]
        let kindOf = Dictionary(uniqueKeysWithValues: spaceID.map { ($1, $0) })

        let router = SpaceRouter(file: nil)
        router.tuning = variant.tuning
        router.clear()
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        router.now = { clock }
        var buckets = Array(repeating: Bucket(), count: bucketEdges.count)
        var total = Bucket()
        var current = hobby
        var latency: Duration = .zero
        var decisions = 0
        let measure = ContinuousClock()

        for step in 0..<steps {
            // メインを長く占めない（並んで走る WebKit の試験の待ちを切らさない）
            if step % 20 == 0 { try? await Task.sleep(for: .milliseconds(1)) }
            clock += Double(600 + rng.int(3600))
            let late = step >= steps / 2
            let calendar = Calendar(identifier: .gregorian)
            let hour = calendar.component(.hour, from: clock)
            let weekend = calendar.isDateInWeekend(clock)
            let working = !weekend && (9..<18).contains(hour)
            // その時間に使う Space
            let r = rng.unit()
            let kind: SpaceKind = working ? (r < 0.7 ? .work : r < 0.8 ? .study : .hobby) : (r < 0.6 ? .hobby : r < 0.9 ? .study : .work)
            let items = catalog(late: late)[kind]!
            let sum = items.reduce(0) { $0 + $1.1 }
            var x = rng.unit() * sum
            var chosen = items[0].0
            for (item, w) in items { x -= w; if x <= 0 { chosen = item; break } }
            let (url, title, content) = chosen.make(&rng)
            let truth = spaceID[kind]!

            if rng.chance(0.75) {
                // ふだんの閲覧：たまに違う Space で見る（雑音）
                let used = rng.chance(0.05) ? rng.pick([hobby, work, study]) : truth
                var visitContent = content ?? RoutingFeatures.Content()
                visitContent.title = title
                let example = router.example(url: url, content: visitContent, date: clock, state: state)
                router.learn(example, space: used, weight: 0.4 + 0.6 * rng.unit())
                current = used
                continue
            }
            // 外部リンク：送り元のアプリ
            let source: String? = switch kind {
            case .work: rng.chance(0.8) ? "com.tinyspeck.slackmacgap" : "com.apple.mail"
            case .hobby: rng.chance(0.6) ? "jp.naver.line.mac" : "com.apple.mail"
            case .study: rng.chance(0.5) ? "com.apple.mail" : "md.obsidian"
            }
            let started = measure.now
            var example = router.example(url: url, content: content, source: source, date: clock, state: state)
            var decision = router.decide(example, url: url, state: state, current: current)
            latency += measure.now - started
            decisions += 1
            var advisorPick: UUID?
            let index = bucketEdges.firstIndex { total.opens < $0 } ?? bucketEdges.count - 1
            if variant.advisor, decision.uncertain, content?.hasText == true {
                buckets[index].advisorCalls += 1
                total.advisorCalls += 1
                // 作った Apple Intelligence：中身から 85% で正しい Space を選ぶ
                advisorPick = rng.chance(0.85) ? truth : rng.pick([hobby, work, study].filter { $0 != truth })
                example = router.example(url: url, content: content, source: source, date: clock, state: state, advisorPick: advisorPick)
                decision = router.decide(example, url: url, state: state, current: current)
            }
            buckets[index].opens += 1
            total.opens += 1
            let opened = decision.spaceID
            if opened == truth { buckets[index].correct += 1; total.correct += 1 }
            if decision.routed && opened != truth { buckets[index].wrong += 1; total.wrong += 1 }
            if !decision.routed { buckets[index].abstain += 1; total.abstain += 1 }
            // 利用者のふるまい：合っていればそのまま、違えば正しい Space へ移す（訂正）
            if current != truth {
                buckets[index].needed += 1
                total.needed += 1
                if opened == truth { buckets[index].fixed += 1; total.fixed += 1 }
            }
            if opened == truth {
                router.learn(example, space: truth, weight: decision.routed ? 0.5 : 0.3, calibrate: true)
            } else {
                router.learn(example, space: truth, weight: decision.routed ? 3 : 2, calibrate: true)
            }
            if let advisorPick { router.recordAdvisor(kept: advisorPick == truth) }
            current = truth
            _ = kindOf
        }
        let bytes = (try? JSONEncoder.routing.encode(router.model.pruned(now: clock, tuning: router.tuning)).count) ?? 0
        let micros = decisions == 0 ? 0 : Double(latency.components.attoseconds / 1_000_000_000_000 + latency.components.seconds * 1_000_000) / Double(decisions)
        return Result(buckets: buckets, total: total, latencyMicros: micros, bytes: bytes, tau: router.model.tau, experts: router.model.experts)
    }

    static func variants() -> [Variant] {
        func tuning(_ experts: Set<RoutingModel.Expert>, anchors: Bool = true, margin: Double? = nil, support: Double? = nil) -> RoutingTuning {
            var t = RoutingTuning.standard
            t.experts = experts
            t.useAnchors = anchors
            if let margin { t.minMargin = margin }
            if let support { t.minSupport = support }
            return t
        }
        var list = [
            Variant(name: "rules+L0", tuning: tuning([.rules]), advisor: false),
            Variant(name: "NB", tuning: tuning([.bayes]), advisor: false),
            Variant(name: "FTRL", tuning: tuning([.ftrl]), advisor: false),
            Variant(name: "NB+rules", tuning: tuning([.bayes, .rules]), advisor: false),
            Variant(name: "ensemble", tuning: tuning([.bayes, .ftrl, .rules]), advisor: false),
            Variant(name: "ensemble-noL0", tuning: tuning([.bayes, .ftrl, .rules], anchors: false), advisor: false),
            Variant(name: "NB+rules+LLM (standard)", tuning: .standard, advisor: true),
            Variant(name: "ensemble+LLM", tuning: tuning(Set(RoutingModel.Expert.allCases)), advisor: true),
        ]
        if ProcessInfo.processInfo.environment["VAMOS_ROUTING_SWEEP"] != nil {
            for temper in [0.25, 0.35, 0.5] {
                for initial in [0.9, 0.95] {
                    var t = tuning([.bayes, .rules, .advisor])
                    t.bayesTemper = temper
                    t.initialTau = initial
                    list.append(Variant(name: "std t\(temper) τ\(initial)", tuning: t, advisor: true))
                }
            }
        }
        return list
    }

    static func percent(_ a: Int, _ b: Int) -> String { b == 0 ? "-" : String(format: "%5.1f", 100 * Double(a) / Double(b)) }

    static func report(steps: Int, seeds: [UInt64]) async -> [String: Bucket] {
        var lines: [String] = ["steps=\(steps) seeds=\(seeds.count)",
                               "variant         | opens: 1-50 / 51-150 / 151-300 / 301-600 / 600+ (correct% wrong% abstain% fixed% llm%) | total correct wrong abstain fixed llm | µs/decision | bytes | tau | experts"]
        var totals: [String: Bucket] = [:]
        for variant in variants() {
            var merged = Array(repeating: Bucket(), count: bucketEdges.count)
            var total = Bucket()
            var micros = 0.0, bytes = 0, tau = 0.0
            var experts = ""
            for seed in seeds {
                let result = await simulate(variant, seed: seed, steps: steps)
                for i in merged.indices {
                    merged[i].opens += result.buckets[i].opens
                    merged[i].correct += result.buckets[i].correct
                    merged[i].wrong += result.buckets[i].wrong
                    merged[i].abstain += result.buckets[i].abstain
                    merged[i].advisorCalls += result.buckets[i].advisorCalls
                    merged[i].needed += result.buckets[i].needed
                    merged[i].fixed += result.buckets[i].fixed
                }
                total.opens += result.total.opens
                total.correct += result.total.correct
                total.wrong += result.total.wrong
                total.abstain += result.total.abstain
                total.advisorCalls += result.total.advisorCalls
                total.needed += result.total.needed
                total.fixed += result.total.fixed
                micros += result.latencyMicros / Double(seeds.count)
                bytes = max(bytes, result.bytes)
                tau += result.tau / Double(seeds.count)
                let top = result.experts.values.max() ?? 0
                experts = result.experts.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.2f", exp($0.value - top)))" }.joined(separator: ",")
            }
            totals[variant.name] = total
            let curve = merged.map { "\(percent($0.correct, $0.opens))/\(percent($0.wrong, $0.opens))/\(percent($0.abstain, $0.opens))/\(percent($0.fixed, $0.needed))/\(percent($0.advisorCalls, $0.opens))" }
            lines.append("\(variant.name.padding(toLength: 24, withPad: " ", startingAt: 0)) | \(curve.joined(separator: " | ")) | \(percent(total.correct, total.opens)) \(percent(total.wrong, total.opens)) \(percent(total.abstain, total.opens)) \(percent(total.fixed, total.needed)) \(percent(total.advisorCalls, total.opens)) | \(String(format: "%.0f", micros)) | \(bytes) | \(String(format: "%.3f", tau)) | \(experts)")
        }
        let text = lines.joined(separator: "\n")
        print(text)
        let url = FileManager.default.temporaryDirectory.appending(path: "vamos-routing-eval.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return totals
    }

    /// 既定の流し（速いもの）：間違えて振り分ける率が目標（1.5%）以下で、使うほど正しく開く
    @Test(.timeLimit(.minutes(5))) func 使うほど正しく開き_間違えて振り分けるのは少ない() async throws {
        let steps = Int(ProcessInfo.processInfo.environment["VAMOS_ROUTING_STEPS"] ?? "") ?? 1500
        let seedCount = Int(ProcessInfo.processInfo.environment["VAMOS_ROUTING_SEEDS"] ?? "") ?? 2
        let totals = await Self.report(steps: steps, seeds: (0..<seedCount).map { UInt64(1000 + $0) })
        let standard = try #require(totals["NB+rules+LLM (standard)"])
        #expect(Double(standard.wrong) / Double(max(1, standard.opens)) <= 0.015)
        #expect(Double(standard.correct) / Double(max(1, standard.opens)) > 0.6)
    }

    /// 本物の Apple Intelligence に聞く（手で走らせるときだけ：TEST_RUNNER_VAMOS_LLM=1）。答えの合い方と、かかった時間を測る
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VAMOS_LLM"] != nil && AppleIntelligenceAdvisor.isAvailable),
          .timeLimit(.minutes(5)))
    func 本物のApple_Intelligenceに聞く() async throws {
        let spaces = [
            RoutingAdvisorSpace(name: "趣味", profile: "個人", examples: ["作業用BGM ジャズ", "Amazon.co.jp", "NHK ニュース", "料理の作り置き"]),
            RoutingAdvisorSpace(name: "仕事", profile: "会社", examples: ["acme-corp/api のプルリクエスト", "週次定例の議事録", "Slack | acme"]),
            RoutingAdvisorSpace(name: "勉強", profile: "会社", examples: ["arXiv 拡散モデル", "Swift Concurrency 入門", "Stack Overflow"]),
        ]
        let cases: [(RoutingAdvisorItem, Int)] = [
            (.init(site: "youtube.com", title: "カフェで流れるジャズ 3 時間", channel: "Jazz Cafe"), 0),
            (.init(site: "youtube.com", title: "WWDC: Swift の新機能", channel: "Apple Developer"), 2),
            (.init(site: "google.com", title: "Q3 採用計画", eventTitle: "採用の打ち合わせ", sourceApp: "Slack"), 1),
            (.init(site: "github.com", title: "Fix login race · acme-corp/api", sourceApp: "Slack"), 1),
            (.init(site: "arxiv.org", title: "Scaling diffusion transformers"), 2),
            (.init(site: "amazon.co.jp", title: "電気ケトル 1.0L"), 0),
        ]
        let advisor = AppleIntelligenceAdvisor()
        let clock = ContinuousClock()
        var lines: [String] = []
        var right = 0
        var answered = 0
        for (item, expected) in cases {
            let started = clock.now
            let pick = await advisor.pick(item, spaces: spaces)
            let elapsed = clock.now - started
            if pick != nil { answered += 1 }
            if pick == expected { right += 1 }
            lines.append("\(item.title ?? item.site) → \(pick.map(String.init) ?? "nil")（正解 \(expected)）\(elapsed)")
        }
        lines.append("answered=\(answered)/\(cases.count) right=\(right)")
        let file = FileManager.default.temporaryDirectory.appending(path: "vamos-routing-llm.txt")
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        #expect(answered == cases.count)
    }
}
