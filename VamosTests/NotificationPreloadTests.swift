import Foundation
import Testing
import WebKit
@testable import Vamos

/// 起動のあと、通知を許可したサイトのお気に入りとピン留めを裏で読み込む（要件定義書 9.4、9.8、F-14）
@MainActor
struct NotificationPreloadTests {
    private func tab(_ url: String) -> Tab {
        Tab(id: UUID(), url: URL(string: url)!, title: url, customTitle: nil, savedURL: URL(string: url), lastActiveAt: Date())
    }

    private static func allTabIDs(_ state: BrowserState) -> [UUID] {
        state.profiles.flatMap { $0.favorites.map(\.id) }
            + state.spaces.flatMap { $0.tabs.map(\.id) + $0.pinned.flatMap(\.allTabs).map(\.id) }
    }

    private struct Fixture {
        let browser: Browser
        let runtime: TabRuntime
        let directory: URL
        let mail: Tab, chat: Tab, quiet: Tab, today: Tab, denied: Tab

        @MainActor func tearDown() {
            runtime.discard(NotificationPreloadTests.allTabIDs(browser.state), removeSavedState: true)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// お気に入り 1 つ（許可）、フォルダの中のピン留め（許可、既定のポートを書いた URL）、許可のないピン留め、
    /// 断ったピン留め、今日のタブ（許可。お気に入りでもピン留めでもない）
    private func fixture() -> Fixture {
        var state = BrowserState.initial()
        let profile = state.profiles[0].id
        let mail = tab("https://mail.invalid/inbox")
        let chat = tab("https://chat.invalid:443/client")
        let quiet = tab("https://quiet.invalid/")
        let denied = tab("https://denied.invalid/")
        let today = tab("https://today.invalid/")
        state.profiles[0].favorites = [mail]
        state.spaces[0].pinned = [.folder(Folder(id: UUID(), name: "仕事", isOpen: false, children: [.tab(chat)])), .tab(quiet), .tab(denied)]
        state.spaces[0].tabs = [today]
        let decisions: [(String, SitePermission.Decision)] = [("https://mail.invalid", .allow), ("https://chat.invalid", .allow),
                                                               ("https://today.invalid", .allow), ("https://denied.invalid", .deny)]
        for (origin, decision) in decisions {
            state.permissions.append(SitePermission(profileID: profile, origin: origin, kind: .notifications, decision: decision))
        }
        // カメラだけを許可したサイトは数えない
        state.permissions.append(SitePermission(profileID: profile, origin: "https://quiet.invalid", kind: .camera, decision: .allow))
        let browser = Browser(state: state)
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosNotifyPreload-\(UUID().uuidString)")
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory)
        return Fixture(browser: browser, runtime: runtime, directory: directory, mail: mail, chat: chat, quiet: quiet, today: today, denied: denied)
    }

    @Test func 通知を許可したお気に入りとピン留めだけを候補にする() {
        let f = fixture()
        defer { f.tearDown() }
        #expect(f.runtime.notificationPreloadCandidates() == [f.mail.id, f.chat.id])
    }

    @Test func 間を空けて1つずつ裏で読み込み_ほかは読み込まない() async {
        let f = fixture()
        defer { f.tearDown() }
        let clock = ContinuousClock()
        let start = clock.now
        await f.runtime.preloadNotifyingTabs(settle: .zero, stagger: .milliseconds(100))
        #expect(clock.now - start >= .milliseconds(200))
        #expect(f.runtime.webView(for: f.mail.id) != nil)
        #expect(f.runtime.webView(for: f.chat.id) != nil)
        for id in [f.quiet.id, f.denied.id, f.today.id] { #expect(f.runtime.webView(for: id) == nil) }
        // 選択は変えない（裏で読み込むだけ）
        #expect(f.browser.selectedTabID != f.mail.id && f.browser.selectedTabID != f.chat.id)
        // 読み込んだものは候補から外れる（2 回目は何もしない）
        #expect(f.runtime.notificationPreloadCandidates().isEmpty)
    }

    @Test func 待つあいだに許可を取り消したものは読み込まない() async {
        let f = fixture()
        defer { f.tearDown() }
        let profile = f.browser.state.profiles[0].id
        let task = Task { await f.runtime.preloadNotifyingTabs(settle: .zero, stagger: .milliseconds(300)) }
        try? await Task.sleep(for: .milliseconds(50))
        f.browser.setPermission(profileID: profile, origin: "https://chat.invalid", kinds: [.notifications], decision: .deny)
        await task.value
        #expect(f.runtime.webView(for: f.mail.id) != nil)
        #expect(f.runtime.webView(for: f.chat.id) == nil)
    }

    @Test func プライベートウィンドウでは読み込まない() async {
        let f = fixture()
        defer { f.tearDown() }
        let privateBrowser = Browser(state: f.browser.state)
        let privateRuntime = TabRuntime(privateFor: f.runtime, browser: privateBrowser, passwordProfileID: { nil })
        #expect(privateRuntime.notificationPreloadCandidates().isEmpty)
        await privateRuntime.preloadNotifyingTabs(settle: .zero, stagger: .zero)
        for id in Self.allTabIDs(privateBrowser.state) { #expect(privateRuntime.webView(for: id) == nil) }
    }

    /// 通知のためにいつも読み込んでおくタブは、12 の上限に数えない（数えると、その分だけほかのタブが外され続ける）
    @Test func いつも読み込むタブは上限に数えず外さない() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let tabs = (0..<16).map { UnloadPolicy.Tab(id: UUID(), lastUsed: base.addingTimeInterval(Double($0))) }
        // 古い 4 つが通知のためのタブ：残り 12 は上限ちょうどなので、何も外さない
        let resident = Set(tabs.prefix(4).map(\.id))
        #expect(UnloadPolicy.overLimit(tabs, protected: resident, resident: resident).isEmpty)
        // 前の数え方（通知のタブも数える）では、守られないふつうのタブが 4 つ外されていた
        #expect(UnloadPolicy.overLimit(tabs, protected: resident).count == 4)
        // ふつうのタブが 13 になれば、ふつうのタブのうち一番古い 1 つだけを外す
        let more = tabs + [UnloadPolicy.Tab(id: UUID(), lastUsed: base.addingTimeInterval(100))]
        #expect(UnloadPolicy.overLimit(more, protected: resident, resident: resident) == [tabs[4].id])
    }
}
