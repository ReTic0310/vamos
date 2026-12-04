import AppKit
import SwiftUI
import Testing
import WebKit
@testable import Vamos

/// 拡張機能の画面（URL バー・一覧・管理の画面・確認）を、画面に出さずに組み立てて確かめる。
/// 描いた絵は一時フォルダの `VamosRender/` に書く（見た目の確認用）
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)))
final class ExtensionsUITests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosExtUI-\(UUID().uuidString)")
    let service = TestKeychain.service("VamosTests ExtUI ")
    let session: AppSession
    let manager: WindowManager
    static let renders = FileManager.default.temporaryDirectory.appending(path: "VamosRender", directoryHint: .isDirectory)

    init() {
        session = AppSession(directory: directory, dataStores: .memory, passwordService: service)
        manager = WindowManager(session: session, favicons: FaviconStore(directory: directory.appending(path: "icons")))
        manager.showsWindows = false
        manager.restoreWindows()
    }

    isolated deinit {
        manager.isTerminating = true
        for controller in manager.controllers { controller.window?.close() }
        session.runtime.discard(session.browser.state.spaces.flatMap { $0.tabs.map(\.id) }, removeSavedState: true)
        try? FileManager.default.removeItem(at: directory)
        PasswordStore.removeAllKeychainItems(service: service)
    }

    @discardableResult
    static func render(_ view: NSView, _ name: String) -> URL? {
        // 画面に出さないウインドウに載せて、明るい見た目で描く（ウインドウの外では AppKit の部品が描かれない）
        var holder: NSWindow?
        if view.window == nil {
            let window = NSWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .aqua)
            window.backgroundColor = .windowBackgroundColor
            window.isReleasedWhenClosed = false
            window.contentView = view
            holder = window
        }
        defer { holder?.contentView = nil; holder?.close() }
        view.appearance = NSAppearance(named: .aqua)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)
        let url = renders.appending(path: "\(name).png")
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        return url
    }

    private func install(scope: ExtensionRecord.Scope = .all) async throws -> UUID {
        let source = try ExtensionWebKitTests.makeExtension()
        defer { try? FileManager.default.removeItem(at: source) }
        let ext = session.extensions
        let candidate = try await ext.prepare(folder: source, source: .init(kind: .folder, path: "/Users/test/MyExtension"))
        return try await ext.install(candidate, scope: scope, profiles: [session.browser.state.profiles[0].id])
    }

    // MARK: URL バー

    @Test func 拡張機能がなければURLバーは5時17分以前と同じ並び() {
        let bar = URLBar()
        bar.frame = NSRect(x: 0, y: 0, width: 700, height: 36)
        bar.showExtensions(pinned: [], hasAny: false)
        bar.showZoom(1.25)
        bar.showTranslate(true, translated: false)
        bar.layoutSubtreeIfNeeded()
        let visible = bar.trailingItems.filter { !$0.isHidden }
        #expect(visible.map { ObjectIdentifier($0) } == [ObjectIdentifier(bar.zoomBadgeView), ObjectIdentifier(bar.translateButton)],
                "拡張機能がないのに右の列に何か出ている：\(visible)")
        Self.render(bar, "urlbar-none")
    }

    @Test func 固定したものは翻訳の右_パズルは右端() {
        let bar = URLBar()
        bar.frame = NSRect(x: 0, y: 0, width: 700, height: 36)
        let items = (0..<2).map { i in
            ExtensionItem(id: UUID(), name: "Ext \(i)", icon: nil, badge: i == 0 ? "12" : "", enabled: true, pinned: true,
                          active: true, hasOptions: false, siteAccess: .requested)
        }
        bar.showExtensions(pinned: items, hasAny: true)
        bar.showTranslate(true, translated: false)
        bar.showZoom(1.1)
        bar.layoutSubtreeIfNeeded()
        let translate = bar.translateButton.convert(bar.translateButton.bounds, to: bar)
        let zoom = bar.zoomBadgeView.convert(bar.zoomBadgeView.bounds, to: bar)
        let buttons = bar.trailingItems.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews).map { $0.convert($0.bounds, to: bar) }
        let puzzle = try! #require(bar.trailingItems.last)
        let puzzleFrame = puzzle.convert(puzzle.bounds, to: bar)
        #expect(buttons.count == 2)
        #expect(zoom.maxX <= translate.minX, "拡大率が翻訳の左にない")
        #expect(buttons.allSatisfy { $0.minX >= translate.maxX }, "固定した拡張機能が翻訳の右にない")
        #expect(buttons.allSatisfy { $0.maxX <= puzzleFrame.minX }, "パズルが右端にない")
        #expect(puzzleFrame.maxX <= bar.bounds.maxX)
        #expect(!puzzle.isHidden)
        // 長い URL でも右の列は潰れない
        bar.frame.size.width = 360
        bar.layoutSubtreeIfNeeded()
        #expect(buttons.count == 2 && puzzle.convert(puzzle.bounds, to: bar).width >= 20)
        Self.render(bar, "urlbar-pinned")
    }

    @Test func 入れるとパズルが出て_外すと消える() async throws {
        let controller = try #require(manager.controllers.first)
        controller.window?.setContentSize(NSSize(width: 1100, height: 700))
        controller.updateExtensions()
        #expect(!controller.showsExtensionsButton, "拡張機能がないのにパズルが出ている")
        let id = try await install()
        controller.updateExtensions()
        #expect(controller.showsExtensionsButton, "入れてもパズルが出ない")
        if let content = controller.window?.contentView { Self.render(content, "window-with-extension") }
        let profile = session.browser.state.profiles[0].id
        await session.extensions.remove(id, from: profile)
        controller.updateExtensions()
        #expect(!controller.showsExtensionsButton, "外してもパズルが残った")
    }

    // MARK: 一覧・管理の画面・確認

    @Test func 一覧と管理の画面と確認を描ける() async throws {
        let id = try await install()
        let profile = session.browser.state.profiles[0].id
        let menu = ExtensionsMenuModel()
        menu.items = [ExtensionItem(id: id, name: "Vamos Test", icon: nil, badge: "3", enabled: true, pinned: true, active: true, hasOptions: true, siteAccess: .requested),
                      ExtensionItem(id: UUID(), name: "Another extension with a very long name that should truncate", icon: nil, badge: "",
                                    enabled: true, pinned: false, active: false, hasOptions: false, siteAccess: .onClick)]
        let menuView = NSHostingView(rootView: ExtensionsMenuView(model: menu))
        menuView.frame = NSRect(origin: .zero, size: menuView.fittingSize)
        #expect(menuView.fittingSize.width == 300)
        Self.render(menuView, "menu")

        let model = ExtensionsManagerModel(service: session.extensions, browser: session.browser, profileID: profile)
        #expect(model.cards.map(\.id) == [id])
        #expect(model.cards.first?.scope == .all)
        #expect(model.cards.first?.abilities.isEmpty == false)
        let managerView = NSHostingView(rootView: ExtensionsManagerView(model: model))
        managerView.frame = NSRect(x: 0, y: 0, width: 760, height: 540)
        Self.render(managerView, "manager")

        let card = try #require(model.cards.first)
        let details = NSHostingView(rootView: ExtensionDetailsView(card: card, model: model))
        details.frame = NSRect(origin: .zero, size: details.fittingSize)
        Self.render(details, "details")

        // 入れる前の確認（すべてのサイトを求めるもの）
        let wide = FileManager.default.temporaryDirectory.appending(path: "VamosExtWide-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: wide, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: wide) }
        try Data(#"{"manifest_version":3,"name":"Wide","version":"2.0","description":"d","permissions":["storage","tabs"],"host_permissions":["<all_urls>"]}"#.utf8)
            .write(to: wide.appending(path: "manifest.json"))
        let candidate = try await session.extensions.prepare(folder: wide, source: .init(kind: .folder))
        model.pending = .init(candidates: [candidate], profiles: [profile])
        let sheet = NSHostingView(rootView: InstallSheet(model: model))
        sheet.frame = NSRect(origin: .zero, size: sheet.fittingSize)
        Self.render(sheet, "install")
        // 閉じたら写しを消す
        #expect(FileManager.default.fileExists(atPath: candidate.staging.path(percentEncoded: false)))
        model.cancelPending()
        #expect(!FileManager.default.fileExists(atPath: candidate.staging.path(percentEncoded: false)), "キャンセルしても写しが残った")

        model.editProfiles(id)
        let profiles = NSHostingView(rootView: ProfilesSheetView(model: model))
        profiles.frame = NSRect(origin: .zero, size: profiles.fittingSize)
        Self.render(profiles, "profiles")
        model.profilesSheet = nil
        await session.extensions.remove(id, from: profile)
    }
}
