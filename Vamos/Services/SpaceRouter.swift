import Foundation
import os

/// 外部リンクを開く Space の振り分け（9.15）。
/// ほかのアプリから開いたリンクを、そのリンクを使っている Space（＝そのアカウントでログインしているプロファイル）で開く。
/// 何も言わずに振り分けるので、はっきりしないときは Arc と同じく今の Space で開く（間違えて振り分けるより、振り分けないほうを選ぶ）。
/// - 学ぶのは `RoutingModel`（URL・題名・チャンネル・予定・送り元・時間帯の特徴と、ピン留め・ログインなどの手がかり）
/// - 覚えるのは特徴のハッシュと数だけ。URL・題名は残さない
@MainActor
final class SpaceRouter {
    /// 判定の材料のうち、その場で集めるもの（プロファイルごと）
    struct Evidence: Equatable, Sendable {
        /// パスワードかパスキーを保存しているプロファイル
        var credentialProfiles: Set<UUID> = []
        /// ログインらしい Cookie のあるプロファイル
        var cookieProfiles: Set<UUID> = []
    }

    struct Decision: Equatable {
        /// 開く Space
        var spaceID: UUID
        /// 今の Space から振り分けたか
        var routed: Bool
        var domain: String?
        /// Space ごとの確率（確かめ用）
        var probabilities: [UUID: Double]
        var support: Double
        /// L0（確かな手がかり）で決まった
        var anchored: Bool
        /// 決めかねている（Apple Intelligence に聞く価値がある）
        var uncertain: Bool
    }

    private(set) var model: RoutingModel {
        didSet { generation &+= 1 }
    }
    /// `model` を変えるたびに増える（裏で縮めたものを、その間に変わっていなければ戻すため）
    private var generation = 0
    var tuning = RoutingTuning.standard
    private let file: URL?
    private let snapshots: Snapshots?
    private let logger = Logger(subsystem: "Vamos", category: "SpaceRouter")
    private let queue = DispatchQueue(label: "Vamos.SpaceRouter.save", qos: .utility)
    private var pendingSave: DispatchWorkItem?
    /// 起動時に画面へ出す知らせ（読めなかったなど）
    private(set) var notice: String?
    var now: () -> Date = Date.init

    /// - Parameter file: `nil` ならメモリの上だけ（テスト用）
    init(file: URL?) {
        self.file = file
        snapshots = file.map { Snapshots(directory: $0.deletingLastPathComponent().appending(path: "backups", directoryHint: .isDirectory), name: "routing") }
        guard let file, DurableFile.exists(file) else {
            model = RoutingModel()
            return
        }
        if let raw = try? Data(contentsOf: file), let decoded = Self.decode(raw, now: Date()) {
            model = decoded
            return
        }
        // 読めない（新しい版を含む）：元のファイルは改名して残す（上書きしない）
        model = RoutingModel()
        if let broken = DurableFile.moveAside(file) {
            logger.error("routing.json を読めず、\(broken.lastPathComponent, privacy: .public) として残した")
        }
        // 世代の控えのうち、読める一番新しいものから戻す
        for snapshot in snapshots?.list() ?? [] {
            guard let raw = try? Data(contentsOf: snapshot), let decoded = Self.decode(raw, now: Date()) else { continue }
            model = decoded
            break
        }
    }

    /// 版 2（今の形式）か、版 1（ドメインごとの数）を読む。新しい版は読まない
    nonisolated static func decode(_ raw: Data, now: Date) -> RoutingModel? {
        struct Peek: Decodable { var version: Int? }
        guard let peek = try? JSONDecoder.routing.decode(Peek.self, from: raw) else { return nil }
        switch peek.version ?? 1 {
        case RoutingModel.currentVersion:
            return (try? JSONDecoder.routing.decode(RoutingModel.self, from: raw))?.sanitized()
        case 1:
            return (try? JSONDecoder.routing.decode(RoutingLegacyV1.self, from: raw))?.migrated(now: now).sanitized()
        default:
            return nil
        }
    }

    var isEnabled: Bool {
        get { model.enabled }
        set {
            guard model.enabled != newValue else { return }
            model.enabled = newValue
            scheduleSave()
        }
    }

    /// カレンダーの予定を手がかりにするか（設定。許可は別に OS が聞く）
    var calendarEnabled: Bool {
        get { model.calendarEnabled }
        set {
            guard model.calendarEnabled != newValue else { return }
            model.calendarEnabled = newValue
            scheduleSave()
        }
    }

    /// 設定の「学習した内容を消す」と「履歴を消す」：学んだ重みを消す。塩も替える（前のハッシュと結び付けられないように）。
    /// 世代の控え（backups/routing-*.json）にも前の学習が残るので消し、消したものをすぐ書く
    func clear() {
        var fresh = RoutingModel()
        fresh.enabled = model.enabled
        fresh.calendarEnabled = model.calendarEnabled
        fresh.tau = tuning.initialTau
        model = fresh
        if let snapshots {
            // 裏の書き込みと同じキューで（先に頼んだ書き込みが控えを置いたあとに消す）
            queue.async {
                for file in snapshots.list() { try? FileManager.default.removeItem(at: file) }
            }
        }
        saveNow()
    }

    /// 振り分けの単位：`http`・`https` の登録可能なドメイン（IP や localhost はホスト名）
    nonisolated static func domain(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        return PublicSuffixList.shared.registrableDomain(of: host) ?? host
    }

    nonisolated static func domain(ofHost host: String) -> String? {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !host.isEmpty else { return nil }
        return PublicSuffixList.shared.registrableDomain(of: host) ?? host
    }

    // MARK: 材料

    /// リンクの材料：特徴と、Space ごとの手がかり（ピン留め・お気に入り・ログイン・Apple Intelligence の答え）
    func example(url: URL, content: RoutingFeatures.Content? = nil, source: String? = nil, date: Date? = nil,
                 state: BrowserState, evidence: Evidence = .init(), advisorPick: UUID? = nil) -> RoutingExample {
        let features = RoutingFeatures.extract(url: url, content: content, source: source, date: date ?? now())
        var rules: [RoutingModel.Rule: Set<UUID>] = [:]
        if let domain = Self.domain(of: url) {
            for space in state.spaces {
                if space.pinned.flatMap(\.allTabs).contains(where: { Self.matches($0, domain) }) { rules[.pinned, default: []].insert(space.id) }
                if state.profile(space.profileID)?.favorites.contains(where: { Self.matches($0, domain) }) == true {
                    rules[.favorite, default: []].insert(space.id)
                }
                if evidence.credentialProfiles.contains(space.profileID) { rules[.credential, default: []].insert(space.id) }
                if evidence.cookieProfiles.contains(space.profileID) { rules[.cookie, default: []].insert(space.id) }
            }
        }
        if let advisorPick, state.space(advisorPick) != nil { rules[.advisor] = [advisorPick] }
        return RoutingExample(features: features, salt: model.salt, spaces: state.spaces.map(\.id), rules: rules,
                              exactSpace: Self.exactSpace(url, state: state))
    }

    /// ピン留め・お気に入りと同じ URL（フラグメントを除く）がある Space。1 つに決まるときだけ
    static func exactSpace(_ url: URL, state: BrowserState) -> UUID? {
        let key = strip(url)
        var candidates = Set<UUID>()
        for space in state.spaces {
            if space.pinned.flatMap(\.allTabs).contains(where: { [$0.savedURL, $0.url].contains { $0.map(strip) == key } }) { candidates.insert(space.id) }
            if state.profile(space.profileID)?.favorites.contains(where: { [$0.savedURL, $0.url].contains { $0.map(strip) == key } }) == true {
                candidates.insert(space.id)
            }
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func strip(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.string ?? url.absoluteString
    }

    private static func matches(_ tab: Tab, _ domain: String) -> Bool {
        [tab.savedURL, tab.url].contains { $0.flatMap(Self.domain(of:)) == domain }
    }

    // MARK: 決める

    /// - Parameter current: 今の Space（前面のウィンドウ）。振り分けないときはここで開く
    func decide(_ example: RoutingExample, url: URL, state: BrowserState, current: UUID) -> Decision {
        let current = state.space(current) != nil ? current : state.activeSpaceID
        guard let domain = Self.domain(of: url) else {
            return Decision(spaceID: current, routed: false, domain: nil, probabilities: [:], support: 0, anchored: false, uncertain: false)
        }
        let evaluation = model.evaluate(example, now: now(), tuning: tuning)
        guard model.enabled, state.spaces.count > 1 else {
            return Decision(spaceID: current, routed: false, domain: domain, probabilities: evaluation.probabilities, support: evaluation.support,
                            anchored: false, uncertain: false)
        }
        let target = model.route(evaluation, current: current, tuning: tuning)
        return Decision(spaceID: target ?? current, routed: target != nil, domain: domain, probabilities: evaluation.probabilities,
                        support: evaluation.support, anchored: evaluation.anchored != nil,
                        uncertain: model.isUncertain(evaluation, current: current, tuning: tuning))
    }

    /// 決めかねているか（Apple Intelligence に聞く価値があるか）
    func isUncertain(_ decision: Decision) -> Bool { decision.uncertain }

    // MARK: 学ぶ

    /// `space` で使った（切っている間は学ばない）。
    /// - Parameter calibrate: 外部リンクの結果（開いたあと、どの Space で使ったか）のとき true。学ぶ前に、今の学習器ならどう決めたかで
    ///   しきい値 τ を動かす（ACI）：自信を持って（τ 以上で）違う Space を選んでいたら誤り。振り分けなかったときも正解は分かるので数える
    func learn(_ example: RoutingExample, space: UUID, weight: Double, calibrate: Bool = false) {
        guard model.enabled, example.spaces.count >= 2, example.spaces.contains(space), weight > 0 else { return }
        let date = now()
        if calibrate {
            let evaluation = model.evaluate(example, now: date, tuning: tuning)
            if evaluation.anchored == nil, let best = evaluation.best, (evaluation.probabilities[best] ?? 0) >= model.tau,
               evaluation.support >= tuning.minSupport {
                model.calibrate(wrong: best != space, tuning: tuning)
            } else {
                // 自信を持てなかった：誤りではない（τ は少しずつ下がる）
                model.calibrate(wrong: false, tuning: tuning)
            }
        }
        model.train(example, label: space, weight: weight, now: date, tuning: tuning)
        scheduleSave()
    }

    /// Apple Intelligence の答えが、使われた・直された
    func recordAdvisor(kept: Bool) {
        guard model.enabled else { return }
        if kept { model.advisorKept += 1 } else { model.advisorCorrected += 1 }
        scheduleSave()
    }

    /// 今はない Space の重みを捨てる
    func forgetSpaces(except existing: Set<UUID>) {
        if model.forgetSpaces(except: existing) { scheduleSave() }
    }

    // MARK: その場で集める材料

    /// Cookie の名前がログインらしいか（セッション・認証・トークンなど）
    nonisolated static func isSessionCookie(name: String) -> Bool {
        let name = name.lowercased()
        return ["sess", "sid", "auth", "token", "login", "logged", "user", "account", "jwt", "remember"].contains { name.contains($0) }
    }

    nonisolated static func hasSessionCookie(_ cookies: [HTTPCookie], domain: String, now: Date) -> Bool {
        cookies.contains { cookie in
            guard Self.domain(ofHost: cookie.domain) == domain, isSessionCookie(name: cookie.name) else { return false }
            return cookie.expiresDate.map { $0 > now } ?? true
        }
    }

    // MARK: 保存

    func scheduleSave() {
        guard file != nil else { return }
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// ふだんの保存：メインでは今の値を写すだけ。縮める・JSON にする・書く（F_FULLFSYNC）は裏で行う（13 章。メインを止めない）。
    /// 縮めた結果は、その間に学んでいなければメインの値にも戻す
    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let file else { return }
        let snapshot = model, generation = generation, tuning = tuning, date = now()
        let snapshots = snapshots, logger = logger
        queue.async { [weak self] in
            guard let pruned = Self.write(snapshot, to: file, snapshots: snapshots, date: date, tuning: tuning, logger: logger) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == generation else { return }
                    self.model = pruned
                }
            }
        }
    }

    /// 終了時とスリープ前：同期で書き切る（先に頼んだ裏の保存も待つ）
    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let file else { return }
        model = model.pruned(now: now(), tuning: tuning)
        let snapshot = model, date = now(), tuning = tuning, snapshots = snapshots, logger = logger
        queue.sync {
            _ = Self.write(snapshot, to: file, snapshots: snapshots, date: date, tuning: tuning, logger: logger)
        }
    }

    /// 縮めて書く。書けたら縮めたものを返す
    private nonisolated static func write(_ model: RoutingModel, to file: URL, snapshots: Snapshots?, date: Date, tuning: RoutingTuning, logger: Logger) -> RoutingModel? {
        let pruned = model.pruned(now: date, tuning: tuning)
        do {
            let encoded = try JSONEncoder.routing.encode(pruned)
            try DurableFile.write(encoded, to: file)
            if let snapshots, !snapshots.hasSnapshot(hourOf: date) { snapshots.take(encoded, at: date) }
            return pruned
        } catch {
            logger.error("routing.json を書けない：\(String(describing: error), privacy: .public)")
            return nil
        }
    }
}

extension JSONEncoder {
    nonisolated static var routing: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }
}

extension JSONDecoder {
    nonisolated static var routing: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return decoder
    }
}
