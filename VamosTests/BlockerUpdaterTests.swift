import Foundation
import Testing
import WebKit
@testable import Vamos

/// リストの自動更新（9.10）。通信は偽のサーバー、置き場所と WebKit の保存はテスト用の一時フォルダ
@MainActor
struct BlockerUpdaterTests {
    /// 決めた応答を返す。受けた依頼を覚える
    actor Server {
        struct Reply { var status: Int; var body: String; var etag: String? }
        var replies: [String: Reply] = [:]
        var requests: [URLRequest] = []
        func set(_ name: String, _ reply: Reply) { replies[name] = reply }
        func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
            requests.append(request)
            let name = request.url!.deletingPathExtension().lastPathComponent
            guard let reply = replies[name] else { throw URLError(.cannotConnectToHost) }
            if let etag = reply.etag, request.value(forHTTPHeaderField: "If-None-Match") == etag {
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: nil, headerFields: nil)!)
            }
            let headers = reply.etag.map { ["ETag": $0] } ?? [:]
            return (Data(reply.body.utf8), HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: headers)!)
        }
    }

    static let sources = [
        FilterSource(name: "a", url: URL(string: "https://lists.invalid/a.txt")!, trusted: false),
        FilterSource(name: "b", url: URL(string: "https://lists.invalid/b.txt")!, trusted: true),
    ]

    /// 本物らしい大きさのリスト（小さすぎると壊れたとみなす）
    static func list(_ version: String, _ rules: [String]) -> String {
        (["[Adblock Plus 2.0]", "! Title: test", "! Version: \(version)"] + rules + (0..<60).map { "! padding line \($0) ----------" }).joined(separator: "\n")
    }

    struct Env {
        let directory: URL
        let store: WKContentRuleListStore
        let server = Server()
        @MainActor func updater() -> BlockerUpdater {
            let server = self.server
            return BlockerUpdater(directory: directory.appending(path: "Blocker"), sources: BlockerUpdaterTests.sources) { try await server.respond($0) }
        }
        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }

    func makeEnv() throws -> Env {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosUpdater-\(UUID().uuidString)")
        let rules = directory.appending(path: "rules")
        try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: true)
        return Env(directory: directory, store: WKContentRuleListStore(url: rules))
    }

    @Test func 取り直して入れ替え_1日に1回_ETagを使う() async throws {
        let env = try makeEnv()
        defer { env.cleanUp() }
        await env.server.set("a", .init(status: 200, body: Self.list("1", ["||ads.example^", "##.banner-ad"]), etag: "\"a1\""))
        await env.server.set("b", .init(status: 200, body: Self.list("1", ["example.com##+js(set, x, true)"]), etag: "\"b1\""))
        let updater = env.updater()
        var installed: BlockerManifest?
        let first = await updater.update(force: false, store: env.store) { manifest, lists, index in
            installed = manifest
            #expect(lists.count == manifest.parts.count)
            #expect(!index.calls(for: "example.com").isEmpty)
        }
        guard case .updated(let generation) = first else { Issue.record("更新されない：\(first)"); return }
        #expect(installed?.generation == generation)
        #expect(installed?.lists.map(\.version) == ["1", "1"])
        #expect(updater.currentSet()?.manifest.generation == generation)
        let ids = Set(await env.store.availableIdentifiers() ?? [])
        #expect(ids == Set(installed!.parts.map { ContentBlocker.identifier(generation: generation, part: $0) }))

        // 1 日たっていなければ取りに行かない
        #expect(await updater.update(force: false, store: env.store) { _, _, _ in Issue.record("入れ替えない") } == .skipped)
        // 「今すぐ」：ETag を送り、304 なら作り直さない
        #expect(await updater.update(force: true, store: env.store) { _, _, _ in Issue.record("入れ替えない") } == .unchanged)
        let last = await env.server.requests.suffix(2)
        #expect(last.map { $0.value(forHTTPHeaderField: "If-None-Match") } == ["\"a1\"", "\"b1\""])
        // 1 日たてば取りに行く
        #expect(await updater.update(force: false, store: env.store, now: Date().addingTimeInterval(25 * 3600)) { _, _, _ in } == .unchanged)
    }

    @Test func 失敗や切れた本文では前の一式を使い続ける() async throws {
        let env = try makeEnv()
        defer { env.cleanUp() }
        let goodA = Self.list("1", ["||ads.example^"])
        await env.server.set("a", .init(status: 200, body: goodA, etag: nil))
        await env.server.set("b", .init(status: 200, body: Self.list("1", ["||track.example^"]), etag: nil))
        let updater = env.updater()
        guard case .updated(let generation) = await updater.update(force: true, store: env.store, install: { _, _, _ in }) else {
            Issue.record("最初の更新ができない"); return
        }
        let rawA = env.directory.appending(path: "Blocker/raw/a.txt")

        // 途中で切れた本文・HTML のエラーページ・サーバーの失敗：前の本文を使い、入れ替えない
        await env.server.set("a", .init(status: 200, body: String(goodA.prefix(300)), etag: nil))
        await env.server.set("b", .init(status: 200, body: "<!DOCTYPE html><html><body>503</body></html>" + String(repeating: " ", count: 2000), etag: nil))
        #expect(await updater.update(force: true, store: env.store) { _, _, _ in Issue.record("入れ替えない") } == .unchanged)
        #expect(updater.state.lastError?.contains("a") == true)
        await env.server.set("a", .init(status: 500, body: "", etag: nil))
        #expect(await updater.update(force: true, store: env.store) { _, _, _ in Issue.record("入れ替えない") } == .unchanged)
        #expect(updater.currentSet()?.manifest.generation == generation)
        #expect(try String(contentsOf: rawA, encoding: .utf8) == goodA)

        // 新しい本文でも、コンパイルできなければ入れ替えず、作りかけの規則を残さない
        await env.server.set("a", .init(status: 200, body: Self.list("2", ["||ads2.example^"]), etag: nil))
        await env.server.set("b", .init(status: 200, body: Self.list("2", ["||track2.example^"]), etag: nil))
        updater.compile = { _, _, _ in throw URLError(.cannotDecodeContentData) }
        let failed = await updater.update(force: true, store: env.store) { _, _, _ in Issue.record("入れ替えない") }
        guard case .failed = failed else { Issue.record("失敗にならない：\(failed)"); return }
        #expect(updater.currentSet()?.manifest.generation == generation)
        #expect(try String(contentsOf: rawA, encoding: .utf8) == goodA)
        #expect(Set(await env.store.availableIdentifiers() ?? []).allSatisfy { $0.contains(generation) })

        // 直れば入れ替わる
        updater.compile = { store, id, json in try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) }
        guard case .updated(let next) = await updater.update(force: true, store: env.store, install: { _, _, _ in }) else {
            Issue.record("直っても更新されない"); return
        }
        #expect(next != generation)
        #expect(updater.currentSet()?.manifest.lists.first?.version == "2")
    }

    @Test func 初めてで取れなければ何も作らない() async throws {
        let env = try makeEnv()
        defer { env.cleanUp() }
        await env.server.set("a", .init(status: 200, body: Self.list("1", ["||ads.example^"]), etag: nil))
        let updater = env.updater()
        let outcome = await updater.update(force: true, store: env.store) { _, _, _ in Issue.record("入れ替えない") }
        guard case .failed = outcome else { Issue.record("失敗にならない：\(outcome)"); return }
        #expect(updater.currentSet() == nil)
        #expect(updater.state.lastCheck != nil)
    }

    /// 更新した一式は、次の起動で同梱の版より先に使う（コンパイルし直さない）
    @Test func 更新した一式を次の起動で使う() async throws {
        let env = try makeEnv()
        defer { env.cleanUp() }
        await env.server.set("a", .init(status: 200, body: Self.list("9", ["||ads.example^"]), etag: nil))
        await env.server.set("b", .init(status: 200, body: Self.list("9", ["site.test##+js(set, flag, true)"]), etag: nil))
        let server = env.server
        let blocker = ContentBlocker(directory: env.directory.appending(path: "Blocker"))
        blocker.updater?.sources = Self.sources
        blocker.updater?.fetch = { try await server.respond($0) }
        await blocker.load(store: env.store)
        #expect(blocker.manifest?.generation.hasPrefix("b") == true)
        let outcome = await blocker.updateLists(force: true)
        guard case .updated(let generation) = outcome else { Issue.record("更新されない：\(outcome)"); return }
        #expect(blocker.manifest?.generation == generation)
        #expect(blocker.ruleLists.count == blocker.manifest?.parts.count)
        #expect(blocker.scriptlets.calls(for: "site.test").count == 1)
        // 同梱の版の規則は消える（使う場所は一式ぶん）
        _ = await waitUntil { (await env.store.availableIdentifiers() ?? []).allSatisfy { $0.contains(generation) } }

        let next = ContentBlocker(directory: env.directory.appending(path: "Blocker"))
        await next.load(store: env.store)
        #expect(next.manifest?.generation == generation)
        #expect(next.ruleLists.count == next.manifest?.parts.count)
    }
}
