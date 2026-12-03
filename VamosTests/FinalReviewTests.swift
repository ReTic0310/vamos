import Foundation
import Testing
@testable import Vamos

// 公開前の最終レビューで見つけた不具合の再現（直すまで失敗する）

@MainActor
final class FinalReviewStateTests {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "VamosFinalReview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func twoProfileState() -> (BrowserState, work: UUID, workTab: UUID) {
        var state = BrowserState.initial()
        let work = Profile(id: UUID(), name: "仕事", dataStoreID: UUID(), favorites: [])
        state.profiles.append(work)
        let b = Tab(id: UUID(), url: URL(string: "https://b.example/")!, title: "T", customTitle: nil, savedURL: nil, lastActiveAt: date)
        state.spaces.append(Space(id: UUID(), name: "仕事", color: SpaceColor.swatches[1], profileID: work.id, pinned: [], tabs: [b], selectedTabID: b.id, split: nil))
        return (state, work.id, b.id)
    }

    /// state.json の `"formatVersion":2` の 1 ビットが反転して `3` になった（0x32 → 0x33）。写し（state.mirror.json）は
    /// 同じ版の、読める中身のまま。これは新しい版が書いたものではなく、ただの傷。
    /// 失敗する：`newerVersion` は 2 つのファイルの大きい方を採るので 3 を返し、AppDelegate は「新しい版の Vamos を使ってください」
    /// と出して終了する。存在しない新しい版を待つしかなく、写しから戻せるのに起動できない（パスワード・パスキーも使えない）
    @Test func 版の数字だけが傷んだ_state_json_で_新しい版と誤って終了しない() throws {
        let (state, _, _) = twoProfileState()
        let store = StateStore(directory: directory)
        store.saveNow(state)
        #expect(FileManager.default.fileExists(atPath: store.mirrorURL.path))
        let text = try String(contentsOf: store.stateURL, encoding: .utf8)
        #expect(text.contains("\"formatVersion\":2"))
        try Data(text.replacingOccurrences(of: "\"formatVersion\":2", with: "\"formatVersion\":3").utf8).write(to: store.stateURL)

        #expect(StateStore.newerVersion(in: directory) == nil, "写しは版 2 のまま読めるのに、新しい版（3）と判定して終了する")
        let result = StateStore(directory: directory).load()
        #expect(result.newerVersion == nil)
        #expect(result.state.profiles.count == 2, "写しから戻せるのに、空の状態（読み取り専用）になった")
    }

    /// state.json・写し・控えがどれも読めず、空の状態で起動した（1 回目）。その回は持ち主のプロファイルがない記録を
    /// 先頭のプロファイルへ移さない（AppSession.swift の `if !loaded.recovered`）。しかし 1 回目が終わるときに書いた
    /// 新しい state.json は 2 回目にはふつうに読めるので、2 回目は recovered でなく、記録を移して保存し、タブの記録も消す。
    /// 知らせは「元のファイルは保存場所に残してあります」と言うが、2 回目のあとに戻しても、パスキーは元のプロファイルに戻らない。
    /// 1 回目は、仕事のプロファイルのパスキーをどの Space からも使えない
    @Test func 空から起動した次の起動でも_記録の持ち主とタブの記録を書き換えない() throws {
        let (state, work, workTab) = twoProfileState()
        let store = StateStore(directory: directory)
        store.saveNow(state)
        let good = try Data(contentsOf: store.stateURL)
        let record = PasskeyRecord(id: Data([1, 2, 3]), profileID: work, rpID: "work.example", userHandle: Data([1]), userName: "me@work",
                                   userDisplayName: "Me", createdAt: date, publicKey: Data([4, 1]), storage: .secureEnclave(Data(repeating: 7, count: 64)))
        PasskeyStore(file: directory.appending(path: "passkeys.json")).add(record)
        let tabs = directory.appending(path: "tabs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tabs, withIntermediateDirectories: true)
        let tabState = tabs.appending(path: "\(workTab.uuidString).state")
        try Data([1, 2, 3]).write(to: tabState)
        for url in [store.stateURL, store.mirrorURL] { try Data("{壊れた".utf8).write(to: url) }
        try? FileManager.default.removeItem(at: directory.appending(path: "backups"))

        // 1 回目：空の状態。仕事のパスキーは、ただ一つのプロファイルからも見えない
        let first = AppSession(directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosFinalReview-"))
        #expect(first.browser.state.profiles.count == 1)
        let visible = first.runtime.passkeys.store.records(profileID: first.browser.state.profiles[0].id)
        #expect(!visible.isEmpty, "回復した回は、仕事のプロファイルのパスキーをどこからも使えない")
        first.saveEverything() // 終了

        // 2 回目：1 回目の state.json をふつうに読む（recovered ではない）
        let second = AppSession(directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosFinalReview-"))
        #expect(second.notice == nil)
        #expect(FileManager.default.fileExists(atPath: tabState.path), "2 回目の起動で、元のタブの戻る・進むの記録を消した")

        // 利用者が、残された元の状態を戻す
        try good.write(to: store.stateURL)
        let restored = AppSession(directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosFinalReview-"))
        #expect(restored.browser.state.profiles.map(\.id).contains(work))
        #expect(restored.runtime.passkeys.store.records.map(\.profileID) == [work], "パスキーの持ち主が 2 回目の起動で書き換わり、戻らない")
    }
}

/// ダウンロードの関門（9.11）。本物の WKWebView と TabRuntime で確かめる
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct FinalReviewDownloadTests {
    let passwordService = TestKeychain.service("VamosTests FinalReviewDownload ")

    /// 業務・銀行のサイトでよくある「隠した同じオリジンの iframe に /export を読ませてダウンロードする」作り。
    /// 書き出しに時間がかかる間に、利用者がほかのタブへ移った。応答が来たとき、そのタブは表示中でない。
    /// 失敗する：`allowsDownload` は同じオリジンかを見る前に `isDisplayed` で断る（TabRuntime.swift の allowsDownload）。
    /// 何も知らせずに `.cancel` になり、利用者が頼んだ自分のサイトのファイルが黙って消える
    @Test func 裏へ回ったタブの_同じオリジンの枠からのダウンロードを黙って捨てない() async throws {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosFinalReviewDownload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: passwordService)
        let shownView = try #require(runtime.view(for: shown))
        let backgroundView = try #require(runtime.view(for: background))
        let window = offscreenWindow()
        window.contentView = shownView
        defer { window.close() }

        backgroundView.webView.loadHTMLString("<p>statements</p>", baseURL: URL(string: "https://bank.example/statements")!)
        _ = await waitUntil(timeout: .seconds(10)) { !backgroundView.webView.isLoading && backgroundView.webView.url?.host() == "bank.example" }
        #expect(backgroundView.webView.url?.host() == "bank.example")
        #expect(!browser.isDisplayed(background))

        // 捨てずに預かる（タブを表示したときに確認を出す）。元は「すぐに始める（allowsDownload が true）」を確かめていたが、
        // cb61c4d のレビュー（M-a）で、裏のタブで操作なしに同じオリジンの枠から黙って保存できる抜け道になるとわかり、一番上の枠と同じく預かる形にした
        let decision = await runtime.downloadDecision(background, webView: backgroundView.webView, isMainFrame: false, from: "https://bank.example")
        #expect(decision == .hold, "裏のタブの、同じオリジンの枠からのダウンロードを、知らせずに捨てた")
        // 操作して間もなくても、裏のタブの枠からのものは預かる。元は「操作して間もなければすぐに始める」を確かめていたが、
        // 7c59096 のレビューで、操作の直後の時間の窓は抜け道を作り続けるとわかり、裏のタブで確認なしに始めるのはブラウザが始めた
        // 一番上の枠の移動だけにした（9.11）
        runtime.noteUserActivation(background)
        #expect(await runtime.downloadDecision(background, webView: backgroundView.webView, isMainFrame: false, from: "https://bank.example") == .hold)
        // 別のオリジンの枠は、尋ねる先がないので裏のタブでは断る
        let crossOrigin = await runtime.allowsDownload(background, webView: backgroundView.webView, isMainFrame: false, from: "https://ads.example")
        #expect(!crossOrigin)
    }
}

/// 消してよいキーチェーンの項目名と、片付けてよい広告ブロックのリスト（Debug と Release が同じキーチェーン・同じ WebKit の保存を使う）
struct FinalReviewSharedStoreTests {
    @MainActor @Test func 本物の項目名はどのビルドでもまとめて消せない() {
        for name in ["Vamos Passwords", "Vamos Passwords Keys", "Vamos Passkeys", "Vamos Passkeys Keys",
                     "Vamos Passwords Debug", "Vamos Passwords Debug Keys", "Vamos Passkeys Debug", "Vamos Passkeys Debug Keys", "", " Keys"] {
            #expect(!KeychainWipeGuard.allowsWipe(service: name), "\(name) を消せてしまう")
        }
        #expect(!KeychainWipeGuard.allowsWipe(service: PasswordStore.keychainService))
        #expect(!KeychainWipeGuard.allowsWipe(service: PasskeyStore.defaultKeychainService))
        #expect(KeychainWipeGuard.allowsWipe(service: "Vamos Passwords Test \(UUID().uuidString)"))
        #expect(KeychainWipeGuard.allowsWipe(service: "VamosTests-\(UUID().uuidString)"))
    }

    @MainActor @Test func 広告ブロックの片付けはこのビルドのリストだけを消す() {
        #if DEBUG
        #expect(ContentBlocker.identifierPrefix == "vamos.debug.")
        #expect(ContentBlocker.isOwnIdentifier("vamos.debug.g1.ads"))
        #expect(!ContentBlocker.isOwnIdentifier("vamos.g1.ads"))
        #else
        #expect(ContentBlocker.isOwnIdentifier("vamos.g1.ads"))
        #expect(!ContentBlocker.isOwnIdentifier("vamos.debug.g1.ads"))
        #endif
        #expect(!ContentBlocker.isOwnIdentifier("other.g1.ads"))
    }

    /// 写しが無いか読めず、state.json だけが新しい版を示すときは、新しい版のデータとして手を付けない
    @Test func 写しが読めず_state_json_が新しい版なら新しい版とみなす() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosFinalReviewNewer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let newer = BrowserState.currentFormatVersion + 1
        try Data(#"{"formatVersion":\#(newer)}"#.utf8).write(to: directory.appending(path: "state.json"))
        #expect(StateStore.newerVersion(in: directory) == newer)
        try Data("{壊れた".utf8).write(to: directory.appending(path: "state.mirror.json"))
        #expect(StateStore.newerVersion(in: directory) == newer)
        try Data(#"{"formatVersion":\#(BrowserState.currentFormatVersion)}"#.utf8).write(to: directory.appending(path: "state.mirror.json"))
        #expect(StateStore.newerVersion(in: directory) == nil)
    }
}
