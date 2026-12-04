import Foundation
import Testing
import WebKit
@testable import Vamos

/// 広告ブロックの全体の入・切（設定。9.10、拡張機能の設計書 12.1）
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct BlockerSwitchTests {
    let passwordService = TestKeychain.service("VamosTests BlockerSwitch ")

    @Test func 前の版の設定は広告ブロックを使う() throws {
        let data = Data(#"{ "searchEngine": "google", "suggestions": true, "sidebarWidth": 240, "sidebarPinned": true }"#.utf8)
        #expect(try JSONDecoder().decode(Settings.self, from: data).contentBlocker)
        var settings = Settings.default
        settings.contentBlocker = false
        let round = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
        #expect(!round.contentBlocker)
    }

    @Test func 切るとふだんとプライベートのタブから外れ入れると戻る() async throws {
        let rules = FileManager.default.temporaryDirectory.appending(path: "VamosBlockerSwitchRules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rules) }
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosBlockerSwitch-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: passwordService)
        await session.runtime.blocker.load(store: WKContentRuleListStore(url: rules))
        #expect(!session.runtime.blocker.ruleLists.isEmpty)
        let id = session.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: id))
        view.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://news.example/")!)
        _ = await waitUntil(timeout: .seconds(45)) { !view.webView.isLoading && view.webView.url?.host() == "news.example" }
        let controller = view.webView.configuration.userContentController
        session.runtime.refreshBlocker(reload: false)
        #expect(session.runtime.blocker.isApplied(to: controller))
        let priv = PrivateSession(main: session.runtime, iconDirectory: directory, passwordProfileID: { nil })
        let pid = priv.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let pview = try #require(priv.runtime.view(for: pid))
        pview.webView.loadHTMLString("<p>y</p>", baseURL: URL(string: "https://other.example/")!)
        _ = await waitUntil(timeout: .seconds(45)) { !pview.webView.isLoading && pview.webView.url?.host() == "other.example" }
        priv.runtime.refreshBlocker(reload: false)
        #expect(session.runtime.blocker.isApplied(to: pview.webView.configuration.userContentController))

        session.browser.updateSettings { $0.contentBlocker = false }
        #expect(!session.runtime.blocker.isEnabled)
        #expect(!session.runtime.blocker.isApplied(to: controller), "切ってもふだんのタブに残った")
        #expect(!session.runtime.blocker.isApplied(to: pview.webView.configuration.userContentController), "切ってもプライベートのタブに残った")
        #expect(!controller.userScripts.contains(where: AdScriptlets.isOurs), "スクリプトレットが残った")

        session.browser.updateSettings { $0.contentBlocker = true }
        #expect(session.runtime.blocker.isApplied(to: controller), "入れ直しても戻らない")
        #expect(session.runtime.blocker.isApplied(to: pview.webView.configuration.userContentController))
    }
}
