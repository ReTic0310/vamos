import Foundation
import Testing
@testable import Vamos

// レビューで見つけた、状態と起動まわりの不具合の再現（直すまで失敗する）

@MainActor
final class ReviewLifecycleTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "VamosReview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func tab(_ url: String) -> Tab {
        Tab(id: UUID(), url: URL(string: url)!, title: "T", customTitle: nil, savedURL: nil, lastActiveAt: date)
    }

    /// プロファイル 2 つ（既定・仕事）、Space 2 つ、タブ 2 つ
    private func twoProfileState() -> (BrowserState, work: UUID, tabIDs: [UUID]) {
        var state = BrowserState.initial()
        let work = Profile(id: UUID(), name: "仕事", dataStoreID: UUID(), favorites: [])
        state.profiles.append(work)
        let a = tab("https://a.example/"), b = tab("https://b.example/")
        state.spaces[0].tabs = [a]
        state.spaces.append(Space(id: UUID(), name: "仕事", color: SpaceColor.swatches[1], profileID: work.id, pinned: [], tabs: [b], selectedTabID: b.id, split: nil))
        return (state, work.id, [a.id, b.id])
    }

    private func passkey(profileID: UUID) -> PasskeyRecord {
        PasskeyRecord(id: Data([1, 2, 3]), profileID: profileID, rpID: "work.example", userHandle: Data([1]), userName: "me@work", userDisplayName: "Me",
                      createdAt: date, publicKey: Data([4, 1]), storage: .secureEnclave(Data(repeating: 7, count: 64)))
    }

    private func setVersion(_ version: Int, of url: URL) throws {
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["formatVersion"] = version
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    /// 新しい版の Vamos（開発版など。同じ保存場所を使う）が書いた状態を、今の版が開いた。
    /// 「読まない（上書きもしない）」はずが、空の状態で起動し、タブの戻る・進むの記録を消し、
    /// 仕事のプロファイルのパスキーを先頭のプロファイルへ書き換えて保存する（元に戻せない）
    @Test func 新しい版が書いた状態を開いても_タブの記録とパスキーの持ち主を壊さない() throws {
        let (state, work, tabIDs) = twoProfileState()
        let store = StateStore(directory: directory)
        store.saveNow(state)
        _ = StateStore(directory: directory).load() // state.prev.json を作る
        store.saveNow(state)
        // 新しい版が書いた：state.json・写し・控えのすべてが版 3
        for name in ["state.json", "state.mirror.json", "state.prev.json", "state.daily.json"] { try setVersion(3, of: directory.appending(path: name)) }
        for snapshot in store.snapshots.list() { try setVersion(3, of: snapshot) }
        // タブの戻る・進むの記録と、仕事のプロファイルのパスキー
        let tabs = directory.appending(path: "tabs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tabs, withIntermediateDirectories: true)
        let tabState = tabs.appending(path: "\(tabIDs[1].uuidString).state")
        try Data([1, 2, 3]).write(to: tabState)
        PasskeyStore(file: directory.appending(path: "passkeys.json")).add(passkey(profileID: work))

        let session = AppSession(directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosReviewTests-"))

        // 起動はしたが、中身は空（1 プロファイル・タブなし）
        #expect(session.browser.state.profiles.count == 1)
        // 失敗する：起動のたびに作り直す前の、タブの戻る・進むの記録が消えている
        #expect(FileManager.default.fileExists(atPath: tabState.path), "tabs/<ID>.state が消された")
        // 失敗する：仕事のプロファイルのパスキーが、新しく作った「既定」のプロファイルへ移され、passkeys.json に保存された
        let saved = PasskeyStore(file: directory.appending(path: "passkeys.json")).records
        #expect(saved.map(\.profileID) == [work], "パスキーの持ち主が \(saved.map(\.profileID)) に書き換わった")
    }

    /// state.json と写しがどちらも読めず、空の状態で起動した（知らせは「元のファイルは残してある」と言う）。
    /// 利用者が残されたファイルを state.json に戻しても、仕事のプロファイルのパスキーは既定のプロファイルに移ったまま戻らない
    @Test func 壊れた状態から空で起動しても_戻したあとパスキーは元のプロファイルにある() throws {
        let (state, work, _) = twoProfileState()
        let store = StateStore(directory: directory)
        store.saveNow(state)
        let good = try Data(contentsOf: store.stateURL)
        PasskeyStore(file: directory.appending(path: "passkeys.json")).add(passkey(profileID: work))
        // 状態ファイルがどれも読めない（同期のツールが壊した、など）
        for url in [store.stateURL, store.mirrorURL] { try Data("{壊れた".utf8).write(to: url) }
        try? FileManager.default.removeItem(at: directory.appending(path: "backups"))

        let first = AppSession(directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosReviewTests-"))
        #expect(first.notice != nil)
        #expect(first.browser.state.profiles.count == 1)

        // 利用者が残された元の状態を戻す
        try good.write(to: store.stateURL)
        let restored = AppSession(directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosReviewTests-"))
        #expect(restored.browser.state.profiles.map(\.id).contains(work))
        // 失敗する：パスキーは既定のプロファイルのもののまま（仕事の Space では使えず、既定の Space で出る）
        #expect(restored.runtime.passkeys.store.records.map(\.profileID) == [work])
    }

    /// state.json と写しの両方で、1 つのキー（"spaces"）だけが傷んだ。読める控え（state.prev.json）があるのに、
    /// 「落としたのは 1 件」として拾った方を使い、すべての Space・ピン留め・タブを失って起動する
    @Test func 配列ひとつぶんを落とした拾い読みより_読める控えを使う() throws {
        let (state, _, tabIDs) = twoProfileState()
        let store = StateStore(directory: directory)
        store.saveNow(state)
        _ = StateStore(directory: directory).load() // 読める state.prev.json
        for url in [store.stateURL, store.mirrorURL] {
            let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\"spaces\"", with: "\"spaxes\"")
            try Data(text.utf8).write(to: url)
        }
        let result = StateStore(directory: directory).load()
        let ids = Set(result.state.spaces.flatMap(\.tabs).map(\.id))
        // 失敗する：Space は空の「ホーム」1 つだけ
        #expect(ids == Set(tabIDs), "Space \(result.state.spaces.count) 個・タブ \(ids.count) 個で起動した")
    }
}

/// ほかのアプリのリンクを判定している間（最大 1.5 秒）に、開く先のウィンドウを閉じた
@MainActor @Suite(.serialized)
final class ReviewWindowTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosReviewWindows-\(UUID().uuidString)")
    let service = TestKeychain.service("Vamos Passwords Test ")
    let session: AppSession
    let manager: WindowManager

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

    /// 閉じたウィンドウの controller を握ったまま待ち、あとで show(controller) する（WindowManager.openExternal）。
    /// 開いたタブはどの（一覧にある）ウィンドウにも出ず、実アプリでは閉じたウィンドウが一覧の外で生き返る
    @Test func 判定の間に前のウィンドウを閉じても_リンクは生きているウィンドウに開く() async throws {
        let a = manager.controllers[0]
        let b = manager.newWindow()
        #expect(manager.windowForExternalLinks() === b)
        final class Gate { var open = false }
        let gate = Gate()
        session.routing.contentSource = { _, _ in
            while !gate.open { try? await Task.sleep(for: .milliseconds(10)) }
            return nil
        }
        let manager = manager
        let open = Task { await manager.openExternal([URL(string: "https://late.example/")!]) }
        try await Task.sleep(for: .milliseconds(100))
        b.window?.close() // 判定の途中で、開く先のウィンドウを閉じる
        #expect(!manager.controllers.contains { $0 === b })
        gate.open = true
        await open.value
        let id = try #require(session.browser.state.spaces.flatMap(\.tabs).first { $0.url.host() == "late.example" }?.id)
        // 失敗する：どのウィンドウもこのタブを表示していない（a は前のまま）
        #expect(session.browser.window(showing: id) == a.windowID, "閉じた B に向けて開き、残った A には出ない")
    }
}

@MainActor
struct ReviewBrowserTests {
    /// B のページが開いたポップアップ（OAuth など）が window.close() した。そのとき前にいたのは A。
    /// openTab はページの元のウィンドウで動く（perform(in:)）が、closeTab は今のウィンドウ（A）の選択しか見ないので、
    /// B は開いた元へ戻らず、何も選ばない空の表示になる
    @Test func ほかのウィンドウのポップアップが閉じたら_そのウィンドウは開いた元へ戻る() {
        let browser = Browser(state: .initial())
        let a = browser.state.focusedWindowID!
        let b = browser.openWindow()
        let opener = browser.openTab(url: URL(string: "https://app.example/")!, origin: .user, select: true)
        let popup = browser.openTab(url: URL(string: "https://login.example/")!, origin: .page(opener: opener), select: true)
        #expect(browser.window(b)?.selectedTabID(in: browser.state.activeSpaceID) == popup)
        browser.focusWindow(a) // 利用者は A を触っている
        browser.pageRequestedClose(popup)
        let spaceID = browser.window(b)!.activeSpaceID
        // 失敗する：B の選択は nil
        #expect(browser.window(b)?.selectedTabID(in: spaceID) == opener)
    }
}
