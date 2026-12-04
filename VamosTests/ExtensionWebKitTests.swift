import Foundation
import Testing
import WebKit
@testable import Vamos

/// 拡張機能の設計書 2 章の【未検証】E-1〜E-4 を、小さな自作の拡張機能で確かめる（WebKit の WKWebExtension そのもの）
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct ExtensionWebKitTests {
    /// 差し込みのスクリプトが、印・保存の回数・Vamos の受け口が見えるかを、ページの <html> の data 属性に書く
    static let contentScript = """
    (async () => {
      const root = document.documentElement;
      root.dataset.vamosExt = 'ran';
      const handlers = (window.webkit && window.webkit.messageHandlers) || {};
      root.dataset.vamosHandlers = ['\(UnsavedInput.handlerName)', '\(PasswordScript.handlerName)', 'vamosTranslate'].filter(n => handlers[n]).join(',') || 'none';
      try {
        const got = await chrome.storage.local.get('n');
        const n = (got.n || 0) + 1;
        await chrome.storage.local.set({ n });
        root.dataset.vamosCount = String(n);
      } catch (e) { root.dataset.vamosCount = 'error:' + e; }
    })();
    """

    static func makeExtension() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VamosExtTest-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifest = """
        { "manifest_version": 3, "name": "Vamos Test", "version": "1.0", "description": "test",
          "permissions": ["storage"], "host_permissions": ["https://allowed.example/*"],
          "content_scripts": [{ "matches": ["https://allowed.example/*"], "js": ["c.js"], "run_at": "document_end" }] }
        """
        try Data(manifest.utf8).write(to: dir.appending(path: "manifest.json"))
        try Data(contentScript.utf8).write(to: dir.appending(path: "c.js"))
        return dir
    }

    /// 権限を与えた文脈を読み込んだコントローラ
    static func controller(_ ext: WKWebExtension, identifier: UUID, contextID: String) throws -> (WKWebExtensionController, WKWebExtensionContext) {
        let controller = WKWebExtensionController(configuration: WKWebExtensionController.Configuration(identifier: identifier))
        let context = WKWebExtensionContext(for: ext)
        context.uniqueIdentifier = contextID
        context.baseURL = URL(string: "webkit-extension://\(contextID.lowercased())/")!
        for permission in ext.requestedPermissions { context.setPermissionStatus(.grantedExplicitly, for: permission) }
        for pattern in ext.requestedPermissionMatchPatterns { context.setPermissionStatus(.grantedExplicitly, for: pattern) }
        try controller.load(context)
        return (controller, context)
    }

    /// ページ。拡張機能はデータを残さない（プライベートの）データストアの Web 表示には差し込まれない（WebKit の決まり。
    /// `hasAccessToPrivateData` が偽のとき【実測 2026-12-04】）ので、ふだんのタブと同じく残すデータストアで作る。
    /// 使ったデータストアは `stores` に足し、試験の終わりに消す
    static func page(_ controller: WKWebExtensionController?, at url: String, store: WKWebsiteDataStore) async throws -> WKWebView {
        let configuration = WebViewSettings.configuration(dataStore: store)
        configuration.webExtensionController = controller
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<p>page</p>", baseURL: URL(string: url)!)
        try await waiter.wait(timeout: .seconds(30))
        return webView
    }

    static func removeStore(_ id: UUID) async {
        try? await WKWebsiteDataStore.remove(forIdentifier: id)
    }

    static func attribute(_ webView: WKWebView, _ name: String) async -> String? {
        try? await webView.evaluateJavaScript("document.documentElement.dataset.\(name) || null") as? String
    }

    @Test func 差し込み_許したサイトだけ_保存が残る_Vamosの受け口は見えない() async throws {
        let dir = try Self.makeExtension()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ext = try await WKWebExtension(resourceBaseURL: dir)
        #expect(ext.errors.isEmpty, "\(ext.errors.map(\.localizedDescription))")
        let identifier = UUID()
        let contextID = UUID().uuidString
        let storeID = UUID()
        var store: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: storeID)
        var (controller, context) = try Self.controller(ext, identifier: identifier, contextID: contextID)

        // E-1：許したサイトに差し込まれる。E-4：Vamos の隔離した世界の受け口は見えない
        let allowed = try await Self.page(controller, at: "https://allowed.example/", store: store!)
        let injected = await waitUntil(timeout: .seconds(15)) { await Self.attribute(allowed, "vamosCount") != nil }
        let marker = await Self.attribute(allowed, "vamosExt")
        let u = URL(string: "https://allowed.example/")!
        #expect(injected, "差し込まれない：\(String(describing: marker)) loaded \(context.isLoaded) errors \(context.errors.map(\.localizedDescription)) inj \(ext.hasInjectedContent) injFor \(context.hasInjectedContent(for: u)) access \(context.hasAccess(to: u)) patterns \(context.currentPermissionMatchPatterns.map(\.string)) perms \(context.currentPermissions.map(\.rawValue)) url \(String(describing: allowed.url))")
        #expect(await Self.attribute(allowed, "vamosCount") == "1")
        #expect(await Self.attribute(allowed, "vamosHandlers") == "none", "拡張機能から Vamos の受け口が見える")
        // 許していないサイトには差し込まれない
        let other = try await Self.page(controller, at: "https://other.example/", store: store!)
        try await Task.sleep(for: .seconds(1))
        #expect(await Self.attribute(other, "vamosExt") == nil)
        // コントローラを付けない Web 表示（Vamos のプライベートのタブ）には差し込まれない
        let plain = try await Self.page(nil, at: "https://allowed.example/", store: store!)
        try await Task.sleep(for: .seconds(1))
        #expect(await Self.attribute(plain, "vamosExt") == nil)
        // コントローラを付けても、データを残さない（プライベートの）データストアには WebKit が差し込まない（二重の守り）
        let ephemeral = try await Self.page(controller, at: "https://allowed.example/", store: .nonPersistent())
        try await Task.sleep(for: .seconds(1))
        #expect(await Self.attribute(ephemeral, "vamosExt") == nil, "プライベートのデータストアに差し込まれた")

        // E-2：作り直しても（アプリの再起動にあたる）、同じ識別子なら storage が残る
        try controller.unload(context)
        (controller, context) = try Self.controller(ext, identifier: identifier, contextID: contextID)
        let again = try await Self.page(controller, at: "https://allowed.example/", store: store!)
        #expect(await waitUntil(timeout: .seconds(15)) { await Self.attribute(again, "vamosCount") != nil })
        #expect(await Self.attribute(again, "vamosCount") == "2", "作り直したら保存が消えた")

        // 後始末：この試験の拡張機能のデータを消す
        let records = await withCheckedContinuation { c in controller.fetchDataRecords(ofTypes: WKWebExtensionController.allExtensionDataTypes) { c.resume(returning: $0) } }
        await withCheckedContinuation { c in controller.removeData(ofTypes: WKWebExtensionController.allExtensionDataTypes, from: records) { c.resume() } }
        try? controller.unload(context)
        for view in [allowed, other, plain, ephemeral, again] { view.removeFromSuperview() }
        store = nil
        await Self.removeStore(storeID)
    }
}
