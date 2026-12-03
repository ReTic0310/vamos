import Foundation
import WebKit
import os

/// 広告ブロックのリストの自動更新（9.10）。1 日に 1 回まで、起動やページの読み込みを待たせずに裏で取り直す。
///
/// 置き場所（`directory`）：
/// - `state.json`：各リストの ETag・Last-Modified・版、最後に確かめた時刻と入れ替えた時刻
/// - `raw/<名前>.txt`：最後にうまくいった一式の元のリスト
/// - `current/`：使っている一式の目録と、スクリプトの差し込みの索引（WebKit の規則は WKContentRuleListStore にある）
///
/// 取り直しに失敗した・途中で切れた・コンパイルできなかったときは、前の一式（なければ同梱の版）を使い続ける。
/// 新しい一式は別の識別子でコンパイルし、すべて揃ってから入れ替える。古い一式は入れ替えたあとに消す（使う場所は一式ぶんに収まる）
@MainActor
final class BlockerUpdater {
    struct State: Codable, Sendable, Equatable {
        struct Entry: Codable, Sendable, Equatable {
            var etag: String?
            var lastModified: String?
            var size: Int
        }
        var lists: [String: Entry] = [:]
        /// 最後に取りに行った時刻（失敗も含む）
        var lastCheck: Date?
        /// 最後に新しい一式に入れ替えた時刻
        var lastUpdate: Date?
        /// 最後の失敗の内容（成功したら消す）
        var lastError: String?
    }

    enum Outcome: Equatable, Sendable {
        /// 1 日たっていない・ほかの更新が動いている
        case skipped
        /// どのリストも変わっていない
        case unchanged
        case updated(String)
        case failed(String)
    }

    /// 取りに行く関数（テストで差し替える）。返す応答は HTTPURLResponse
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    /// コンパイルする関数（テストで失敗させる）
    typealias Compile = @MainActor (WKContentRuleListStore, String, String) async throws -> WKContentRuleList?

    let directory: URL
    var sources: [FilterSource]
    var interval: TimeInterval = 24 * 60 * 60
    var fetch: Fetch
    var compile: Compile = { store, id, json in try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) }
    /// 取り直したリストの `trusted-` の規則を当ててよいドメイン：同梱の版の `trusted-` の規則が当たるもの（ScriptletIndex.add）。
    /// リストは署名なしで毎日取り直すので、配信元が乗っ取られても新しいサイトでは任意のスクリプトを動かせないようにする
    var trustedScope: @MainActor () -> Set<String> = { ContentBlocker.bundledSet()?.scriptlets.trustedDomains ?? [] }
    /// 1 つのリストの大きさの上限。超えたら更新をやめ、前の一式を使い続ける
    nonisolated static let maxListBytes = 20 << 20
    private(set) var state = State()
    private(set) var isUpdating = false
    /// 状態が変わった（設定の画面を描き直す）
    var onChange: (() -> Void)?
    private let logger = Logger(subsystem: "Vamos", category: "BlockerUpdater")

    static let liveFetch: Fetch = { request in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        // 上限を超えたら読むのをやめる（すべてを読んでから比べない）
        let (bytes, response) = try await session.bytes(for: request)
        if response.expectedContentLength > Int64(maxListBytes) { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        data.reserveCapacity(max(0, min(Int(response.expectedContentLength), maxListBytes)))
        for try await byte in bytes {
            data.append(byte)
            if data.count > maxListBytes { throw URLError(.dataLengthExceedsMaximum) }
        }
        return (data, response)
    }

    init(directory: URL, sources: [FilterSource] = FilterSource.all, fetch: @escaping Fetch = BlockerUpdater.liveFetch) {
        self.directory = directory
        self.sources = sources
        self.fetch = fetch
        if let data = try? Data(contentsOf: stateURL), let saved = try? Self.decoder.decode(State.self, from: data) {
            state = saved
        }
    }

    private var stateURL: URL { directory.appending(path: "state.json") }
    private var rawDirectory: URL { directory.appending(path: "raw", directoryHint: .isDirectory) }
    var currentDirectory: URL { directory.appending(path: "current", directoryHint: .isDirectory) }

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// 使っている一式（前の更新で作ったもの）。なければ nil
    func currentSet() -> (manifest: BlockerManifest, scriptlets: ScriptletIndex)? {
        guard let data = try? Data(contentsOf: currentDirectory.appending(path: "manifest.json")),
              let manifest = try? Self.decoder.decode(BlockerManifest.self, from: data),
              let index = try? Data(contentsOf: currentDirectory.appending(path: "\(BlockerManifest.scriptletFile).json")),
              let scriptlets = try? JSONDecoder().decode(ScriptletIndex.self, from: index) else { return nil }
        // 番号の範囲の外を指す索引は使わない（同梱の版に戻り、次の更新で作り直す）
        guard scriptlets.isValid else {
            logger.error("広告ブロックのスクリプトの索引が壊れている。同梱の版を使う")
            return nil
        }
        return (manifest, scriptlets)
    }

    /// 次の確認まで待たずに、次の機会に作り直させる（WebKit の保存から一式が消えていたとき）
    func invalidate() {
        state.lastCheck = nil
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? Self.encoder.encode(state) { try? data.write(to: stateURL, options: .atomic) }
        onChange?()
    }

    /// 取り直して、変わっていれば作り直す。`install` は新しい一式がコンパイルできたときだけ呼ぶ
    /// - Parameters:
    ///   - force: 1 日たっていなくても取りに行く（「今すぐ更新」）
    ///   - rebuild: どのリストも変わっていなくても作り直す（今の一式が使えないとき）
    func update(force: Bool, rebuild: Bool = false, store: WKContentRuleListStore, now: Date = Date(),
                install: (BlockerManifest, [WKContentRuleList], ScriptletIndex) -> Void) async -> Outcome {
        guard !isUpdating else { return .skipped }
        if !force, !rebuild, let last = state.lastCheck, now.timeIntervalSince(last) < interval, now >= last { return .skipped }
        isUpdating = true
        onChange?()
        defer { isUpdating = false; onChange?() }

        // 1. 取り直す。304・失敗・壊れた本文は、前の本文を使う
        var texts: [String: String] = [:]
        var entries = state.lists
        var changed = false
        var failures: [String] = []
        var oversized: [String] = []
        for source in sources {
            let rawURL = rawDirectory.appending(path: "\(source.name).txt")
            let previous = try? String(contentsOf: rawURL, encoding: .utf8)
            var request = URLRequest(url: source.url)
            if previous != nil, let entry = state.lists[source.name] {
                if let etag = entry.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
                if let modified = entry.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
            }
            do {
                let (data, response) = try await fetch(request)
                if data.count > Self.maxListBytes { throw URLError(.dataLengthExceedsMaximum) }
                let http = response as? HTTPURLResponse
                if http?.statusCode == 304, let previous {
                    texts[source.name] = previous
                    continue
                }
                guard http?.statusCode == 200, let text = String(data: data, encoding: .utf8),
                      BlockerBuild.looksValid(text, previousSize: previous.map { $0.utf8.count }) else {
                    throw URLError(.cannotParseResponse)
                }
                texts[source.name] = text
                if text != previous { changed = true }
                entries[source.name] = .init(etag: http?.value(forHTTPHeaderField: "ETag"), lastModified: http?.value(forHTTPHeaderField: "Last-Modified"), size: data.count)
            } catch {
                failures.append(source.name)
                if (error as? URLError)?.code == .dataLengthExceedsMaximum { oversized.append(source.name) }
                if let previous { texts[source.name] = previous }
                logger.error("取れなかった：\(source.name, privacy: .public) \(String(describing: error), privacy: .public)")
            }
        }
        state.lastCheck = now
        // 大きすぎるリストがあれば作り直さない（前の一式を使い続ける）
        guard oversized.isEmpty else {
            state.lastError = String(localized: "取れなかったリスト：\(L10n.list(failures))")
            save()
            logger.error("大きすぎるリスト：\(oversized.joined(separator: ","), privacy: .public)")
            return .failed(state.lastError ?? "")
        }
        let haveAll = sources.allSatisfy { texts[$0.name] != nil }
        guard haveAll else {
            state.lastError = String(localized: "取れなかったリスト：\(L10n.list(failures))")
            save()
            return .failed(state.lastError ?? "")
        }
        guard changed || rebuild || currentSet() == nil else {
            state.lastError = failures.isEmpty ? nil : String(localized: "取れなかったリスト：\(L10n.list(failures))")
            save()
            return .unchanged
        }

        // 2. 変換する（メインスレッドの外で）
        let inputs = sources.map { BlockerBuild.Input(source: $0, text: texts[$0.name]!) }
        let scope = trustedScope()
        let built: (parts: [String], scriptlets: ScriptletIndex, lists: [BlockerManifest.List])? = await Task.detached(priority: .utility) {
            let output = BlockerBuild.build(inputs, trustedScope: scope)
            guard let parts = try? output.parts.map(BlockerBuild.encode) else { return nil }
            return (parts, output.scriptlets, output.lists)
        }.value
        guard let built, !built.parts.isEmpty else {
            state.lastError = String(localized: "変換できませんでした")
            save()
            return .failed(state.lastError ?? "")
        }

        // 3. 新しい識別子でコンパイルする。1 つでも失敗したら、作ったものを消して前の一式を使い続ける
        // 同じ秒に作り直しても前の一式を上書きしないよう、短い乱数を足す
        let generation = "u" + Self.stamp(now) + "-" + UUID().uuidString.prefix(4).lowercased()
        let manifest = BlockerManifest(converter: FilterConverter.version, generation: generation,
                                       parts: built.parts.indices.map { "rules-\($0 + 1)" }, lists: built.lists, built: now)
        var compiled: [WKContentRuleList] = []
        for (index, json) in built.parts.enumerated() {
            let id = ContentBlocker.identifier(generation: generation, part: manifest.parts[index])
            do {
                guard let list = try await compile(store, id, json) else { throw URLError(.cannotDecodeContentData) }
                compiled.append(list)
            } catch {
                for part in manifest.parts { try? await store.removeContentRuleList(forIdentifier: ContentBlocker.identifier(generation: generation, part: part)) }
                state.lastError = String(localized: "コンパイルできませんでした（\(error.localizedDescription)）")
                save()
                logger.error("コンパイルできない：\(id, privacy: .public) \(String(describing: error), privacy: .public)")
                return .failed(state.lastError ?? "")
            }
        }

        // 4. 目録と索引を書いて入れ替え、元のリストも新しい版にする
        do {
            let fm = FileManager.default
            let next = directory.appending(path: "next", directoryHint: .isDirectory)
            try? fm.removeItem(at: next)
            try fm.createDirectory(at: next, withIntermediateDirectories: true)
            try Self.encoder.encode(manifest).write(to: next.appending(path: "manifest.json"))
            try JSONEncoder().encode(built.scriptlets).write(to: next.appending(path: "\(BlockerManifest.scriptletFile).json"))
            if fm.fileExists(atPath: currentDirectory.path) {
                _ = try fm.replaceItemAt(currentDirectory, withItemAt: next)
            } else {
                try fm.moveItem(at: next, to: currentDirectory)
            }
            try fm.createDirectory(at: rawDirectory, withIntermediateDirectories: true)
            for source in sources {
                try Data(texts[source.name]!.utf8).write(to: rawDirectory.appending(path: "\(source.name).txt"), options: .atomic)
            }
        } catch {
            for part in manifest.parts { try? await store.removeContentRuleList(forIdentifier: ContentBlocker.identifier(generation: generation, part: part)) }
            state.lastError = String(localized: "保存できませんでした")
            save()
            return .failed(state.lastError ?? "")
        }
        state.lists = entries
        state.lastUpdate = now
        state.lastError = failures.isEmpty ? nil : String(localized: "取れなかったリスト：\(L10n.list(failures))")
        save()
        install(manifest, compiled, built.scriptlets)
        logger.notice("広告ブロックのリストを更新した：\(generation, privacy: .public)")
        return .updated(generation)
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.string(from: date)
    }
}
