import Foundation
import Testing
import WebKit
@testable import Vamos

/// 期限まで条件を待つ（固定の待ち時間は使わない）
@MainActor
func waitUntil(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition() {
        if clock.now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

/// TabRuntime を WebView ごと動かす。サイトのデータはメモリだけ、保存先は一時フォルダ
@MainActor
final class RuntimeFixture {
    let browser = Browser(state: .initial())
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRuntime-\(UUID().uuidString)")
    let runtime: TabRuntime
    var clock = Date()

    init() {
        runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory)
        runtime.now = { [unowned self] in clock }
        browser.onEvent = { [unowned self] event in
            if case .discard(let ids, let remove) = event { runtime.discard(ids, removeSavedState: remove) }
        }
    }

    /// 読み込み済みのタブを開く（about:blank、読み込みが終わるまで待つ）
    func openLoaded(select: Bool = false) async -> UUID {
        let id = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: select)
        _ = runtime.view(for: id)
        _ = await waitUntil { self.runtime.webView(for: id)?.isLoading == false }
        return id
    }

    func isLoaded(_ id: UUID) -> Bool { runtime.webView(for: id) != nil }

    func tearDown() {
        runtime.discard(browser.state.spaces.flatMap { $0.tabs.map(\.id) }, removeSavedState: true)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
struct TabRuntimeTests {
    @Test func 裏のタブのプロセスが落ちたらアンロードにし_タブは残す() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let shown = await f.openLoaded(select: true)
        let back = await f.openLoaded()
        let webView = try #require(f.runtime.webView(for: back))
        f.runtime.webViewWebContentProcessDidTerminate(webView)
        #expect(!f.isLoaded(back))
        #expect(f.browser.state.tab(back) != nil)
        #expect(f.isLoaded(shown))
    }

    @Test func 表示中のタブが10秒以内に2回落ちたら読み込み直さずエラーを出す() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let shown = await f.openLoaded(select: true)
        let webView = try #require(f.runtime.webView(for: shown))
        let view = try #require(f.runtime.view(for: shown))
        f.runtime.webViewWebContentProcessDidTerminate(webView)
        #expect(!view.isShowingError)
        #expect(f.isLoaded(shown))
        f.clock += 3
        f.runtime.webViewWebContentProcessDidTerminate(webView)
        #expect(view.isShowingError)
        #expect(f.isLoaded(shown))
    }

    /// 守るかを調べている間（再生の状態を待つ間）に利用者がタブを切り替えても、表示中のタブは外さない
    @Test func 自動アンロードは表示中のタブを外さない() async {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let a = await f.openLoaded(select: true)
        let b = await f.openLoaded()
        let c = await f.openLoaded()
        // b と c を外すと決めたあとで、b が表示された
        f.browser.selectTab(b)
        f.runtime.unload([b, c])
        #expect(f.isLoaded(b))
        #expect(!f.isLoaded(c))
        #expect(f.isLoaded(a))
    }

    /// 上限を超えたら、表示中を飛ばして最も長く使っていないものから外す。開いた直後の 60 秒は外さない
    @Test func 上限を超えたら表示中を飛ばして古いものから外す() async {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        // 最も古いタブを表示している
        let shown = await f.openLoaded(select: true)
        var others: [UUID] = []
        for _ in 0..<(UnloadPolicy.loadedLimit + 1) { others.append(await f.openLoaded()) }
        await f.runtime.enforceLoadedLimit()
        #expect(others.allSatisfy(f.isLoaded))
        f.clock += UnloadPolicy.grace + 60
        await f.runtime.enforceLoadedLimit()
        #expect(f.isLoaded(shown))
        #expect(!f.isLoaded(others[0]) && !f.isLoaded(others[1]))
        #expect(others.dropFirst(2).allSatisfy(f.isLoaded))
    }

    @Test func criticalでは猶予中でも表示中のほかを外す() async {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let shown = await f.openLoaded(select: true)
        let fresh = await f.openLoaded()
        await f.runtime.unloadForMemoryPressure(critical: false)
        #expect(f.isLoaded(fresh))
        await f.runtime.unloadForMemoryPressure(critical: true)
        #expect(f.isLoaded(shown))
        #expect(!f.isLoaded(fresh))
    }

    @Test func 応答をダウンロードにするかどうか() {
        #expect(TabRuntime.responsePolicy(contentDisposition: "attachment; filename=\"a.pdf\"", canShowMIMEType: true) == .download)
        #expect(TabRuntime.responsePolicy(contentDisposition: "Attachment", canShowMIMEType: true) == .download)
        #expect(TabRuntime.responsePolicy(contentDisposition: nil, canShowMIMEType: false) == .download)
        #expect(TabRuntime.responsePolicy(contentDisposition: "inline; filename=\"a.pdf\"", canShowMIMEType: true) == .allow)
        #expect(TabRuntime.responsePolicy(contentDisposition: nil, canShowMIMEType: true) == .allow)
    }
}
