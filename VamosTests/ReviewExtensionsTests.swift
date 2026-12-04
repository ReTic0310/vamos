import Foundation
import SQLite3
import Testing
import WebKit
@testable import Vamos

/// 2026-12-04 の見直し（拡張機能・Chrome の取り込み・広告ブロックの入・切）で見つけたものの再発防止
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)))
struct ReviewExtensionsTests {
    let passwordService = TestKeychain.service("VamosTests ReviewExt ")

    private static func record(_ scope: ExtensionRecord.Scope, _ profiles: [UUID]) -> ExtensionRecord {
        ExtensionRecord(id: UUID(), name: "T", version: "1", source: .init(kind: .folder, path: "/x"), installedAt: .now,
                        grantedPermissions: [], grantedHosts: [], scope: scope,
                        profiles: Dictionary(uniqueKeysWithValues: profiles.map { ($0.uuidString, ExtensionRecord.ProfileSettings(addedAt: .now)) }))
    }

    // MARK: 記録

    @Test func 控えから始めたときは今ないプロファイルの拡張機能を消さない() throws {
        let fm = FileManager.default
        let state = try ExtensionServiceTests.temp("VamosExtKeep")
        defer { try? fm.removeItem(at: state) }
        let source = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: source) }
        let store = ExtensionStore(stateDirectory: state)
        let lost = UUID(), fresh = UUID()
        let selected = Self.record(.selected, [lost])
        try store.commit(staging: ExtensionStore.stage(source, into: store.directory), record: selected)
        let all = Self.record(.all, [lost])
        try store.commit(staging: ExtensionStore.stage(source, into: store.directory), record: all)

        store.reconcile(profiles: [fresh], dropsMissing: false)
        #expect(store.record(selected.id)?.isInstalled(in: lost) == true, "失ったプロファイルの拡張機能を消した")
        #expect(fm.fileExists(atPath: store.folder(of: selected.id).path(percentEncoded: false)))
        #expect(store.record(all.id)?.isInstalled(in: lost) == true)
        #expect(store.record(all.id)?.isInstalled(in: fresh) == true, "すべてのプロファイルのものが新しいプロファイルに入らない")
    }

    @Test func 欠けた項目と知らない値は既定で読み_読めない1件はほかを道連れにしない() throws {
        let fm = FileManager.default
        let state = try ExtensionServiceTests.temp("VamosExtLossy")
        defer { try? fm.removeItem(at: state) }
        let a = UUID(), b = UUID(), profile = UUID()
        for id in [a, b] {
            let folder = state.appending(path: "Extensions").appending(path: id.uuidString)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: folder.appending(path: "manifest.json"))
        }
        // 記録にないフォルダ（記録を書く前に落ちた）
        let stray = state.appending(path: "Extensions").appending(path: UUID().uuidString)
        try fm.createDirectory(at: stray, withIntermediateDirectories: true)
        let json = """
        { "version": 1, "extensions": [
          { "id": "\(a.uuidString)", "source": { "kind": "folder" }, "scope": "future-scope",
            "profiles": { "\(profile.uuidString)": { "siteAccess": "future-access" } } },
          { "id": "not-a-uuid", "source": { "kind": "folder" } },
          { "id": "\(b.uuidString)", "source": { "kind": "folder" }, "name": "B" }
        ] }
        """
        try Data(json.utf8).write(to: state.appending(path: "extensions.json"))
        let store = ExtensionStore(stateDirectory: state)
        #expect(store.records.map(\.id) == [a, b])
        #expect(store.record(a)?.scope == .selected)
        #expect(store.record(a)?.settings(for: profile)?.siteAccess == .onClick, "知らない値を広いほうで読んだ")
        #expect(store.record(a)?.settings(for: profile)?.enabled == true)
        #expect(store.notice == nil)
        #expect(!fm.fileExists(atPath: stray.path(percentEncoded: false)), "記録にないフォルダが残った")
    }

    @Test func 新しい版の記録は書き換えない() throws {
        let state = try ExtensionServiceTests.temp("VamosExtNewer")
        defer { try? FileManager.default.removeItem(at: state) }
        let json = #"{ "version": 99, "extensions": [], "future": true }"#
        let file = state.appending(path: "extensions.json")
        try Data(json.utf8).write(to: file)
        let store = ExtensionStore(stateDirectory: state)
        #expect(store.isReadOnly)
        store.save()
        #expect(try String(contentsOf: file, encoding: .utf8) == json)
    }

    @Test func 選んだフォルダがリンクでも写したものはリンクでない() throws {
        let fm = FileManager.default
        let state = try ExtensionServiceTests.temp("VamosExtRootLink")
        defer { try? fm.removeItem(at: state) }
        let real = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: real) }
        let link = state.appending(path: "link")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        // 写した先として、リンクそのものは断る
        #expect(throws: ExtensionStore.Failure.self) { try ExtensionStore.validate(link) }
        let staging = try ExtensionStore.stage(link, into: state.appending(path: "Extensions"))
        let values = try staging.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        #expect(values.isSymbolicLink != true)
        #expect(values.isDirectory == true)
        // 元を変えても、写したものは変わらない
        try Data("changed".utf8).write(to: real.appending(path: "c.js"))
        #expect(try String(contentsOf: staging.appending(path: "c.js"), encoding: .utf8) != "changed")
    }

    // MARK: 表示

    @Test func すべてのサイトはWebKitの解釈で決める_名前は1行にして短く() {
        for pattern in ["<all_urls>", "*://*/*", "*://*/", "https://*/", "https://*/foo*"] {
            #expect(ExtensionService.isAllSites(pattern), "\(pattern)")
        }
        for pattern in ["https://example.com/*", "*://*.youtube.com/*"] {
            #expect(!ExtensionService.isAllSites(pattern), "\(pattern)")
        }
        let name = ExtensionService.safeName("Vamos\n\nシステム\u{202E}" + String(repeating: "x", count: 80))
        #expect(!name.contains("\n"))
        #expect(!name.contains("\u{202E}"))
        #expect(name.count <= 41)
        #expect(ExtensionService.safeName(nil) == "?")
    }

    // MARK: Chrome の取り込み

    @Test func 拡大率はふつうの区画を先に読む_大きすぎるファイルは読まない() throws {
        let preferences: [String: Any] = ["partition": ["per_host_zoom_levels": [
            "zz-app": ["a.example": 2.0],
            "x": ["a.example": 1.0, "b.example": -1.0],
        ]]]
        let zoom = ChromeImport.zoom(preferences)
        #expect(zoom["a.example"] == 1.2)
        #expect(zoom["b.example"] != nil)

        let dir = try ExtensionServiceTests.temp("VamosChromeRead")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "Bookmarks")
        try Data(count: 100).write(to: file)
        #expect(ChromeImport.read(file, limit: 99) == nil)
        #expect(ChromeImport.read(file, limit: 100)?.count == 100)
        #expect(ChromeImport.read(dir) == nil, "フォルダを読んだ")
    }

    @Test func 履歴のurlsが表でなければ読まない() throws {
        let folder = try ExtensionServiceTests.temp("VamosHistoryView")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "History")
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
        let schema = """
        CREATE TABLE real_urls(url TEXT, title TEXT, visit_count INTEGER, typed_count INTEGER, last_visit_time INTEGER, hidden INTEGER);
        INSERT INTO real_urls VALUES ('https://a.example/', 'A', 1, 0, 99999999999999999, 0);
        CREATE VIEW urls AS SELECT * FROM real_urls;
        """
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        #expect(ArcHistory.read(file, since: .distantPast).isEmpty)
    }

    // MARK: 動かす

    @Test func ほかのプロファイルのタブは見せず_コントローラのないプロファイルから外しても残らない() async throws {
        let fm = FileManager.default
        let directory = try ExtensionServiceTests.temp("VamosExtReview")
        defer { try? fm.removeItem(at: directory) }
        let source = try ExtensionWebKitTests.makeExtension()
        defer { try? fm.removeItem(at: source) }
        let stores = ExtensionServiceTests.Stores()
        let session = AppSession(directory: directory, dataStores: stores.access, passwordService: passwordService)
        let service = session.extensions
        let first = session.browser.state.profiles[0].id
        let second = session.browser.createProfile(name: "Other")
        let secondSpace = session.browser.createSpace(name: "O", color: "#336699", profileID: second)
        let firstSpace = try #require(session.browser.state.spaces.first { $0.profileID == first }).id

        let candidate = try await service.prepare(folder: source, source: .init(kind: .folder))
        let id = try await service.install(candidate, scope: .all, profiles: [])
        let firstTab = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true, spaceID: firstSpace)
        let otherTab = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true, spaceID: secondSpace)
        _ = session.runtime.view(for: firstTab)
        _ = session.runtime.view(for: otherTab)
        let context = try #require(service.context(id, profileID: first))
        #expect(service.belongs(firstTab, to: context))
        #expect(!service.belongs(otherTab, to: context), "ほかのプロファイルのタブがその文脈のものになった")
        let adapter = service.tab(otherTab)
        #expect(adapter.url(for: context) == nil, "ほかのプロファイルのタブの URL が見えた")
        #expect(adapter.webView(for: context) == nil)

        // タブを開いていない（コントローラのない）プロファイルから外す：データを消すために読み込み直して、そのまま残さない
        let third = session.browser.createProfile(name: "Third")
        #expect(service.store.record(id)?.isInstalled(in: third) == true)
        await service.remove(id, from: third)
        #expect(service.context(id, profileID: third) == nil, "外したのに読み込んだまま")
        await service.remove(id, from: second)
        #expect(service.context(id, profileID: second) == nil, "外したのに読み込んだまま")
        #expect(service.store.record(id)?.isInstalled(in: second) == false)
        #expect(service.store.record(id)?.scope == .selected)
        await service.remove(id, from: first)
        #expect(service.store.record(id) == nil)
        await stores.removeAll()
    }

    @Test func 広告ブロックを切っても拡張機能などほかの規則は外さない() async throws {
        let fm = FileManager.default
        let rules = try ExtensionServiceTests.temp("VamosReviewRules")
        defer { try? fm.removeItem(at: rules) }
        let directory = try ExtensionServiceTests.temp("VamosReviewBlocker")
        defer { try? fm.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        let ruleStore = try #require(WKContentRuleListStore(url: rules))
        await session.runtime.blocker.load(store: ruleStore)
        let foreign = try await ruleStore.compileContentRuleList(forIdentifier: "foreign",
            encodedContentRuleList: ##"[{"trigger":{"url-filter":".*"},"action":{"type":"css-display-none","selector":"#foreign"}}]"##)
        let id = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: id))
        let controller = view.webView.configuration.userContentController
        controller.add(try #require(foreign))
        session.runtime.refreshBlocker(reload: false)
        session.browser.updateSettings { $0.contentBlocker = false }
        #expect(!session.runtime.blocker.isApplied(to: controller))
        view.webView.loadHTMLString("<div id='foreign'>x</div>", baseURL: URL(string: "https://rules.example/")!)
        _ = await waitUntil(timeout: .seconds(30)) { !view.webView.isLoading && view.webView.url?.host() == "rules.example" }
        let display = try await view.webView.evaluateJavaScript("getComputedStyle(document.getElementById('foreign')).display") as? String
        #expect(display == "none", "ほかの規則まで外れた：\(display ?? "nil")")
        session.browser.updateSettings { $0.contentBlocker = true }
        try? await ruleStore.removeContentRuleList(forIdentifier: "foreign")
    }
}
