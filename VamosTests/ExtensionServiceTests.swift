import Foundation
import Testing
import WebKit
@testable import Vamos

/// 拡張機能の入れる・プロファイルごと・外す（拡張機能の設計書 7 章・10 章・14 章）
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)))
struct ExtensionServiceTests {
    let passwordService = TestKeychain.service("VamosTests Extensions ")

    static func temp(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - ファイルの確かめ（10.2）

    @Test func manifestのないフォルダとリンクを含むフォルダは入れない() throws {
        let fm = FileManager.default
        let empty = try Self.temp("VamosExtEmpty")
        defer { try? fm.removeItem(at: empty) }
        #expect(throws: ExtensionStore.Failure.noManifest) { try ExtensionStore.validate(empty) }

        let linked = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: linked) }
        try fm.createSymbolicLink(at: linked.appending(path: "secret"), withDestinationURL: URL(fileURLWithPath: NSHomeDirectory()))
        #expect(throws: ExtensionStore.Failure.link("secret")) { try ExtensionStore.validate(linked) }

        // manifest.json そのものがリンク
        let manifestLink = try Self.temp("VamosExtManifestLink")
        defer { try? fm.removeItem(at: manifestLink) }
        let real = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: real) }
        try fm.createSymbolicLink(at: manifestLink.appending(path: "manifest.json"), withDestinationURL: real.appending(path: "manifest.json"))
        #expect(throws: ExtensionStore.Failure.noManifest) { try ExtensionStore.validate(manifestLink) }

        let big = try Self.temp("VamosExtBigManifest")
        defer { try? fm.removeItem(at: big) }
        try Data(count: ExtensionStore.maxManifestBytes + 1).write(to: big.appending(path: "manifest.json"))
        #expect(throws: ExtensionStore.Failure.manifestTooLarge) { try ExtensionStore.validate(big) }

        let ok = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: ok) }
        try ExtensionStore.validate(ok)
    }

    @Test func 写しは記録の場所の中に作り_途中の写しは次の起動で消える() throws {
        let fm = FileManager.default
        let state = try Self.temp("VamosExtState")
        defer { try? fm.removeItem(at: state) }
        let source = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: source) }
        let store = ExtensionStore(stateDirectory: state)
        let staging = try ExtensionStore.stage(source, into: store.directory)
        #expect(staging.deletingLastPathComponent().standardizedFileURL == store.directory.standardizedFileURL)
        #expect(fm.fileExists(atPath: staging.appending(path: "c.js").path(percentEncoded: false)))
        // 入れる途中で落ちた
        _ = ExtensionStore(stateDirectory: state)
        #expect(!fm.fileExists(atPath: staging.path(percentEncoded: false)), "途中の写しが残った")
    }

    @Test func すべてのプロファイルのものは新しいプロファイルにも入り_最後のプロファイルから外すとファイルも消える() throws {
        let fm = FileManager.default
        let state = try Self.temp("VamosExtReconcile")
        defer { try? fm.removeItem(at: state) }
        let source = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: source) }
        let store = ExtensionStore(stateDirectory: state)
        let a = UUID(), b = UUID(), c = UUID()
        func record(_ scope: ExtensionRecord.Scope, _ profiles: [UUID]) -> ExtensionRecord {
            ExtensionRecord(id: UUID(), name: "T", version: "1", source: .init(kind: .folder, path: "/x"), installedAt: .now,
                            grantedPermissions: [], grantedHosts: [], scope: scope,
                            profiles: Dictionary(uniqueKeysWithValues: profiles.map { ($0.uuidString, ExtensionRecord.ProfileSettings(addedAt: .now)) }))
        }
        let all = record(.all, [a, b])
        try store.commit(staging: ExtensionStore.stage(source, into: store.directory), record: all)
        let some = record(.selected, [a])
        try store.commit(staging: ExtensionStore.stage(source, into: store.directory), record: some)

        // プロファイル c を作り、b を消した
        store.reconcile(profiles: [a, c])
        #expect(Set(store.record(all.id)!.profiles.keys) == [a.uuidString, c.uuidString])
        #expect(Set(store.record(some.id)!.profiles.keys) == [a.uuidString])

        // 「すべて」から 1 つ外すと「選んだものだけ」に変わり、あとで作るプロファイルには入らない
        store.remove(all.id, from: c)
        #expect(store.record(all.id)?.scope == .selected)
        store.reconcile(profiles: [a, b])
        #expect(Set(store.record(all.id)!.profiles.keys) == [a.uuidString])

        // 使うプロファイルを決め直す：外れたものを返す
        let removed = store.setProfiles(some.id, scope: .selected, selected: [b], allProfiles: [a, b])
        #expect(removed == [a])

        // 最後のプロファイルから外すと、記録とファイルが消える
        store.remove(all.id, from: a)
        #expect(store.record(all.id) == nil)
        #expect(!fm.fileExists(atPath: store.folder(of: all.id).path(percentEncoded: false)))
        // 保存したものを読み直しても同じ
        let reread = ExtensionStore(stateDirectory: state)
        #expect(reread.records.map(\.id) == [some.id])
        #expect(Set(reread.record(some.id)!.profiles.keys) == [b.uuidString])
    }

    @Test func 壊れた記録は脇へ移して拡張機能なしで始める() throws {
        let state = try Self.temp("VamosExtBroken")
        defer { try? FileManager.default.removeItem(at: state) }
        try Data("{ broken".utf8).write(to: state.appending(path: "extensions.json"))
        let store = ExtensionStore(stateDirectory: state)
        #expect(store.records.isEmpty)
        #expect(store.notice != nil)
    }

    // MARK: - 動かす（14 章）

    /// ふだんのタブと同じく残すデータストアを使う（データを残さないものには WebKit が差し込まない）。終わったら消す
    @MainActor final class Stores {
        var made: [UUID] = []
        var access: TabRuntime.DataStoreAccess {
            TabRuntime.DataStoreAccess(make: { [self] id in made.append(id); return WKWebsiteDataStore(forIdentifier: id) },
                                       remove: { id in try await WKWebsiteDataStore.remove(forIdentifier: id) })
        }

        func removeAll() async {
            for id in Set(made) { await ExtensionWebKitTests.removeStore(id) }
        }
    }

    private func open(_ session: AppSession, _ url: String, space: UUID) async throws -> WKWebView {
        let id = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true, spaceID: space)
        let view = try #require(session.runtime.view(for: id))
        view.webView.loadHTMLString("<p>page</p>", baseURL: URL(string: url)!)
        _ = await waitUntil(timeout: .seconds(30)) { !view.webView.isLoading && view.webView.url?.host() == URL(string: url)!.host() }
        return view.webView
    }

    @Test func 入れたプロファイルのタブだけで動き_プライベートでは動かず_外すと消える() async throws {
        let fm = FileManager.default
        let directory = try Self.temp("VamosExtSession")
        defer { try? fm.removeItem(at: directory) }
        let source = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: source) }
        let stores = Stores()
        let session = AppSession(directory: directory, dataStores: stores.access, passwordService: passwordService)
        let service = session.extensions
        let first = session.browser.state.profiles[0].id
        let second = session.browser.createProfile(name: "Other")
        let secondSpace = session.browser.createSpace(name: "O", color: "#336699", profileID: second)
        let firstSpace = try #require(session.browser.state.spaces.first { $0.profileID == first }).id
        await service.start()

        let candidate = try await service.prepare(folder: source, source: .init(kind: .folder, path: source.path(percentEncoded: false)))
        let id = try await service.install(candidate, scope: .selected, profiles: [first])
        #expect(service.store.record(id)?.isInstalled(in: first) == true)
        #expect(service.store.record(id)?.isInstalled(in: second) == false)
        #expect(service.store.record(id)?.grantedHosts == ["https://allowed.example/*"])

        let page1 = try await open(session, "https://allowed.example/a", space: firstSpace)
        let ran = await waitUntil(timeout: .seconds(20)) { await ExtensionWebKitTests.attribute(page1, "vamosExt") == "ran" }
        #expect(ran, "入れたプロファイルで動かない")
        // 拡張機能のスクリプトから、Vamos の受け口は見えない
        #expect(await ExtensionWebKitTests.attribute(page1, "vamosHandlers") == "none")

        let page2 = try await open(session, "https://allowed.example/b", space: secondSpace)
        try await Task.sleep(for: .seconds(2))
        #expect(await ExtensionWebKitTests.attribute(page2, "vamosExt") == nil, "入れていないプロファイルで動いた")

        let priv = PrivateSession(main: session.runtime, iconDirectory: directory, passwordProfileID: { nil })
        let pid = priv.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let pview = try #require(priv.runtime.view(for: pid))
        #expect(pview.webView.configuration.webExtensionController == nil, "プライベートのタブにコントローラが付いた")

        // 切ると次のページから動かない
        service.setEnabled(id, false, profileID: first)
        #expect(service.context(id, profileID: first) == nil)
        let page3 = try await open(session, "https://allowed.example/c", space: firstSpace)
        try await Task.sleep(for: .seconds(2))
        #expect(await ExtensionWebKitTests.attribute(page3, "vamosExt") == nil, "切っても動いた")

        // 「すべてのプロファイル」にすると、もう一方でも動く
        service.setEnabled(id, true, profileID: first)
        await service.setProfiles(id, scope: .all, selected: [])
        #expect(service.context(id, profileID: second) != nil)

        // 両方から外すと、記録とファイルが消える
        await service.remove(id, from: first)
        await service.remove(id, from: second)
        #expect(service.store.record(id) == nil)
        #expect(!fm.fileExists(atPath: service.store.folder(of: id).path(percentEncoded: false)))
        #expect(service.context(id, profileID: first) == nil)

        await stores.removeAll()
    }

    @Test func 拡張機能のページをタブの移動先にしない() async throws {
        let fm = FileManager.default
        let directory = try Self.temp("VamosExtNav")
        defer { try? fm.removeItem(at: directory) }
        let source = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: source) }
        let stores = Stores()
        let session = AppSession(directory: directory, dataStores: stores.access, passwordService: passwordService)
        let service = session.extensions
        let first = session.browser.state.profiles[0].id
        let space = try #require(session.browser.state.spaces.first { $0.profileID == first }).id
        let candidate = try await service.prepare(folder: source, source: .init(kind: .folder))
        let id = try await service.install(candidate, scope: .selected, profiles: [first])
        let page = try await open(session, "https://allowed.example/", space: space)
        let target = ExtensionService.baseURL(id).appending(path: "c.js")
        _ = try? await page.evaluateJavaScript("location.href = '\(target.absoluteString)'")
        try await Task.sleep(for: .seconds(2))
        #expect(page.url?.scheme != "webkit-extension", "拡張機能のページへ移った：\(page.url?.absoluteString ?? "")")
        await service.remove(id, from: first)
        await stores.removeAll()
    }
}
