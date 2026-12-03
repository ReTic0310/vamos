import AppKit
import Foundation
import Testing
import WebKit
@testable import Vamos

/// 終了・スリープ・再起動をまたいで、状態が失われないこと（13 章、9.4、9.2）
@MainActor
final class LifecycleTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "VamosLifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// 利用者のコンテナにデータストアを作らない。消した ID は `removed` に残る
    @MainActor final class FakeStores {
        var removed: [UUID] = []
        var attempts = 0
        var failing = false
        var access: TabRuntime.DataStoreAccess {
            TabRuntime.DataStoreAccess(
                make: { _ in .nonPersistent() },
                remove: { [self] id in
                    attempts += 1
                    if failing { throw CocoaError(.fileWriteNoPermission) }
                    removed.append(id)
                }
            )
        }
    }

    private func tabStateURL(_ id: UUID) -> URL {
        directory.appending(path: "tabs/\(id.uuidString).state")
    }

    /// WebKit は about:blank の # を %23 と書くことがあるので、戻して比べる
    private func page(_ url: URL?) -> String? {
        url?.absoluteString.removingPercentEncoding
    }

    /// 期限つきで条件を待つ
    /// 初回のビルド直後や検査ツール付きの実行では WebKit の起動が遅いので、ほかのテスト（waitUntil）と同じく 30 秒まで待つ
    private func wait(_ timeout: Duration = .seconds(30), until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// タブを開いて 2 ページ進め、戻る履歴を作る
    private func openTabWithHistory(_ runtime: TabRuntime, _ browser: Browser) async throws -> UUID {
        let id = browser.openTab(url: URL(string: "about:blank#1")!, origin: .user, select: true)
        let webView = try #require(runtime.view(for: id)?.webView)
        #expect(await wait { page(webView.url) == "about:blank#1" && !webView.isLoading })
        runtime.load(URL(string: "about:blank#2")!, in: id)
        #expect(await wait { page(webView.url) == "about:blank#2" && webView.canGoBack })
        return id
    }

    // MARK: - 終了とスリープ

    @Test func 終了時に_予約中の状態と履歴とタブの戻る履歴を書き切る() async throws {
        let stores = FakeStores()
        let session = AppSession(directory: directory, dataStores: stores.access)
        let id = try await openTabWithHistory(session.runtime, session.browser)
        session.browser.updateSpace(session.browser.state.spaces[0].id, name: "終了の直前")
        let profile = session.browser.state.profiles[0].id
        session.history.record(profileID: profile, url: URL(string: "https://quit.example/")!, title: "Q", weight: 1)

        let delegate = AppDelegate()
        delegate.session = session
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)

        // 0.5 秒の予約を待たずに、もう書いてある
        #expect(StateStore(directory: directory).load().state.spaces[0].name == "終了の直前")
        #expect(HistoryStore(file: directory.appending(path: "history.sqlite")).all(profileID: profile).map(\.title) == ["Q"])
        #expect(FileManager.default.fileExists(atPath: tabStateURL(id).path))
    }

    @Test func スリープの知らせで書き切る() async throws {
        let session = AppSession(directory: directory, dataStores: FakeStores().access)
        let id = try await openTabWithHistory(session.runtime, session.browser)
        session.browser.updateSpace(session.browser.state.spaces[0].id, name: "スリープの直前")

        let delegate = AppDelegate()
        delegate.session = session
        let center = NotificationCenter()
        delegate.observeSleep(center: center)
        center.post(name: NSWorkspace.willSleepNotification, object: nil)

        #expect(StateStore(directory: directory).load().state.spaces[0].name == "スリープの直前")
        #expect(FileManager.default.fileExists(atPath: tabStateURL(id).path))
    }

    // MARK: - タブの戻る・進むの履歴（9.4）

    @Test func 保存したタブは戻る履歴ごと戻る() async throws {
        let session = AppSession(directory: directory, dataStores: FakeStores().access)
        let id = try await openTabWithHistory(session.runtime, session.browser)
        session.saveEverything()

        let next = AppSession(directory: directory, dataStores: FakeStores().access)
        let webView = try #require(next.runtime.view(for: id)?.webView)
        #expect(await wait { page(webView.url) == "about:blank#2" && webView.canGoBack })
        #expect(page(webView.backForwardList.backItem?.url) == "about:blank#1")
    }

    @Test func タブの状態ファイルが壊れていれば_保存したURLを開く() async throws {
        let browser = Browser(state: .initial())
        let id = browser.openTab(url: URL(string: "about:blank#saved")!, origin: .user, select: true)
        try FileManager.default.createDirectory(at: directory.appending(path: "tabs"), withIntermediateDirectories: true)
        try Data("壊れた".utf8).write(to: tabStateURL(id))

        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: FakeStores().access)
        let webView = try #require(runtime.view(for: id)?.webView)
        #expect(await wait { page(webView.url) == "about:blank#saved" && !webView.isLoading })
    }

    /// 戻したあとに異常終了したら、古い状態ファイルではなく state.json の URL を開く（9.4 の「異常終了のあと」）
    @Test func 戻したあとの異常終了では_古い状態ファイルを使わない() async throws {
        let browser = Browser(state: .initial())
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: FakeStores().access)
        let id = try await openTabWithHistory(runtime, browser)
        runtime.discard([id], removeSavedState: false) // アンロード：#2 までを保存
        let webView = try #require(runtime.view(for: id)?.webView)
        #expect(await wait { page(webView.url) == "about:blank#2" && !webView.isLoading })
        runtime.load(URL(string: "about:blank#3")!, in: id)
        #expect(await wait { page(webView.url) == "about:blank#3" && !webView.isLoading })
        // about: の中の移動では確定の知らせが来ないので、state.json に入る URL をここで進める
        browser.pageCommitted(id, url: try #require(webView.url))

        // 保存せずに落ちた：次の起動
        let next = TabRuntime(browser: Browser(state: browser.state), directory: directory, dataStores: FakeStores().access)
        let restored = try #require(next.view(for: id)?.webView)
        #expect(await wait { page(restored.url) == "about:blank#3" && !restored.isLoading })
    }

    @Test func 閉じたタブの状態ファイルは消え_アンロードでは残る() async throws {
        let session = AppSession(directory: directory, dataStores: FakeStores().access)
        let browser = session.browser, runtime = session.runtime
        let id = try await openTabWithHistory(runtime, browser)
        runtime.discard([id], removeSavedState: false)
        #expect(FileManager.default.fileExists(atPath: tabStateURL(id).path))
        // 読み込んでいないタブをもう一度アンロードしても、保存した状態は消えない
        runtime.discard([id], removeSavedState: false)
        #expect(FileManager.default.fileExists(atPath: tabStateURL(id).path))
        browser.closeTab(id)
        #expect(!FileManager.default.fileExists(atPath: tabStateURL(id).path))
    }

    @Test func 状態にないタブの状態ファイルは起動時に消す() throws {
        var state = BrowserState.initial()
        let kept = UUID()
        state.spaces[0].tabs = [Tab(id: kept, url: URL(string: "about:blank")!, title: "K", customTitle: nil, savedURL: nil, lastActiveAt: Date())]
        let tabs = directory.appending(path: "tabs")
        try FileManager.default.createDirectory(at: tabs, withIntermediateDirectories: true)
        let orphan = UUID()
        try Data("x".utf8).write(to: tabStateURL(kept))
        try Data("x".utf8).write(to: tabStateURL(orphan))
        try Data("x".utf8).write(to: tabs.appending(path: "メモ.txt"))

        _ = TabRuntime(browser: Browser(state: state), directory: directory, dataStores: FakeStores().access)
        #expect(FileManager.default.fileExists(atPath: tabStateURL(kept).path))
        #expect(!FileManager.default.fileExists(atPath: tabStateURL(orphan).path))
        #expect(FileManager.default.fileExists(atPath: tabs.appending(path: "メモ.txt").path)) // 知らないファイルには触れない
    }

    // MARK: - プロファイルの削除（9.2）

    @Test func プロファイルを消すと履歴とパスキーと権限が消え_データストアの削除は次の起動でやり直す() async throws {
        let stores = FakeStores()
        stores.failing = true // 「使用中」で消せない
        let session = AppSession(directory: directory, dataStores: stores.access)
        let browser = session.browser
        let keep = browser.state.profiles[0].id
        let gone = browser.createProfile(name: "消す")
        let dataStoreID = try #require(browser.state.profile(gone)?.dataStoreID)
        for profile in [keep, gone] {
            session.history.record(profileID: profile, url: URL(string: "https://site.example/")!, title: "S", weight: 1)
            session.runtime.passkeys.store.add(PasskeyRecord(
                id: Data(profile.uuidString.utf8), profileID: profile, rpID: "site.example", userHandle: Data([1]),
                userName: "u", userDisplayName: "U", createdAt: Date(), publicKey: Data([4]), storage: .secureEnclave(Data([0]))))
            browser.setPermission(profileID: profile, origin: "https://site.example", kinds: [.camera], decision: .allow)
        }

        browser.deleteProfile(gone)
        session.saveEverything()

        #expect(session.history.all(profileID: gone).isEmpty)
        #expect(session.history.all(profileID: keep).count == 1)
        #expect(HistoryStore(file: directory.appending(path: "history.sqlite")).all(profileID: gone).isEmpty)
        #expect(PasskeyStore(file: directory.appending(path: "passkeys.json")).records.map(\.profileID) == [keep])
        #expect(browser.state.permissions.map(\.profileID) == [keep])
        // 消せなかったので、削除待ちのまま保存される
        #expect(await wait { stores.attempts == 1 })
        #expect(browser.state.pendingStoreRemovals == [dataStoreID])
        session.saveEverything()
        #expect(StateStore(directory: directory).load().state.pendingStoreRemovals == [dataStoreID])

        // 次の起動の直後にやり直し、消せたら削除待ちから外す
        let retry = FakeStores()
        let next = AppSession(directory: directory, dataStores: retry.access)
        #expect(await wait { retry.removed == [dataStoreID] && next.browser.state.pendingStoreRemovals.isEmpty })
        next.saveEverything()
        #expect(StateStore(directory: directory).load().state.pendingStoreRemovals.isEmpty)
    }
}
