import Foundation

/// 外部リンクの振り分け（9.15）の学習器。軽く、決まった答えを返す（乱数を使わない）。
///
/// - L0 確かな手がかり：URL のアカウントの印（authuser=N、/u/N/、テナント・組織）と会議の予定のカレンダーのうち、
///   これまで 1 つの Space でだけ使われてきたもの。ピン留め・お気に入りと同じ URL。あればそれで決める
/// - L1 専門家：(a) 多項ナイーブベイズ（薄れる数と加算平滑。少ないデータに強い：Ng & Jordan 2002）、
///   (b) Space ごとのロジスティック回帰を FTRL-Proximal で（座標ごとの学習率と L1 で疎に：McMahan et al. 2013。
///   ハッシュの表は Space ごとに 2^14）、(c) ピン留め・お気に入り・保存したパスワード・ログインの Cookie からの事前の確率、
///   (d) 聞いたときだけ Apple Intelligence の答え
/// - まとめ方：専門家の重みを対数損失で更新する Hedge に、fixed-share（Herbster & Warmuth）を足す（使い方が変わっても追える）。
///   情報のない専門家は寝かせる（混ぜない）
/// - L2 振り分けない判断：確率がしきい値 τ 以上、今の Space との差が m 以上、手がかりの量が n 以上のときだけ振り分ける。
///   τ は誤りの率が α（1.5%）になるよう、オンラインで動かす（Adaptive Conformal Inference：Gibbs & Candès 2021）
/// - 保存するのは特徴のハッシュと数だけ（URL・題名を残さない）
nonisolated struct RoutingModel: Codable, Equatable, Sendable {
    static let currentVersion = 2

    /// Space ごとに決まる手がかり
    enum Rule: String, Codable, CaseIterable, Sendable {
        case pinned, favorite, credential, cookie, advisor

        /// 事前の確率の重み（ロジットの単位。2 つの Space なら 4.0 で約 98%）
        var prior: Double {
            switch self {
            case .pinned: 4.0
            case .favorite: 3.0
            case .credential: 2.0
            case .cookie: 1.5
            case .advisor: 0
            }
        }

        /// 手がかりの量（n の判定に足す）
        var support: Double {
            switch self {
            case .pinned, .favorite: 4
            case .credential, .cookie: 2
            case .advisor: 2
            }
        }
    }

    /// 専門家
    enum Expert: String, Codable, CaseIterable, Sendable {
        case bayes, ftrl, rules, advisor
    }

    /// 薄れる数（`at` の時点の値）
    struct Counts: Codable, Equatable, Sendable {
        var c: [String: Double]
        var at: Date
    }

    /// FTRL の座標（z と n）
    struct Coordinate: Codable, Equatable, Sendable {
        var z: Double
        var n: Double
    }

    var version = RoutingModel.currentVersion
    /// 設定の「外部リンクを合う Space で開く」
    var enabled = true
    /// 設定の「カレンダーの予定を手がかりにする」
    var calendarEnabled = false
    /// 特徴のハッシュの塩（インストールごと）
    var salt: UInt64 = .random(in: 1...UInt64.max)
    /// ナイーブベイズ：特徴のハッシュ → Space → 数
    var counts: [String: Counts] = [:]
    /// ナイーブベイズ：Space ごとの数の合計
    var totals: [String: Counts] = [:]
    /// FTRL：Space → バケツの番号 → 座標
    var ftrl: [String: [String: Coordinate]] = [:]
    /// Hedge：専門家ごとの重み（対数）
    var experts: [String: Double] = RoutingModel.initialExperts
    /// 振り分けるしきい値（オンラインで動く）
    var tau = RoutingTuning.standard.initialTau
    /// Apple Intelligence の答えが、そのまま使われた・直された数
    var advisorKept = 0.0
    var advisorCorrected = 0.0

    /// 始めは、少ないデータに強いナイーブベイズと事前の確率に寄せる
    static let initialExperts: [String: Double] = [
        Expert.bayes.rawValue: 0, Expert.ftrl.rawValue: -1.5, Expert.rules.rawValue: 0, Expert.advisor.rawValue: -0.7,
    ]

    func theta(_ rule: Rule) -> Double { rule.prior }
}

/// 学び方と、振り分けるかの判定の値（評価で決めた。RoutingEvaluationTests）
nonisolated struct RoutingTuning: Equatable, Sendable {
    /// ナイーブベイズ：平滑と、数の半減期
    var bayesAlpha = 0.5
    var halfLife: TimeInterval = 45 * 86_400
    /// FTRL-Proximal の値
    var ftrlAlpha = 0.3
    var ftrlBeta = 1.0
    var ftrlL1 = 0.3
    var ftrlL2 = 1.0
    var maxWeight = 8.0
    static let buckets = 1 << 14
    /// Hedge：学習率と fixed-share
    var hedgeRate = 0.4
    var share = 0.01
    var maxLoss = 4.0
    /// しきい値 τ：始めの値と範囲、動かす幅、目標の誤りの率
    var initialTau = 0.95
    var minTau = 0.6
    var maxTau = 0.995
    var tauRate = 0.05
    var targetError = 0.015
    /// 今の Space との確率の差、手がかりの量
    var minMargin = 0.5
    var minSupport = 3.0
    /// Apple Intelligence に聞く幅（τ の下このぶんまで）
    var advisorBand = 0.45
    /// Apple Intelligence の答えの確率（選んだ Space に）
    var advisorConfidence = 0.85
    /// ナイーブベイズを、使った特徴の数の何乗で割ってなだらかにするか
    var bayesTemper = 0.25
    /// ナイーブベイズの語彙の数の下限
    var minVocabulary = 1024
    /// L0：アカウントの印が確かとみなす数と割合
    var anchorMinCount = 2.0
    var anchorShare = 0.9
    /// 使う専門家。模擬の評価で FTRL を足しても NB＋規則＋Apple Intelligence を超えなかったので、
    /// 既定は単純なほうにする（FTRL は評価で比べるために残す。使わないときは学ばず、保存もしない）
    var experts: Set<RoutingModel.Expert> = [.bayes, .rules, .advisor]
    var useAnchors = true

    static let standard = RoutingTuning()
}

/// 1 つのリンク（またはページ）の、学ぶ・決めるための材料
nonisolated struct RoutingExample: Sendable {
    struct Item: Sendable {
        var hash: String
        var group: RoutingFeatures.Group
        var value: Double
        /// FTRL のバケツ
        var bucket: Int
    }

    var items: [Item]
    /// 比べる Space（そのときの全部）
    var spaces: [UUID]
    /// 手がかりごとの、それを満たす Space
    var rules: [RoutingModel.Rule: Set<UUID>]
    /// ピン留め・お気に入りと同じ URL がある Space（1 つに決まるときだけ）
    var exactSpace: UUID?

    init(features: [RoutingFeatures.Feature], salt: UInt64, spaces: [UUID], rules: [RoutingModel.Rule: Set<UUID>] = [:], exactSpace: UUID? = nil) {
        items = features.map { feature in
            let hash = RoutingFeatures.hash(feature, salt: salt)
            let bucket = Int(((UInt64(hash, radix: 16) ?? 0) >> 7) % UInt64(RoutingTuning.buckets))
            return Item(hash: hash, group: feature.group, value: feature.value, bucket: bucket)
        }
        // 同じ Space が 2 回あっても 1 つに（壊れた state.json から来ても、Space をキーにした辞書で止まらないように）
        var seen = Set<UUID>()
        self.spaces = spaces.filter { seen.insert($0).inserted }
        self.rules = rules.filter { !$0.value.isEmpty }
        self.exactSpace = exactSpace.flatMap { spaces.contains($0) ? $0 : nil }
    }
}

nonisolated extension RoutingModel {
    struct Evaluation: Equatable, Sendable {
        /// まとめた確率
        var probabilities: [UUID: Double]
        /// 専門家ごとの確率（寝ている専門家は入らない）
        var opinions: [Expert: [UUID: Double]]
        /// L0 で決まった Space
        var anchored: UUID?
        /// そのリンクに固有の手がかりの量
        var support: Double
        var best: UUID?
    }

    static func decay(_ elapsed: TimeInterval, halfLife: TimeInterval) -> Double {
        pow(0.5, max(0, elapsed) / halfLife)
    }

    static func softmax(_ scores: [UUID: Double]) -> [UUID: Double] {
        guard let top = scores.values.max(), top.isFinite else { return [:] }
        let exps = scores.mapValues { exp($0 - top) }
        let sum = exps.values.reduce(0, +)
        return exps.mapValues { $0 / sum }
    }

    // MARK: 専門家

    private func decayed(_ counts: Counts?, _ space: UUID, now: Date, tuning: RoutingTuning) -> Double {
        guard let counts, let value = counts.c[space.uuidString] else { return 0 }
        return value * Self.decay(now.timeIntervalSince(counts.at), halfLife: tuning.halfLife)
    }

    /// (a) ナイーブベイズ。数のある特徴が 1 つもなければ寝る。Space の事前の確率は使わない（よく使う Space へ寄せない）
    func bayes(_ example: RoutingExample, now: Date, tuning: RoutingTuning) -> [UUID: Double]? {
        // 語彙が小さいうちは、まだ使っていない Space の 1/V が大きすぎて、よく使った Space と並んでしまう。下限を置く
        let vocabulary = Double(max(counts.count, tuning.minVocabulary))
        var used = 0
        var scores = Dictionary(example.spaces.map { ($0, 0.0) }, uniquingKeysWith: { first, _ in first })
        let totalsBySpace = Dictionary(example.spaces.map { ($0, decayed(totals[$0.uuidString], $0, now: now, tuning: tuning)) }, uniquingKeysWith: { first, _ in first })
        for item in example.items {
            guard let entry = counts[item.hash] else { continue }
            let mass = example.spaces.reduce(0.0) { $0 + decayed(entry, $1, now: now, tuning: tuning) }
            guard mass > 0.05 else { continue }
            used += 1
            for space in example.spaces {
                let c = decayed(entry, space, now: now, tuning: tuning)
                let p = (c + tuning.bayesAlpha) / ((totalsBySpace[space] ?? 0) + tuning.bayesAlpha * vocabulary)
                scores[space, default: 0] += item.value * log(p)
            }
        }
        guard used > 0 else { return nil }
        // 特徴は互いに似ているので、そのままでは自信を持ちすぎる。使った数の 1/4 乗で割ってなだらかにする（評価で決めた）
        let temper = pow(Double(used), -tuning.bayesTemper)
        return Self.softmax(scores.mapValues { $0 * temper })
    }

    private func ftrlWeight(_ coordinate: Coordinate?, tuning: RoutingTuning) -> Double {
        guard let coordinate, abs(coordinate.z) > tuning.ftrlL1 else { return 0 }
        let sign: Double = coordinate.z < 0 ? -1 : 1
        let w = -(coordinate.z - sign * tuning.ftrlL1) / ((tuning.ftrlBeta + coordinate.n.squareRoot()) / tuning.ftrlAlpha + tuning.ftrlL2)
        return w.isFinite ? min(tuning.maxWeight, max(-tuning.maxWeight, w)) : 0
    }

    private func ftrlScores(_ example: RoutingExample, tuning: RoutingTuning) -> (scores: [UUID: Double], informative: Bool) {
        var informative = false
        var scores: [UUID: Double] = [:]
        for space in example.spaces {
            let table = ftrl[space.uuidString]
            var score = 0.0
            for item in example.items {
                let w = ftrlWeight(table?[String(item.bucket)], tuning: tuning)
                if w != 0 { informative = true }
                score += w * item.value
            }
            scores[space] = score
        }
        return (scores, informative)
    }

    /// (b) FTRL。重みがみな 0 なら寝る
    func ftrlOpinion(_ example: RoutingExample, tuning: RoutingTuning) -> [UUID: Double]? {
        let (scores, informative) = ftrlScores(example, tuning: tuning)
        return informative ? Self.softmax(scores) : nil
    }

    /// (c) 事前の確率。手がかりがなければ寝る
    func rulesOpinion(_ example: RoutingExample) -> [UUID: Double]? {
        let rules = example.rules.filter { $0.key != .advisor }
        guard !rules.isEmpty else { return nil }
        var scores = Dictionary(example.spaces.map { ($0, 0.0) }, uniquingKeysWith: { first, _ in first })
        for (rule, holders) in rules {
            for space in holders where scores[space] != nil { scores[space, default: 0] += theta(rule) }
        }
        return Self.softmax(scores)
    }

    /// (d) Apple Intelligence の答え。聞いていなければ寝る
    func advisorOpinion(_ example: RoutingExample, tuning: RoutingTuning) -> [UUID: Double]? {
        guard let pick = example.rules[.advisor]?.first, example.spaces.contains(pick), example.spaces.count > 1 else { return nil }
        let rest = (1 - tuning.advisorConfidence) / Double(example.spaces.count - 1)
        return Dictionary(example.spaces.map { ($0, $0 == pick ? tuning.advisorConfidence : rest) }, uniquingKeysWith: { first, _ in first })
    }

    func opinions(_ example: RoutingExample, now: Date, tuning: RoutingTuning) -> [Expert: [UUID: Double]] {
        var result: [Expert: [UUID: Double]] = [:]
        if tuning.experts.contains(.bayes), let p = bayes(example, now: now, tuning: tuning) { result[.bayes] = p }
        if tuning.experts.contains(.ftrl), let p = ftrlOpinion(example, tuning: tuning) { result[.ftrl] = p }
        if tuning.experts.contains(.rules), let p = rulesOpinion(example) { result[.rules] = p }
        if tuning.experts.contains(.advisor), let p = advisorOpinion(example, tuning: tuning) { result[.advisor] = p }
        return result
    }

    // MARK: L0

    /// アカウントの印・会議のカレンダーのうち、1 つの Space でだけ使われてきたもの
    func anchored(_ example: RoutingExample, now: Date, tuning: RoutingTuning) -> UUID? {
        if let exact = example.exactSpace { return exact }
        guard tuning.useAnchors else { return nil }
        var votes: [UUID: Double] = [:]
        for item in example.items where item.group == .account || item.group == .calendar {
            guard let entry = counts[item.hash] else { continue }
            let bySpace = example.spaces.map { ($0, decayed(entry, $0, now: now, tuning: tuning)) }
            let total = bySpace.reduce(0) { $0 + $1.1 }
            guard let top = bySpace.max(by: { $0.1 < $1.1 }), total >= tuning.anchorMinCount, top.1 / total >= tuning.anchorShare else { continue }
            votes[top.0, default: 0] += top.1
        }
        // 印どうしが食い違うなら決めない
        return votes.count == 1 ? votes.keys.first : nil
    }

    // MARK: まとめる

    func evaluate(_ example: RoutingExample, now: Date, tuning: RoutingTuning) -> Evaluation {
        let opinions = opinions(example, now: now, tuning: tuning)
        var probabilities = Dictionary(example.spaces.map { ($0, 0.0) }, uniquingKeysWith: { first, _ in first })
        if opinions.isEmpty || example.spaces.isEmpty {
            let uniform = example.spaces.isEmpty ? 0 : 1 / Double(example.spaces.count)
            probabilities = probabilities.mapValues { _ in uniform }
        } else {
            let top = opinions.keys.map { experts[$0.rawValue] ?? 0 }.max() ?? 0
            var weightSum = 0.0
            for (expert, p) in opinions {
                let w = exp((experts[expert.rawValue] ?? 0) - top)
                weightSum += w
                for space in example.spaces { probabilities[space, default: 0] += w * (p[space] ?? 0) }
            }
            probabilities = probabilities.mapValues { $0 / weightSum }
        }
        var support = 0.0
        for item in example.items where item.group.isSpecific {
            guard let entry = counts[item.hash] else { continue }
            let mass = example.spaces.reduce(0.0) { $0 + decayed(entry, $1, now: now, tuning: tuning) }
            support += min(3, mass) * min(1, item.value * 2)
        }
        for rule in example.rules.keys { support += rule.support }
        let order = Dictionary(example.spaces.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let best = probabilities.max { a, b in a.value != b.value ? a.value < b.value : (order[a.key] ?? 0) > (order[b.key] ?? 0) }?.key
        return Evaluation(probabilities: probabilities, opinions: opinions, anchored: anchored(example, now: now, tuning: tuning),
                          support: support, best: best)
    }

    /// 振り分けるか（L0 か L2）。振り分けるなら、その Space
    func route(_ evaluation: Evaluation, current: UUID, tuning: RoutingTuning) -> UUID? {
        if let anchored = evaluation.anchored { return anchored == current ? nil : anchored }
        guard let best = evaluation.best, best != current else { return nil }
        let pBest = evaluation.probabilities[best] ?? 0
        let pCurrent = evaluation.probabilities[current] ?? 0
        guard pBest >= tau, pBest - pCurrent >= tuning.minMargin, evaluation.support >= tuning.minSupport else { return nil }
        return best
    }

    /// Apple Intelligence に聞く価値があるか：L0 がなく、振り分けるには足りないが、いちばんの確率が τ の少し下より上
    /// （確率は高いが手がかりの量や差が足りないときも含む。今の Space で確かなら聞かない）
    func isUncertain(_ evaluation: Evaluation, current: UUID, tuning: RoutingTuning) -> Bool {
        guard evaluation.anchored == nil, route(evaluation, current: current, tuning: tuning) == nil,
              let best = evaluation.best else { return false }
        let pBest = evaluation.probabilities[best] ?? 0
        if best == current, pBest >= tau, evaluation.support >= tuning.minSupport { return false }
        return pBest >= tau - tuning.advisorBand
    }

    // MARK: 学ぶ

    /// 1 歩学ぶ：`label` の Space で使った（重み `weight`）。専門家の重み、ナイーブベイズの数、FTRL を更新する
    mutating func train(_ example: RoutingExample, label: UUID, weight: Double, now: Date, tuning: RoutingTuning) {
        guard weight > 0, weight.isFinite, example.spaces.count >= 2, example.spaces.contains(label) else { return }
        // Hedge：起きていた専門家を、正解の確率の対数損失で更新し、fixed-share で少し均す
        let opinions = opinions(example, now: now, tuning: tuning)
        if !opinions.isEmpty {
            for (expert, p) in opinions {
                let loss = min(tuning.maxLoss, -log(max(1e-9, p[label] ?? 0)))
                experts[expert.rawValue] = (experts[expert.rawValue] ?? 0) - tuning.hedgeRate * min(1, weight) * loss
            }
            let all = Expert.allCases.map(\.rawValue)
            let top = all.map { experts[$0] ?? 0 }.max() ?? 0
            let linear = Dictionary(uniqueKeysWithValues: all.map { ($0, exp((experts[$0] ?? 0) - top)) })
            let mean = linear.values.reduce(0, +) / Double(all.count)
            for key in all {
                let mixed = (1 - tuning.share) * (linear[key] ?? 0) + tuning.share * mean
                experts[key] = log(max(1e-12, mixed))
            }
        }
        // ナイーブベイズ：薄れた分を今の時点にしてから足す
        for item in example.items {
            var entry = counts[item.hash] ?? Counts(c: [:], at: now)
            Self.age(&entry, now: now, tuning: tuning)
            entry.c[label.uuidString, default: 0] += weight * item.value
            counts[item.hash] = entry
        }
        var total = totals[label.uuidString] ?? Counts(c: [:], at: now)
        Self.age(&total, now: now, tuning: tuning)
        total.c[label.uuidString, default: 0] += weight * example.items.reduce(0) { $0 + $1.value }
        totals[label.uuidString] = total
        // FTRL-Proximal（softmax の勾配）
        guard tuning.experts.contains(.ftrl) else { return }
        let (scores, _) = ftrlScores(example, tuning: tuning)
        let p = Self.softmax(scores)
        for space in example.spaces {
            let gradientBase = weight * ((p[space] ?? 0) - (space == label ? 1 : 0))
            guard abs(gradientBase) > 1e-9 else { continue }
            var table = ftrl[space.uuidString] ?? [:]
            for item in example.items {
                let key = String(item.bucket)
                var coordinate = table[key] ?? Coordinate(z: 0, n: 0)
                let g = gradientBase * item.value
                let w = ftrlWeight(coordinate, tuning: tuning)
                let sigma = ((coordinate.n + g * g).squareRoot() - coordinate.n.squareRoot()) / tuning.ftrlAlpha
                coordinate.z += g - sigma * w
                coordinate.n += g * g
                if coordinate.z.isFinite, coordinate.n.isFinite { table[key] = coordinate }
            }
            ftrl[space.uuidString] = table
        }
    }

    private static func age(_ counts: inout Counts, now: Date, tuning: RoutingTuning) {
        guard counts.at < now else { return }
        let factor = decay(now.timeIntervalSince(counts.at), halfLife: tuning.halfLife)
        counts.c = counts.c.mapValues { $0 * factor }
        counts.at = now
    }

    /// L2：しきい値 τ を動かす（ACI）。振り分けた・振り分けていたはずのときに、間違っていたか（`wrong`）で
    mutating func calibrate(wrong: Bool, tuning: RoutingTuning) {
        let error = wrong ? 1.0 : 0.0
        tau = min(tuning.maxTau, max(tuning.minTau, tau + tuning.tauRate * (error - tuning.targetError)))
    }

    // MARK: 片付け

    static let maxFeatures = 8_000
    static let negligible = 0.02

    /// 今はない Space の数と重みを捨てる
    mutating func forgetSpaces(except existing: Set<UUID>) -> Bool {
        let keep = Set(existing.map(\.uuidString))
        var changed = false
        for (hash, entry) in counts {
            let filtered = entry.c.filter { keep.contains($0.key) }
            guard filtered.count != entry.c.count else { continue }
            changed = true
            counts[hash] = filtered.isEmpty ? nil : Counts(c: filtered, at: entry.at)
        }
        let keptTotals = totals.filter { keep.contains($0.key) }
        let keptFTRL = ftrl.filter { keep.contains($0.key) }
        if keptTotals.count != totals.count || keptFTRL.count != ftrl.count { changed = true }
        totals = keptTotals
        ftrl = keptFTRL
        return changed
    }

    /// 大きさを抑える：薄れきった数を捨て、特徴の数に上限を置く（古いものから）。FTRL の 0 の座標を捨てる
    func pruned(now: Date, tuning: RoutingTuning) -> RoutingModel {
        var model = self
        var kept: [String: Counts] = [:]
        for (hash, entry) in counts {
            let factor = Self.decay(now.timeIntervalSince(entry.at), halfLife: tuning.halfLife)
            let c = entry.c.filter { $0.value * factor >= Self.negligible }
            if !c.isEmpty { kept[hash] = Counts(c: c, at: entry.at) }
        }
        if kept.count > Self.maxFeatures {
            let newest = kept.sorted { $0.value.at > $1.value.at }.prefix(Self.maxFeatures)
            kept = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
        model.counts = kept
        model.ftrl = ftrl.mapValues { table in table.filter { abs($0.value.z) > 1e-6 } }.filter { !$0.value.isEmpty }
        return model
    }

    /// 読んだ値を正す（数でない値、Space の ID でないキー、範囲の外の値）
    func sanitized(tuning: RoutingTuning = .standard) -> RoutingModel {
        var model = self
        func clean(_ entry: Counts) -> Counts? {
            let c = entry.c.filter { UUID(uuidString: $0.key) != nil && $0.value.isFinite && $0.value >= 0 && $0.value < 1e9 }
            guard !c.isEmpty, entry.at.timeIntervalSinceReferenceDate.isFinite else { return nil }
            return Counts(c: c, at: entry.at)
        }
        model.counts = counts.compactMapValues(clean)
        model.totals = totals.filter { UUID(uuidString: $0.key) != nil }.compactMapValues(clean)
        model.ftrl = ftrl.filter { UUID(uuidString: $0.key) != nil }.mapValues { table in
            table.filter { key, value in
                Int(key).map { (0..<RoutingTuning.buckets).contains($0) } == true && value.z.isFinite && value.n.isFinite && value.n >= 0
            }
        }
        var experts: [String: Double] = [:]
        for expert in Expert.allCases {
            let value = self.experts[expert.rawValue] ?? Self.initialExperts[expert.rawValue] ?? 0
            experts[expert.rawValue] = value.isFinite ? max(-50, min(0, value)) : 0
        }
        model.experts = experts
        model.tau = tau.isFinite ? min(tuning.maxTau, max(tuning.minTau, tau)) : tuning.initialTau
        if !advisorKept.isFinite || advisorKept < 0 { model.advisorKept = 0 }
        if !advisorCorrected.isFinite || advisorCorrected < 0 { model.advisorCorrected = 0 }
        model.version = Self.currentVersion
        return model
    }
}

// MARK: - 以前の形式（版 1：ドメインと送り元ごとの数）

nonisolated struct RoutingLegacyV1: Codable, Sendable {
    struct Affinity: Codable, Sendable {
        var value: Double
        var at: Date
    }

    var version: Int?
    var enabled: Bool
    var domains: [String: [String: Affinity]]
    var sources: [String: [String: Affinity]]

    /// 数を、ナイーブベイズの数に直す（訂正で負になったものは捨てる）
    func migrated(now: Date) -> RoutingModel {
        var model = RoutingModel()
        model.enabled = enabled
        func convert(_ table: [String: [String: Affinity]], group: RoutingFeatures.Group) {
            for (key, spaces) in table {
                var c: [String: Double] = [:]
                for (space, affinity) in spaces where UUID(uuidString: space) != nil && affinity.value.isFinite {
                    let value = affinity.value * pow(0.5, max(0, now.timeIntervalSince(affinity.at)) / (30 * 86_400))
                    guard value >= 0.05 else { continue }
                    c[space] = value
                    var total = model.totals[space] ?? RoutingModel.Counts(c: [:], at: now)
                    total.c[space, default: 0] += value
                    model.totals[space] = total
                }
                guard !c.isEmpty else { continue }
                let hash = RoutingFeatures.hash(RoutingFeatures.Feature(group: group, key: key, value: 1), salt: model.salt)
                model.counts[hash] = RoutingModel.Counts(c: c, at: now)
            }
        }
        convert(domains, group: .domain)
        convert(sources, group: .source)
        return model
    }
}
