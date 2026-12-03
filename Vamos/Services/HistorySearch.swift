import Foundation

/// 履歴の検索の索引（9.3）。コマンドバーの打つたびの履歴の候補と、インライン補完に使う。
/// 作るのは重い（10 万件で数百 ms）ので裏で作り、作ったあとは変えない（スレッドをまたいで渡せる）。
/// - 並びは重みの高い順（同じなら URL の順）。重みの減衰（`2^(−経過日数/30)`）はどの項目にも同じ割合で掛かるので、
///   ある時点で並べた順は、あとの時点で比べても変わらない（最終訪問が未来の項目を除く）。打つたびに全件を並べ替えず、上から一致を探して止める
/// - 探す文字は、小文字にした「題名 NUL URL NUL」を 1 本につないだバイト列。`memmem` で探す（Debug でも速い）
/// - インライン補完は、ホスト名を並べた表と、ホストごとの重みの合計（作った時点の単位）から引く
final class HistorySearchIndex: Sendable {
    /// 重みを測った時点
    let reference: Date
    /// 重みの高い順
    let entries: [HistoryEntry]
    let urls: [String]
    /// 位置（URL → entries の添字）
    let positions: [String: Int]
    /// 最終訪問の新しい順の添字
    let byRecent: [Int]
    /// 小文字の「題名 \0 URL \0」をつないだもの。`offsets[i]..<offsets[i + 1]` が i 番目
    private let text: [UInt8]
    private let offsets: [Int]
    /// ホスト名（並べたもの）、その重みの合計（`reference` の時点の単位）と件数
    let hosts: [String]
    let hostWeights: [Double]
    let hostCounts: [Int]
    let hostPositions: [String: Int]

    /// 作るのをやめた（`isCancelled` が true を返した）ら nil
    init?(entries source: some Collection<HistoryEntry>, reference: Date, isCancelled: () -> Bool = { false }) {
        self.reference = reference
        var ranked: [(weight: Double, url: String, entry: HistoryEntry)] = []
        ranked.reserveCapacity(source.count)
        for (i, entry) in source.enumerated() {
            if i & 4095 == 0, isCancelled() { return nil }
            ranked.append((Self.weight(entry, reference: reference), entry.url.absoluteString, entry))
        }
        ranked.sort { $0.weight != $1.weight ? $0.weight > $1.weight : $0.url < $1.url }
        if isCancelled() { return nil }
        entries = ranked.map(\.entry)
        urls = ranked.map(\.url)
        var positions: [String: Int] = [:]
        positions.reserveCapacity(ranked.count)
        var text: [UInt8] = []
        text.reserveCapacity(ranked.count * 96)
        var offsets: [Int] = [0]
        offsets.reserveCapacity(ranked.count + 1)
        var hostTotals: [String: (weight: Double, count: Int)] = [:]
        for (i, item) in ranked.enumerated() {
            if i & 4095 == 0, isCancelled() { return nil }
            positions[item.url] = i
            text.append(contentsOf: item.entry.title.lowercased().utf8)
            text.append(0)
            text.append(contentsOf: item.url.lowercased().utf8)
            text.append(0)
            offsets.append(text.count)
            hostTotals[item.entry.host, default: (0, 0)].weight += item.weight
            hostTotals[item.entry.host, default: (0, 0)].count += 1
        }
        self.positions = positions
        self.text = text
        self.offsets = offsets
        byRecent = ranked.indices.sorted { a, b in
            let x = ranked[a].entry.lastVisit, y = ranked[b].entry.lastVisit
            return x != y ? x > y : a < b
        }
        let sortedHosts = hostTotals.keys.sorted()
        hosts = sortedHosts
        hostWeights = sortedHosts.map { hostTotals[$0]!.weight }
        hostCounts = sortedHosts.map { hostTotals[$0]!.count }
        hostPositions = Dictionary(uniqueKeysWithValues: sortedHosts.enumerated().map { ($1, $0) })
    }

    /// 並べるための重み：`score × 2^((最終訪問 − reference)/半減期)`。`decayedScore(at: t)` はこれに、どの項目にも同じ
    /// `2^((reference − t)/半減期)` を掛けたもの（最終訪問が t より前のとき）
    static func weight(_ entry: HistoryEntry, reference: Date) -> Double {
        entry.score * exp2(entry.lastVisit.timeIntervalSince(reference) / HistoryEntry.halfLife)
    }

    /// すべての語（小文字の UTF-8）を、題名か URL に含む項目の添字を、重みの高い順に `limit` 個まで。`skip` の添字は数えない
    func matches(_ needles: [[UInt8]], limit: Int, skip: (Int) -> Bool) -> [Int] {
        guard limit > 0, !entries.isEmpty, let driver = needles.max(by: { $0.count < $1.count }), !driver.isEmpty else { return [] }
        var found: [Int] = []
        text.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var from = 0
            while from < buffer.count, found.count < limit {
                let hit = driver.withUnsafeBytes { needle in
                    memmem(base + from, buffer.count - from, needle.baseAddress!, needle.count)
                }
                guard let hit else { break }
                let index = entryIndex(at: UnsafeRawPointer(hit) - base)
                let start = offsets[index], end = offsets[index + 1]
                from = end
                if skip(index) { continue }
                let all = needles.allSatisfy { word in
                    word.isEmpty || word.withUnsafeBytes { needle in memmem(base + start, end - start, needle.baseAddress!, needle.count) } != nil
                }
                if all { found.append(index) }
            }
        }
        return found
    }

    /// バイトの位置を含む項目の添字
    private func entryIndex(at offset: Int) -> Int {
        var low = 0, high = offsets.count - 1
        while low + 1 < high {
            let mid = (low + high) / 2
            if offsets[mid] <= offset { low = mid } else { high = mid }
        }
        return low
    }

    /// `prefix` で始まるホスト名の範囲
    func hostRange(prefix: String) -> Range<Int> {
        var low = 0, high = hosts.count
        while low < high {
            let mid = (low + high) / 2
            if hosts[mid] < prefix { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < hosts.count, hosts[end].hasPrefix(prefix) { end += 1 }
        return low..<end
    }
}

/// 履歴の検索（プロファイルごと）。裏で作った索引に、そのあとの記録・削除を重ねて引く。
/// 重ねた分が多くなったら、裏で作り直す
@MainActor
final class HistorySearch {
    /// 作り直すまでに重ねる数
    static let rebuildThreshold = 2_000

    private(set) var index: HistorySearchIndex?
    /// 索引のあとに記録・更新したもの（URL → 項目と、探す文字）と、消したもの
    private var overrides: [String: (entry: HistoryEntry, key: CommandBarModel.HistoryKey)] = [:]
    private var removed: Set<String> = []
    /// 作り直しを始めてからの変更（作り直した索引に重ねる）
    private var pendingOverrides: [String: (entry: HistoryEntry, key: CommandBarModel.HistoryKey)]?
    private var pendingRemoved: Set<String> = []
    /// ホストごとの、重ねた分による重みと件数の増減（`index.reference` の単位）。変更のあと最初に引くときに作り直す
    private var hostAdjust: [String: (weight: Double, count: Int)]?
    private var building: Task<HistorySearchIndex?, Never>?
    private var waiters: [() -> Void] = []
    /// 作り直すときの、今の全件（HistoryStore の写し。なければ作り直さない）
    private let source: (() -> [String: HistoryEntry])?
    private let now: () -> Date

    /// 項目の一覧から裏で作る（テスト・ほかの用途）
    init(entries: [HistoryEntry], now: @escaping () -> Date = Date.init) {
        source = nil
        self.now = now
        build { entries }
    }

    /// HistoryStore の写しから裏で作る。重ねた分が多くなったら `source` から作り直す
    init(source: @escaping () -> [String: HistoryEntry], now: @escaping () -> Date = Date.init) {
        self.source = source
        self.now = now
        let snapshot = source()
        build { snapshot.values }
    }

    isolated deinit {
        building?.cancel()
    }

    var isReady: Bool { index != nil }

    /// 索引ができたら呼ぶ（できていればすぐ呼ぶ）
    func whenReady(_ body: @escaping () -> Void) {
        if index != nil { body() } else { waiters.append(body) }
    }

    /// 裏で作るのをやめる（コマンドバーを閉じた）
    func cancel() {
        building?.cancel()
        building = nil
        waiters = []
    }

    private func build<C: Collection<HistoryEntry> & Sendable>(_ make: @escaping @Sendable () -> C) {
        let reference = now()
        let task = Task.detached(priority: .userInitiated) {
            HistorySearchIndex(entries: make(), reference: reference, isCancelled: { Task.isCancelled })
        }
        building = task
        Task { [weak self] in
            let built = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard let self, let built, self.building == task else { return }
            self.install(built)
        }
    }

    private func install(_ built: HistorySearchIndex) {
        building = nil
        index = built
        if let pendingOverrides {
            overrides = pendingOverrides
            removed = pendingRemoved
            self.pendingOverrides = nil
            pendingRemoved = []
        }
        hostAdjust = nil
        let waiting = waiters
        waiters = []
        for body in waiting { body() }
    }

    // MARK: 変更（HistoryStore から）

    func upsert(_ entry: HistoryEntry) {
        let key = entry.url.absoluteString
        let value = (entry, CommandBarModel.historyKey(entry))
        overrides[key] = value
        removed.remove(key)
        if pendingOverrides != nil {
            pendingOverrides?[key] = value
            pendingRemoved.remove(key)
        }
        changed()
    }

    func remove(_ url: URL) {
        let key = url.absoluteString
        overrides[key] = nil
        removed.insert(key)
        if pendingOverrides != nil {
            pendingOverrides?[key] = nil
            pendingRemoved.insert(key)
        }
        changed()
    }

    /// すべてを置き換える（履歴を消した）
    func replaceAll(_ entries: [String: HistoryEntry]) {
        building?.cancel()
        building = nil
        overrides = [:]
        removed = []
        pendingOverrides = nil
        pendingRemoved = []
        hostAdjust = nil
        index = HistorySearchIndex(entries: entries.values, reference: now())
    }

    private func changed() {
        hostAdjust = nil
        guard index != nil, building == nil, overrides.count + removed.count > Self.rebuildThreshold else { return }
        rebuild()
    }

    /// 今の全件から裏で作り直す（取り込みのあとなど）。できるまでは、今の索引に重ねたもので引く
    func rebuild() {
        guard let source else { return }
        building?.cancel()
        pendingOverrides = [:]
        pendingRemoved = []
        let snapshot = source()
        build { snapshot.values }
    }

    /// 重ねた分も含めた件数（テスト用）
    var overrideCount: Int { overrides.count + removed.count }

    // MARK: 引く

    private func isShadowed(_ position: Int, in index: HistorySearchIndex) -> Bool {
        let url = index.urls[position]
        return overrides[url] != nil || removed.contains(url)
    }

    /// すべての語（小文字）を題名か URL に含む項目を、`now` の時点の重みの高い順に `limit` 個まで。索引がまだなら nil
    func matches(_ words: [String], limit: Int, now: Date) -> [HistoryEntry]? {
        guard let index else { return nil }
        let needles = words.map { Array($0.utf8) }
        let shadowed = !overrides.isEmpty || !removed.isEmpty
        let hits = index.matches(needles, limit: limit) { shadowed && self.isShadowed($0, in: index) }
        var rows = hits.map { index.entries[$0] }
        for (_, value) in overrides where needles.allSatisfy({ value.key.title.utf8Contains($0) || value.key.url.utf8Contains($0) }) {
            rows.append(value.entry)
        }
        guard rows.count > hits.count else { return rows }
        let scored: [(entry: HistoryEntry, score: Double, url: String)] = rows.map { ($0, $0.decayedScore(at: now), $0.url.absoluteString) }
        let sorted = scored.sorted { a, b in a.score != b.score ? a.score > b.score : a.url < b.url }
        return sorted.prefix(limit).map(\.entry)
    }

    /// 最終訪問の新しい順に `limit` 個（`excluding` の URL は除く）。索引がまだなら nil
    func recent(limit: Int, excluding: String?) -> [HistoryEntry]? {
        guard let index else { return nil }
        let shadowed = !overrides.isEmpty || !removed.isEmpty
        var rows: [HistoryEntry] = []
        for position in index.byRecent {
            if rows.count >= limit { break }
            if index.urls[position] == excluding || (shadowed && isShadowed(position, in: index)) { continue }
            rows.append(index.entries[position])
        }
        guard !overrides.isEmpty else { return rows }
        rows += overrides.values.map(\.entry).filter { $0.url.absoluteString != excluding }
        return Array(rows.sorted { $0.lastVisit > $1.lastVisit }.prefix(limit))
    }

    /// インライン補完（9.3）：`CommandBarModel.completion` と同じ答えを、全件を見ずに出す。索引がまだなら nil
    func completion(for raw: String) -> String? {
        guard let index, let prefix = CommandBarModel.completionPrefix(raw) else { return nil }
        let adjust = currentHostAdjust(index)
        var best: (host: String, weight: Double)?
        func consider(_ host: String, _ weight: Double, _ count: Int) {
            guard count > 0, host != prefix else { return }
            if let current = best, weight < current.weight || (weight == current.weight && host > current.host) { return }
            best = (host, weight)
        }
        for position in index.hostRange(prefix: prefix) {
            let host = index.hosts[position]
            let delta = adjust[host]
            consider(host, index.hostWeights[position] + (delta?.weight ?? 0), index.hostCounts[position] + (delta?.count ?? 0))
        }
        // 索引にないホスト（あとで記録したもの）
        for (host, delta) in adjust where index.hostPositions[host] == nil && host.hasPrefix(prefix) {
            consider(host, delta.weight, delta.count)
        }
        return best?.host
    }

    private func currentHostAdjust(_ index: HistorySearchIndex) -> [String: (weight: Double, count: Int)] {
        if let hostAdjust { return hostAdjust }
        var adjust: [String: (weight: Double, count: Int)] = [:]
        func subtractBase(_ url: String) {
            guard let position = index.positions[url] else { return }
            let entry = index.entries[position]
            adjust[entry.host, default: (0, 0)].weight -= HistorySearchIndex.weight(entry, reference: index.reference)
            adjust[entry.host, default: (0, 0)].count -= 1
        }
        for url in removed { subtractBase(url) }
        for (url, value) in overrides {
            subtractBase(url)
            adjust[value.entry.host, default: (0, 0)].weight += HistorySearchIndex.weight(value.entry, reference: index.reference)
            adjust[value.entry.host, default: (0, 0)].count += 1
        }
        hostAdjust = adjust
        return adjust
    }
}
