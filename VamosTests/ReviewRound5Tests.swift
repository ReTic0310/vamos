import AppKit
import Testing
import WebKit
@testable import Vamos

/// 第 5 回のレビュー（⌃Tab・複数ウィンドウ・分割・ショートカットなど）の再現と、直したことの確かめ
@MainActor
struct ReviewRound5Tests {
    private final class Receiver: NSObject {
        var calls: [String] = []
        @objc func zoomIn(_ sender: Any?) { calls.append("zoomIn") }
        @objc func zoomOut(_ sender: Any?) { calls.append("zoomOut") }
        @objc func actualSize(_ sender: Any?) { calls.append("actualSize") }
    }

    private func items(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in [item] + (item.submenu.map(items) ?? []) }
    }

    private func key(_ chars: String, _ ignoring: String, code: UInt16, _ mods: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: code)!
    }

    /// US 配列の ⌘=（⇧ なし）。Safari・Chrome・Arc ではこれで拡大する
    @Test func 拡大は_US配列のCommandイコールで効く() {
        let menu = MainMenu.make()
        let receiver = Receiver()
        for item in items(menu) where [#selector(Receiver.zoomIn(_:)), #selector(Receiver.zoomOut(_:)), #selector(Receiver.actualSize(_:))].contains(item.action) {
            item.target = receiver
        }
        // まず ⌘−（keyCode 27）と ⌘0 が効くことを確かめ、仕組みが動いていることを示す
        _ = menu.performKeyEquivalent(with: key("-", "-", code: 27, .command))
        _ = menu.performKeyEquivalent(with: key("0", "0", code: 29, .command))
        #expect(receiver.calls == ["zoomOut", "actualSize"])
        receiver.calls = []
        // ⌘⇧=（US の +）なら効く
        _ = menu.performKeyEquivalent(with: key("+", "+", code: 24, [.command, .shift]))
        #expect(receiver.calls == ["zoomIn"])
        receiver.calls = []
        let handled = menu.performKeyEquivalent(with: key("=", "=", code: 24, .command))
        #expect(handled)
        #expect(receiver.calls == ["zoomIn"])
    }
    // MARK: 自動アーカイブ：selectTab を通らずに「選択中」から外れたタブ

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func archiveBrowser(_ configure: (inout BrowserState, UUID) -> Void) -> (Browser, Box) {
        var state = BrowserState.initial()
        configure(&state, state.profiles[0].id)
        let b = Browser(state: state)
        let box = Box()
        b.now = { box.clock }
        box.clock = t0
        return (b, box)
    }
    final class Box { var clock = Date() }

    private func url(_ s: String) -> URL { URL(string: "https://\(s).example/")! }

    /// ウィンドウ A で 13 時間読んでいたタブ X。A を閉じると、10 分以内にアーカイブされる
    @Test func ウィンドウを閉じると読んでいたタブがアーカイブされる() {
        let (b, box) = archiveBrowser { _, _ in }
        let a = b.focusedWindowID!
        let x = b.openTab(url: url("x"), origin: .user, select: true)
        let w2 = b.openWindow()
        _ = b.openTab(url: url("y"), origin: .user, select: true)
        b.focusWindow(a)
        box.clock = t0 + 13 * 3600
        b.closeWindow(a)
        b.focusWindow(w2)
        #expect(!b.archiveStaleTabs().contains(x))
    }

    /// 読んでいるタブを別の Space へドラッグすると、移った先で古い時刻のまま選ばれずに残り、次の判定でアーカイブされる
    @Test func 選んでいるタブを別のSpaceへ移すとアーカイブされる() {
        let (b, box) = archiveBrowser { state, profileID in
            state.spaces.append(Space(id: UUID(), name: "Work", color: "#a493e0", profileID: profileID, pinned: [], tabs: [], selectedTabID: nil, split: nil))
        }
        let x = b.openTab(url: url("x"), origin: .user, select: true)
        box.clock = t0 + 13 * 3600
        let work = b.state.spaces[1].id
        b.move(x, to: .space(work))
        #expect(b.state.spaces[1].tabs.contains { $0.id == x })
        #expect(!b.archiveStaleTabs().contains(x))
    }

    /// 何日も開いていないピン留めを ⌘D で外すと、すぐにアーカイブされる
    @Test func ピン留めを外すとすぐアーカイブされる() {
        let (b, box) = archiveBrowser { _, _ in }
        let p = b.openTab(url: url("p"), origin: .user, select: true)
        b.togglePin(p)
        _ = b.openTab(url: url("other"), origin: .user, select: true)
        box.clock = t0 + 72 * 3600
        b.togglePin(p)
        #expect(b.state.spaces[0].tabs.contains { $0.id == p })
        #expect(!b.archiveStaleTabs().contains(p))
    }

    /// 分割の左を 13 時間見ながら（スクロールだけ）右で操作し、⌃⇧− で解くと、左がアーカイブされる
    @Test func 分割を解くと相手のタブがアーカイブされる() {
        let (b, box) = archiveBrowser { _, _ in }
        let left = b.openTab(url: url("l"), origin: .user, select: true)
        let right = b.openTab(url: url("r"), origin: .user, select: true)
        #expect(b.makeSplit(left: left, right: right))
        box.clock = t0 + 13 * 3600
        b.unsplit()
        #expect(!b.archiveStaleTabs().contains(left))
    }
    // MARK: 応答しないページが、自動アーカイブと自動アンロードの判定を止める

    @Test func 応答しないタブがあると_busyTabIDsが返らない() async {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = await f.openLoaded()
        let webView = f.runtime.webView(for: id)!
        // 裏のタブのスクリプトが回り続ける（重いページ・不具合のあるページ）
        _ = try? await webView.evaluateJavaScript("setTimeout(() => { for (;;) {} }, 0); 1")
        try? await Task.sleep(for: .milliseconds(300))
        final class Flag { var done = false }
        let flag = Flag()
        Task { @MainActor in
            _ = await f.runtime.busyTabIDs()
            flag.done = true
        }
        let returned = await waitUntil(timeout: .seconds(8)) { flag.done }
        #expect(returned)
    }

    /// 応答しないタブは守る側に倒し（再生中かわからない）、アンロードの判定も時間内に返る
    @Test func 応答しないタブはアンロードの判定でも待ち続けず_守る() async {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let stuck = await f.openLoaded()
        let idle = await f.openLoaded()
        _ = try? await f.runtime.webView(for: stuck)!.evaluateJavaScript("setTimeout(() => { for (;;) {} }, 0); 1")
        try? await Task.sleep(for: .milliseconds(300))
        f.clock = Date().addingTimeInterval(3600)
        let started = ContinuousClock.now
        let protected = await f.runtime.protectedTabs(critical: false)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(protected.contains(stuck))
        #expect(!protected.contains(idle))
        // メモリ逼迫が続けて来ても、調べるのは 1 つずつ。重なった分は先の分のあとに 1 回だけやり直す
        final class Flag { var done = 0 }
        let flag = Flag()
        Task { @MainActor in
            await f.runtime.unloadForMemoryPressure(critical: false)
            flag.done += 1
        }
        await Task.yield()
        let second = ContinuousClock.now
        await f.runtime.unloadForMemoryPressure(critical: false)
        #expect(ContinuousClock.now - second < .milliseconds(500))
        #expect(await waitUntil(timeout: .seconds(10)) { flag.done == 1 })
        #expect(f.isLoaded(stuck))
    }

    // MARK: 自動アーカイブ：ほかに役から外れる道

    /// 分割を別の組に組み替えると、外れた側に時刻が残る
    @Test func 分割を組み替えると外れたタブはすぐにはアーカイブされない() {
        let (b, box) = archiveBrowser { _, _ in }
        let a = b.openTab(url: url("a"), origin: .user, select: true)
        let c = b.openTab(url: url("c"), origin: .user, select: true)
        let d = b.openTab(url: url("d"), origin: .user, select: true)
        #expect(b.makeSplit(left: a, right: c))
        box.clock = t0 + 13 * 3600
        #expect(b.makeSplit(left: d, right: c))
        #expect(!b.archiveStaleTabs().contains(a))
    }

    /// 分割の片方を別の Space へ移して分割が解けると、残った側に時刻が残る（pruneSplits / repaired）
    @Test func 分割の片方を移して分割が解けると残りのタブはすぐにはアーカイブされない() {
        let (b, box) = archiveBrowser { state, profileID in
            state.spaces.append(Space(id: UUID(), name: "Work", color: "#a493e0", profileID: profileID, pinned: [], tabs: [], selectedTabID: nil, split: nil))
        }
        let left = b.openTab(url: url("l"), origin: .user, select: true)
        let right = b.openTab(url: url("r"), origin: .user, select: true)
        let other = b.openTab(url: url("o"), origin: .user, select: false)
        #expect(b.makeSplit(left: left, right: right))
        b.selectTab(other)
        box.clock = t0 + 13 * 3600
        b.move(right, to: .space(b.state.spaces[1].id))
        #expect(b.state.spaces[0].split == nil)
        #expect(!b.archiveStaleTabs().contains(left))
    }

    // MARK: 置けない先

    @Test func ないSpaceへ移そうとしてもタブを失わない() {
        let (b, _) = archiveBrowser { _, _ in }
        let x = b.openTab(url: url("x"), origin: .user, select: true)
        b.move(x, to: .space(UUID()))
        #expect(b.state.spaces[0].tabs.contains { $0.id == x })
    }

    // MARK: ページが開いた窓の置き場所

    /// 開いた元をどのウィンドウも表示していない（裏の Space のタブ）：開いた元の Space に、選ばずに開く
    @Test func 裏のSpaceのタブが開いた窓は_そのSpaceに開く() {
        let (b, _) = archiveBrowser { state, profileID in
            state.spaces.append(Space(id: UUID(), name: "Work", color: "#a493e0", profileID: profileID, pinned: [], tabs: [], selectedTabID: nil, split: nil))
        }
        let opener = b.openTab(url: url("opener"), origin: .user, select: true)
        let shown = b.openTab(url: url("shown"), origin: .user, select: true)
        let home = b.state.spaces[0].id
        let work = b.state.spaces[1].id
        b.switchSpace(work)
        _ = b.openTab(url: url("w"), origin: .user, select: true)
        #expect(!b.isDisplayed(opener))
        let popup = b.openTab(url: url("popup"), origin: .page(opener: opener), select: true)
        #expect(b.state.space(home)?.tabs.contains { $0.id == popup } == true)
        #expect(b.state.activeSpaceID == work)
        #expect(b.state.space(home)?.selectedTabID == shown)
    }

    // MARK: ⌘^（JIS 配列）

    @Test func JIS配列のCommandハットで拡大し_ほかの配列の同じキーは奪わない() {
        #expect(MainMenu.zoomShortcut(key("^", "^", code: 24, .command)) == #selector(Receiver.zoomIn(_:)))
        // Dvorak などで同じ位置のキーが ] のときは、⌘]（進む）のまま
        #expect(MainMenu.zoomShortcut(key("]", "]", code: 24, .command)) == nil)
        #expect(MainMenu.zoomShortcut(key("^", "^", code: 24, [.command, .option])) == nil)
    }

    // MARK: 送っていない入力（9.4）

    private func loadPage(_ webView: WKWebView, _ html: String, base: String = "https://example.com/") async throws {
        let waiter = LoadWaiter()
        let previous = webView.navigationDelegate
        webView.navigationDelegate = waiter
        defer { webView.navigationDelegate = previous }
        webView.loadHTMLString(html, baseURL: URL(string: base))
        try await waiter.wait()
    }

    @Test func 入力欄に打ち込んだタブはアンロードしない_送るか移ると外れる() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = await f.openLoaded()
        let webView = try #require(f.runtime.webView(for: id))
        try await loadPage(webView, "<form onsubmit='return false'><input id=q></form><div id=e contenteditable></div>")
        f.clock = Date().addingTimeInterval(3600)
        #expect(webView.hasUnsavedInput == false)
        // ページの世界からは受け口が見えない。偽の入力イベントでは立たない
        #expect(try await runJS(webView, "return typeof window.webkit?.messageHandlers?.\(UnsavedInput.handlerName)") as? String == "undefined")
        _ = try await runJS(webView, "const q = document.getElementById('q'); q.value = 'x'; q.dispatchEvent(new InputEvent('input', { bubbles: true })); return 1")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(webView.hasUnsavedInput == false)
        #expect(!(await f.runtime.protectedTabs(critical: true)).contains(id))
        // スクリプトだけの execCommand（isTrusted の入力になる）でも、本物のキー・クリックがなければ立たない
        _ = try await runJS(webView, "document.getElementById('q').focus(); document.execCommand('insertText', false, 'x'); return 1")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(webView.hasUnsavedInput == false)
        // 打ち込み（本物のキーの直後に、ブラウザが起こす入力イベント）
        webView.noteUserInput()
        _ = try await runJS(webView, "document.getElementById('q').focus(); document.execCommand('insertText', false, 'こんにちは'); return 1")
        #expect(await waitUntil { webView.hasUnsavedInput })
        #expect((await f.runtime.protectedTabs(critical: false)).contains(id))
        #expect((await f.runtime.protectedTabs(critical: true)).contains(id))
        // フォームを送ると外れる
        _ = try await runJS(webView, "document.querySelector('form').requestSubmit(); return 1")
        #expect(await waitUntil { !webView.hasUnsavedInput })
        // 編集できる要素でも立ち、移動で外れる
        webView.noteUserInput()
        _ = try await runJS(webView, "document.getElementById('e').focus(); document.execCommand('insertText', false, 'memo'); return 1")
        #expect(await waitUntil { webView.hasUnsavedInput })
        try await loadPage(webView, "<p>next</p>", base: "https://example.org/")
        #expect(await waitUntil { !webView.hasUnsavedInput })
    }

    // MARK: 翻訳の右クリック（分割）

    @Test func 右クリックの翻訳は_右クリックしたページのタブを持つ() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = await f.openLoaded()
        let webView = try #require(f.runtime.webView(for: id))
        try await loadPage(webView, "<p>hello</p>")
        let menu = NSMenu()
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                                    eventNumber: 0, clickCount: 1, pressure: 1))
        webView.willOpenMenu(menu, with: event)
        let item = try #require(menu.items.first { $0.action == #selector(MainWindowController.translatePage(_:)) })
        #expect(item.representedObject as? UUID == id)
    }

    // MARK: window.print() と右クリックのダウンロード

    /// macOS 26 の WebKit が window.print() で呼ぶ受け口を調べる
    @MainActor
    private final class PrintProbe: NSObject, WKUIDelegate {
        var calls: [String] = []
        @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
        func webView(_ webView: WKWebView, printFrame frame: AnyObject?, pdfFirstPageSize size: CGSize, completionHandler: @escaping () -> Void) {
            calls.append("pdfFirstPageSize")
            completionHandler()
        }
        @objc(_webView:printFrame:)
        func webView(_ webView: WKWebView, printFrame frame: AnyObject?) { calls.append("printFrame") }
    }

    @Test func WebKitはwindow_printで完了つきの受け口を呼ぶ() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), configuration: configuration)
        let probe = PrintProbe()
        webView.uiDelegate = probe
        try await loadPage(webView, "<p>print me</p>")
        _ = try await runJS(webView, "window.print(); return 1")
        #expect(await waitUntil(timeout: .seconds(5)) { !probe.calls.isEmpty })
        #expect(probe.calls == ["pdfFirstPageSize"])
    }

    @Test func 裏のタブのwindow_printは何も出さずに終える() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = await f.openLoaded()
        let webView = try #require(f.runtime.webView(for: id))
        #expect(!f.browser.isDisplayed(id))
        final class Flag { var completed = false }
        let flag = Flag()
        f.runtime.webView(webView, printFrame: nil, pdfFirstPageSize: .zero) { flag.completed = true }
        #expect(flag.completed)
        // ページから呼んでも止まらずに返る（完了を呼んでいる）
        #expect(try await runJS(webView, "window.print(); return 'returned'") as? String == "returned")
    }

    @Test func 右クリックのダウンロードはダウンロードの一覧に入る() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRound5-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloadsDirectory = directory.appending(path: "Downloads")
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        let browser = Browser(state: .initial())
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, downloadsDirectory: downloadsDirectory)
        let id = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let webView = try #require(runtime.view(for: id)?.webView)
        let download: WKDownload = await withCheckedContinuation { continuation in
            webView.startDownload(using: URLRequest(url: URL(string: "data:text/plain;charset=utf-8,image")!)) { download in
                MainActor.assumeIsolated { runtime.webView(webView, contextMenuDidCreateDownload: download) }
                continuation.resume(returning: download)
            }
        }
        #expect(runtime.downloads.items.first?.download === download)
        #expect(await waitUntil(timeout: .seconds(10)) { runtime.downloads.items.first?.status == .finished })
        runtime.discard([id], removeSavedState: true)
    }

    // MARK: プライベートウィンドウの自動アンロード

    @Test func プライベートウィンドウも自動アンロードし_閉じたら止める() {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        f.runtime.startAutoUnload()
        let session = PrivateSession(main: f.runtime, iconDirectory: f.directory) { nil }
        #expect(session.runtime.isAutoUnloadEnabled)
        session.close()
        #expect(!session.runtime.isAutoUnloadEnabled)
        f.runtime.close()
    }

    // MARK: 起動し直したときの保存場所の鍵

    @Test func 起動し直した新しいVamosは前の鍵が外れるまで待って取る() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosLock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(AppDelegate.lockWait(arguments: ["Vamos"]) == .zero)
        #expect(AppDelegate.lockWait(arguments: ["Vamos", AppDelegate.relaunchArgument]) >= .seconds(30))
        var old = InstanceLock(directory: directory)
        #expect(old != nil)
        // 前の Vamos が持っている間は、短い待ちでは取れない
        #expect(await InstanceLock.acquireWaiting(directory: directory, waiting: .milliseconds(200)) == nil)
        // 待つ間もメインスレッドは止まらない（ここで前の Vamos の鍵を外せる）
        let waiting = Task { await InstanceLock.acquireWaiting(directory: directory, waiting: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(300))
        old = nil
        let acquired = await waiting.value
        #expect(acquired != nil)
        _ = old
    }
}

