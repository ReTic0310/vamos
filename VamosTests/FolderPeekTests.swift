import AppKit
import Testing
@testable import Vamos

/// 閉じたフォルダに少し載せると、サイドバーの右に中身の一覧を出す（9.1）
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
final class FolderPeekTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosPeek-\(UUID().uuidString)")
    let browser: Browser
    let folder = UUID()
    let inner = UUID()
    let tabs = [UUID(), UUID(), UUID()]
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 640))
    let anchor = NSView(frame: NSRect(x: 8, y: 500, width: 240, height: 32))

    init() {
        FolderPeekController.delay = .milliseconds(40)
        FolderPeekController.switchDelay = .milliseconds(20)
        FolderPeekController.grace = .milliseconds(40)
        let old = Date(timeIntervalSinceNow: -86400 * 200)
        let folderID = folder, innerID = inner
        let ids = tabs
        func tab(_ i: Int, _ url: String, _ title: String) -> Node {
            .tab(Tab(id: ids[i], url: URL(string: url)!, title: title, customTitle: nil, savedURL: URL(string: url)!, lastActiveAt: old))
        }
        var state = BrowserState.initial()
        state.spaces[0].pinned = [.folder(Folder(id: folderID, name: "まいくらばど", isOpen: false, children: [
            tab(0, "https://docs.example/a", "まいばどすたっふ - Google ドキュメント"),
            tab(1, "https://github.example/b", "マイスポ！"),
            .folder(Folder(id: innerID, name: "Inner", isOpen: false, children: [tab(2, "https://asana.example/c", "マイクラバドミントングランプリ")])),
        ]))]
        browser = Browser(state: state)
        window.isReleasedWhenClosed = false
        window.contentView = root
        root.addSubview(anchor)
        window.orderBack(nil)
    }

    isolated deinit {
        FolderPeekController.delay = .milliseconds(450)
        FolderPeekController.switchDelay = .milliseconds(150)
        FolderPeekController.grace = .milliseconds(250)
    }

    private func controller() -> FolderPeekController {
        let peek = FolderPeekController(root: root, browser: browser.windowView, favicons: FaviconStore(directory: directory))
        peek.sidebarFrame = { NSRect(x: 0, y: 0, width: 260, height: 640) }
        return peek
    }

    @Test func 中身は入れ子のフォルダの中も並びの順に() throws {
        let items = FolderPeek.items(in: try #require(browser.activeSpace.pinned.folder(folder)))
        #expect(items.map(\.id) == tabs)
        #expect(items.first?.title == "まいばどすたっふ - Google ドキュメント")
    }

    @Test func 少し載せると右に出て_離れると閉じる() async throws {
        let peek = controller()
        peek.folderHovered(folder, anchor: anchor)
        #expect(!peek.isShown, "すぐに出た（通りすがりでも出てしまう）")
        #expect(await waitUntil(timeout: .seconds(3)) { peek.isShown })
        let view = try #require(peek.peek)
        #expect(view.frame.minX >= 260, "サイドバーに重なった")
        #expect(view.frame.maxY >= anchor.frame.maxY - 1 && view.frame.minY >= 0)
        #expect(view.shown.count == 3)
        // 見た目の確認用（明るい表示と暗い表示）
        for (name, look) in [("folder-peek-light", NSAppearance.Name.aqua), ("folder-peek-dark", .darkAqua)] {
            let sample = FolderPeek(folder: try #require(browser.activeSpace.pinned.folder(folder)), favicons: FaviconStore(directory: directory),
                                    appearance: NSAppearance(named: look)!)
            sample.frame = NSRect(origin: .zero, size: sample.preferredSize)
            let holder = NSWindow(contentRect: sample.frame.insetBy(dx: -20, dy: -20), styleMask: [.borderless], backing: .buffered, defer: false)
            holder.isReleasedWhenClosed = false
            holder.appearance = NSAppearance(named: look)
            holder.backgroundColor = look == .aqua ? .white : NSColor(white: 0.12, alpha: 1)
            holder.contentView?.addSubview(sample)
            sample.setFrameOrigin(NSPoint(x: 20, y: 20))
            holder.orderBack(nil)
            sample.layoutSubtreeIfNeeded()
            sample.select(0, scroll: false)
            try? await Task.sleep(for: .milliseconds(100))
            if let content = holder.contentView {
                content.layoutSubtreeIfNeeded()
                content.displayIfNeeded()
                if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
                    content.cacheDisplay(in: content.bounds, to: rep)
                    try? FileManager.default.createDirectory(at: ExtensionsUITests.renders, withIntermediateDirectories: true)
                    try? rep.representation(using: .png, properties: [:])?.write(to: ExtensionsUITests.renders.appending(path: "\(name).png"))
                }
            }
            holder.close()
        }
        // 離れると閉じる。一覧に入っていれば閉じない
        peek.folderHovered(nil, anchor: nil)
        view.onPointer?(true)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(peek.isShown, "一覧へ移る途中で閉じた")
        view.onPointer?(false)
        #expect(await waitUntil(timeout: .seconds(3)) { !peek.isShown })
    }

    @Test func 通りすがりでは出さない_開いたフォルダにも出さない() async throws {
        let peek = controller()
        peek.folderHovered(folder, anchor: anchor)
        peek.folderHovered(nil, anchor: nil)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!peek.isShown)
        browser.setFolderOpen(folder, true)
        peek.show(folder, anchor: anchor)
        #expect(!peek.isShown, "開いているフォルダに出した")
    }

    @Test func 検索で絞り_Returnで開き_Escで閉じる() async throws {
        let peek = controller()
        peek.show(folder, anchor: anchor)
        let view = try #require(peek.peek)
        view.search.stringValue = "マイ"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(view.shown.map(\.id) == [tabs[1], tabs[2]])
        #expect(view.selected == 0, "絞り込んだのに上を選んでいない")
        let editor = NSTextView()
        _ = view.control(view.search, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:)))
        #expect(view.selected == 1)
        view.search.stringValue = "github"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(view.shown.map(\.id) == [tabs[1]], "URL でも探せる")
        view.search.stringValue = "zzz"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        #expect(view.shown.isEmpty)
        view.search.stringValue = "クラ"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        // 検索中はポインタが離れても閉じない
        peek.folderHovered(nil, anchor: nil)
        view.onPointer?(false)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(peek.isShown, "検索中に閉じた")
        _ = view.control(view.search, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(!peek.isShown)
        #expect(browser.selectedTabID == tabs[2], "選んだタブを開いていない")
        peek.show(folder, anchor: anchor)
        let again = try #require(peek.peek)
        _ = again.control(again.search, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        #expect(!peek.isShown)
    }

    @Test func フォルダが開いた_消えた_Spaceを替えたら閉じる() async throws {
        let peek = controller()
        peek.show(folder, anchor: anchor)
        browser.setFolderOpen(folder, true)
        peek.refresh()
        #expect(!peek.isShown)
        browser.setFolderOpen(folder, false)
        peek.show(folder, anchor: anchor)
        let other = browser.createSpace(name: "Other", color: "#e8664a", profileID: browser.state.profiles[0].id)
        browser.switchSpace(other)
        peek.refresh()
        #expect(!peek.isShown)
    }
}
