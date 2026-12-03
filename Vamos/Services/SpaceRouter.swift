import Foundation
import os

/// 外部リンクを開く Space の振り分け（9.15）。
/// サイト（登録可能なドメイン）ごとに、どの Space でよく使うかを覚え、ほかのアプリから開いたリンクを、そのサイトを使っている Space
/// （＝そのアカウントでログインしているプロファイル）で開く。はっきりしないときは Arc と同じく今の Space で開く。
/// - 覚えるのはドメインと数だけ。URL・題名は残さない
/// - 数は時間とともに薄れる（半減期 30 日）。最近の使い方を重く見る
/// - 振り分けたあと、利用者が開き直したり別の Space へ移したりしたら、それを強い手がかりとして覚える
@MainActor
final class SpaceRouter {
    // MARK: 重みとしきい値

    nonisolated enum Weight {
        /// そのタブで新しくそのサイトに来た
        static let visit = 1.0
        /// 同じサイトの中での移動
        static let sameSiteNavigation = 0.1
        /// 表示していた時間 1 分あたり（1 回につき `maxActive` まで）
        static let activePerMinute = 0.1
        static let maxActive = 2.0
        /// その Space のピン留めにそのサイトがある（いちばん強い）
        static let pinned = 8.0
        /// そのプロファイルのお気に入りにある
        static let favorite = 6.0
        /// そのプロファイルにパスワードかパスキーを保存している
        static let credential = 4.0
        /// そのプロファイルにログインらしい Cookie がある
        static let sessionCookie = 3.0
        /// 送り元のアプリの使い方は、サイトの使い方より弱く見る
        static let sourceFactor = 0.5
        static let maxSource = 4.0
        /// 振り分けの訂正（開き直した・移した）
        static let correction = 6.0
        static let sourceCorrection = 3.0
    }

    /// 振り分けるのは、いちばんの Space が `minEvidence` 以上で、今の Space より `max(minMargin, marginRatio × いちばん)` 以上高いときだけ
    nonisolated static let minEvidence = 3.0
    nonisolated static let minMargin = 2.0
    nonisolated static let marginRatio = 0.3
    nonisolated static let halfLife: TimeInterval = 30 * 86_400
    /// 大きさの上限
    nonisolated static let maxDomains = 2_000
    nonisolated static let maxSpacesPerEntry = 16
    nonisolated static let maxSources = 100
    /// これより小さくなった数は捨てる
    nonisolated static let negligible = 0.05

    // MARK: 記録

    struct Affinity: Codable, Equatable, Sendable {
        var value: Double
        var at: Date

        func value(at now: Date) -> Double {
            let elapsed = max(0, now.timeIntervalSince(at))
            return value * pow(0.5, elapsed / SpaceRouter.halfLife)
        }

        mutating func add(_ amount: Double, at now: Date) {
            value = value(at: now) + amount
            at = max(at, now)
        }
    }

    struct Learned: Codable, Equatable, Sendable {
        static let currentVersion = 1
        var version = Learned.currentVersion
        /// 設定の「外部リンクを合う Space で開く」
        var enabled = true
        /// ドメイン → Space の ID → 数
        var domains: [String: [String: Affinity]] = [:]
        /// 送り元のアプリのバンドル ID → Space の ID → 数
        var sources: [String: [String: Affinity]] = [:]
    }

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
        /// Space ごとの点（確かめ用）
        var scores: [UUID: Double]
    }

    private(set) var data: Learned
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
            data = Learned()
            return
        }
        if let raw = try? Data(contentsOf: file), let decoded = try? JSONDecoder.routing.decode(Learned.self, from: raw),
           decoded.version <= Learned.currentVersion {
            data = Self.sanitized(decoded)
            return
        }
        // 読めない：空から覚え直す。元のファイルは改名して残す（上書きしない）
        data = Learned()
        if let broken = DurableFile.moveAside(file) {
            logger.error("routing.json を読めず、\(broken.lastPathComponent, privacy: .public) として残した")
        }
        // 世代の控えのうち、読める一番新しいものから戻す
        for snapshot in snapshots?.list() ?? [] {
            guard let raw = try? Data(contentsOf: snapshot),
                  let decoded = try? JSONDecoder.routing.decode(Learned.self, from: raw), decoded.version <= Learned.currentVersion else { continue }
            data = Self.sanitized(decoded)
            break
        }
    }

    var isEnabled: Bool {
        get { data.enabled }
        set {
            guard data.enabled != newValue else { return }
            data.enabled = newValue
            scheduleSave()
        }
    }

    /// 設定の「学習した内容を消す」
    func clear() {
        data.domains = [:]
        data.sources = [:]
        scheduleSave()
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

    // MARK: 覚える

    // 切っている間は覚えない

    func recordVisit(domain: String, spaceID: UUID, amount: Double = Weight.visit) {
        guard data.enabled else { return }
        add(amount, to: &data.domains, key: domain, spaceID: spaceID)
        scheduleSave()
    }

    func recordActive(domain: String, spaceID: UUID, seconds: TimeInterval) {
        guard data.enabled, seconds >= 5 else { return }
        let amount = min(Weight.maxActive, seconds / 60 * Weight.activePerMinute)
        add(amount, to: &data.domains, key: domain, spaceID: spaceID)
        scheduleSave()
    }

    /// 送り元のアプリから開いたリンクを、その Space で使った
    func recordSource(_ bundleID: String, spaceID: UUID, amount: Double = 1) {
        guard data.enabled else { return }
        add(amount, to: &data.sources, key: bundleID, spaceID: spaceID)
        scheduleSave()
    }

    /// 振り分けの訂正：`from` で開いたものを、利用者が `to` で開き直した・移した
    func recordCorrection(domain: String, source: String?, from: UUID, to: UUID) {
        guard data.enabled, from != to else { return }
        add(-Weight.correction, to: &data.domains, key: domain, spaceID: from)
        add(Weight.correction, to: &data.domains, key: domain, spaceID: to)
        if let source {
            add(-Weight.sourceCorrection, to: &data.sources, key: source, spaceID: from)
            add(Weight.sourceCorrection, to: &data.sources, key: source, spaceID: to)
        }
        scheduleSave()
    }

    /// 今はない Space の数を捨てる
    func forgetSpaces(except existing: Set<UUID>) {
        let keep = Set(existing.map(\.uuidString))
        var changed = false
        for table in [\Learned.domains, \Learned.sources] as [WritableKeyPath<Learned, [String: [String: Affinity]]>] {
            for (key, spaces) in data[keyPath: table] {
                let filtered = spaces.filter { keep.contains($0.key) }
                guard filtered.count != spaces.count else { continue }
                data[keyPath: table][key] = filtered.isEmpty ? nil : filtered
                changed = true
            }
        }
        if changed { scheduleSave() }
    }

    /// `table` は `data` の一部を inout で渡すので、ここでは `data` を読まない（同時アクセスになる）
    private func add(_ amount: Double, to table: inout [String: [String: Affinity]], key: String, spaceID: UUID) {
        guard amount.isFinite, !key.isEmpty else { return }
        let date = now()
        var spaces = table[key] ?? [:]
        var affinity = spaces[spaceID.uuidString] ?? Affinity(value: 0, at: date)
        affinity.add(amount, at: date)
        spaces[spaceID.uuidString] = affinity
        table[key] = spaces
    }

    // MARK: 決める

    /// - Parameters:
    ///   - current: 今の Space（前面のウィンドウ）。振り分けないときはここで開く
    ///   - source: 送り元のアプリのバンドル ID（分からなければ nil）
    func decide(url: URL, state: BrowserState, current: UUID, source: String?, evidence: Evidence) -> Decision {
        let current = state.space(current) != nil ? current : state.activeSpaceID
        guard let domain = Self.domain(of: url) else {
            return Decision(spaceID: current, routed: false, domain: nil, scores: [:])
        }
        let date = now()
        let usage = data.domains[domain] ?? [:]
        let sourceUsage = source.flatMap { data.sources[$0] } ?? [:]
        var scores: [UUID: Double] = [:]
        for space in state.spaces {
            var score = usage[space.id.uuidString]?.value(at: date) ?? 0
            if space.pinned.flatMap(\.allTabs).contains(where: { Self.matches($0, domain) }) { score += Weight.pinned }
            if state.profile(space.profileID)?.favorites.contains(where: { Self.matches($0, domain) }) == true { score += Weight.favorite }
            if evidence.credentialProfiles.contains(space.profileID) { score += Weight.credential }
            if evidence.cookieProfiles.contains(space.profileID) { score += Weight.sessionCookie }
            if let s = sourceUsage[space.id.uuidString]?.value(at: date) {
                score += max(-Weight.maxSource, min(Weight.maxSource, s * Weight.sourceFactor))
            }
            scores[space.id] = score
        }
        guard data.enabled, state.spaces.count > 1 else {
            return Decision(spaceID: current, routed: false, domain: domain, scores: scores)
        }
        let currentProfile = state.space(current)?.profileID
        let order = Dictionary(uniqueKeysWithValues: state.spaces.enumerated().map { ($1.id, $0) })
        // 同点なら：今の Space、今と同じプロファイル、サイドバーの並び
        let best = state.spaces.max { a, b in
            let sa = scores[a.id] ?? 0, sb = scores[b.id] ?? 0
            if sa != sb { return sa < sb }
            // 小さいほうが後ろ（max は最後に大きいものを選ぶ）
            func rank(_ s: Space) -> Int {
                (s.id == current ? 2_000_000 : 0) + (s.profileID == currentProfile ? 1_000_000 : 0) - (order[s.id] ?? 0)
            }
            return rank(a) < rank(b)
        }!
        let bestScore = scores[best.id] ?? 0
        let currentScore = scores[current] ?? 0
        let margin = max(Self.minMargin, Self.marginRatio * bestScore)
        let routed = best.id != current && bestScore >= Self.minEvidence && bestScore - currentScore >= margin
        return Decision(spaceID: routed ? best.id : current, routed: routed, domain: domain, scores: scores)
    }

    private static func matches(_ tab: Tab, _ domain: String) -> Bool {
        [tab.savedURL, tab.url].contains { $0.flatMap(Self.domain(of:)) == domain }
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

    /// 終了時とスリープ前：同期で書き切る
    func saveNow() {
        pendingSave?.cancel()
        pendingSave = nil
        guard let file else { return }
        data = Self.pruned(data, now: now())
        let encoded: Data
        do {
            encoded = try JSONEncoder.routing.encode(data)
        } catch {
            logger.error("routing.json をエンコードできない：\(String(describing: error), privacy: .public)")
            return
        }
        let snapshots = snapshots, date = now(), logger = logger
        queue.sync {
            do {
                try DurableFile.write(encoded, to: file)
                if let snapshots, !snapshots.hasSnapshot(hourOf: date) { snapshots.take(encoded, at: date) }
            } catch {
                logger.error("routing.json を書けない：\(String(describing: error), privacy: .public)")
            }
        }
    }

    /// 数の大きさを抑える：小さくなった数を捨て、ドメインと送り元の数に上限を置く（古いものから）
    nonisolated static func pruned(_ data: Learned, now: Date) -> Learned {
        var data = data
        func prune(_ table: [String: [String: Affinity]], limit: Int) -> [String: [String: Affinity]] {
            var result: [String: [String: Affinity]] = [:]
            for (key, spaces) in table {
                var kept = spaces.filter { abs($0.value.value(at: now)) >= negligible }
                if kept.count > maxSpacesPerEntry {
                    let top = kept.sorted { abs($0.value.value(at: now)) > abs($1.value.value(at: now)) }.prefix(maxSpacesPerEntry)
                    kept = Dictionary(uniqueKeysWithValues: top.map { ($0.key, $0.value) })
                }
                if !kept.isEmpty { result[key] = kept }
            }
            guard result.count > limit else { return result }
            let latest = result.mapValues { $0.values.map(\.at).max() ?? .distantPast }
            let keep = latest.sorted { $0.value > $1.value }.prefix(limit).map(\.key)
            return result.filter { keep.contains($0.key) }
        }
        data.domains = prune(data.domains, limit: maxDomains)
        data.sources = prune(data.sources, limit: maxSources)
        return data
    }

    /// 読んだ値を正す（数でない値、先の日付）
    nonisolated static func sanitized(_ data: Learned) -> Learned {
        var data = data
        let fix: ([String: [String: Affinity]]) -> [String: [String: Affinity]] = { table in
            table.compactMapValues { spaces in
                let kept = spaces.filter { UUID(uuidString: $0.key) != nil && $0.value.value.isFinite && $0.value.at.timeIntervalSinceReferenceDate.isFinite }
                return kept.isEmpty ? nil : kept
            }
        }
        data.domains = fix(data.domains)
        data.sources = fix(data.sources)
        data.version = Learned.currentVersion
        return data
    }
}

private extension JSONEncoder {
    static var routing: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }
}

private extension JSONDecoder {
    static var routing: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return decoder
    }
}
