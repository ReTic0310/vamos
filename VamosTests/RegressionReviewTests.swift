import Foundation
import Testing
import WebKit
@testable import Vamos

/// 独立レビュー（8d6d021..4b4b0f3）で見つかった退行の再現。直したあとは退行のテストとして残す
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct RegressionReviewTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRegression-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func csv(_ count: Int) throws -> PasswordCSV.Parsed {
        var lines = ["name,url,username,password,note"]
        for n in 0..<count { lines.append("site\(n),https://site\(n).example/login,user\(n),pass-\(n),") }
        return try PasswordCSV.parse(lines.joined(separator: "\n"))
    }

    // MARK: - 取り込みの途中でプロファイルを消す

    /// 取り込み中（チャンクの間の await）にプロファイルを消すと、残りのチャンクは消したプロファイルの持ち主で記録とキーチェーンに入る。
    /// 次の起動で adoptOrphans が先頭のプロファイルに付け替え、消したプロファイルのパスワードが別のプロファイルに出る
    @Test func 取り込みの途中でプロファイルを消すと_残りが孤児になって別のプロファイルに出る() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let file = directory.appending(path: "passwords.json")
        let store = PasswordStore(file: file, service: service)
        let personal = UUID(), work = UUID()
        var deleted = false
        _ = await store.importCSV(try csv(5), into: work, chunk: 1, progress: { done, _ in
            // 1 件目のあと、利用者が設定で「Work」プロファイルを消した（AppSession.handle(.profileRemoved) と同じ）
            if done == 1, !deleted { deleted = true; store.deleteAll(profileID: work) }
        })
        #expect(store.ownedCount(profileID: work) == 0, "消したプロファイルに \(store.ownedCount(profileID: work)) 件が入った")
        // 消したプロファイルの分は、キーチェーンにも残さない（待つあいだに置いた分も消す）
        #expect(PasswordStore.keychainItemCount(service: service) == 0, "消したプロファイルの項目がキーチェーンに残った")
        // 次の起動
        let relaunched = PasswordStore(file: file, service: service)
        relaunched.adoptOrphans(profiles: [personal])
        #expect(relaunched.entries(profileID: personal).isEmpty,
                "消した Work の \(relaunched.entries(profileID: personal).count) 件が Personal に出る")
    }

    // MARK: - 取り込み中の削除が書かれない

    /// 取り込みの間は persist が止まる（batchDepth）。その間に利用者が消したパスワードは passwords.json に残り、
    /// キーチェーンからは消えている。取り込みの途中で終了すると（saveEverything はパスワードを書かない）、次の起動で中身のない記録が戻る
    @Test func 取り込み中に消したパスワードは_途中で終了すると戻る() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let file = directory.appending(path: "passwords.json")
        let store = PasswordStore(file: file, service: service)
        let profile = UUID()
        let old = try #require(store.save(profileID: profile, origin: PasswordOrigin("https://old.example")!, username: "tao", password: "古い"))
        var onDisk: [PasswordEntry] = []
        _ = await store.importCSV(try csv(4), into: profile, chunk: 1, progress: { done, _ in
            if done == 1 {
                store.delete(old.id)
            }
            if done == 2 {
                // ここで終了した（次の起動が読むもの）
                onDisk = PasswordStore(file: file, service: service).entries(profileID: profile)
            }
        })
        #expect(!onDisk.contains { $0.id == old.id }, "消したパスワードが passwords.json に残り、途中で終了すると戻る")
    }

    /// 取り込みのあいだも、利用者の削除はすぐ書き、設定の一覧を描き直す（onChange）。取り込んだ行は最後にまとめて書く
    @Test func 取り込み中の削除はすぐ書き_一覧を描き直す() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let file = directory.appending(path: "passwords.json")
        let store = PasswordStore(file: file, service: service)
        let profile = UUID()
        let old = try #require(store.save(profileID: profile, origin: PasswordOrigin("https://old.example")!, username: "tao", password: "古い"))
        var changes = 0
        store.onChange = { changes += 1 }
        var changesAfterDelete = 0
        var importing = false
        let result = await store.importCSV(try csv(3), into: profile, chunk: 1, progress: { done, _ in
            importing = importing || store.isImporting
            if done == 1 {
                let before = changes
                store.delete(old.id)
                changesAfterDelete = changes - before
            }
        })
        #expect(importing)
        #expect(!store.isImporting)
        #expect(changesAfterDelete == 1, "取り込み中の削除で、設定の一覧を描き直さない")
        #expect(result.added == 3)
        // 終わったあとは、取り込んだ行も書いてある
        let reopened = PasswordStore(file: file, service: service)
        #expect(reopened.entries(profileID: profile).count == 3)
        #expect(!reopened.entries(profileID: profile).contains { $0.id == old.id })
    }

    /// パスワードの読み込みのあいだは、設定でプロファイルを消せない
    @Test func 取り込み中はプロファイルを消せない() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let service = TestKeychain.service("Vamos Passwords Test ")
        defer { PasswordStore.removeAllKeychainItems(service: service) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: service)
        let spare = session.browser.createProfile(name: "Spare")
        let model = SettingsModel(browser: session.browser, runtime: session.runtime, history: nil, dataDirectory: directory)
        #expect(model.canDelete(spare))
        var duringImport: Bool?
        _ = await session.runtime.passwords.store.importCSV(try csv(2), into: spare, chunk: 1, progress: { done, _ in
            if done == 1 { duringImport = model.canDelete(spare) }
        })
        #expect(duringImport == false, "読み込みのあいだに、読み込み先のプロファイルを消せる")
        #expect(model.canDelete(spare))
    }

    // MARK: - 裏へ回ったタブの遅いダウンロード

    /// 利用者がコマンドバーから開いた書き出し（サーバーが 15 秒以上かけてファイルを作る）から別のタブへ移っても、
    /// その移動の応答のダウンロードは始める。許すのは時刻の窓ではなく、利用者が始めた移動ごと（リダイレクトを含め、その移動のあいだ）。
    /// 元のテストは移動なしに `allowsDownload` を直接呼んでいたが、移動ごとに覚える作りでは、移動のない 16 秒後の一番上の枠の
    /// ダウンロードは「利用者が始めていないもの」として預かる（下のテスト）ため、移動を通して確かめる形に直した。
    /// 時計は `runtime.now` で進める（16 秒眠らない）
    @Test func 利用者が始めた移動の応答は_15秒より後でも裏のタブで始める() async throws {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let exporter = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests Regression "),
                                 downloadsDirectory: directory.appending(path: "Downloads"))
        var clock = Date()
        runtime.now = { clock }
        let shownView = try #require(runtime.view(for: shown))
        let exporterView = try #require(runtime.view(for: exporter))
        let window = offscreenWindow()
        window.contentView = shownView
        defer { window.close() }
        let webView = exporterView.webView
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        let export = URL(string: "https://app.example/export")!

        // 利用者がコマンドバーから開いた（load と同じく操作を記録）→ 移動の判定 → 移動が始まる
        runtime.noteUserActivation(exporter)
        let action = FakeNavigationAction(url: export, target: frames.main, source: frames.main, type: .other)
        #expect(await runtime.webView(webView, decidePolicyFor: action) == .allow)
        let navigation = NSObject()
        runtime.navigationStarted(exporter, key: ObjectIdentifier(navigation))
        // 書き出しに 1 分かかった。その間に利用者は別のタブへ移った。サーバーのリダイレクトで、移動の判定がもう一度来る
        clock += 60
        let redirect = FakeNavigationAction(url: URL(string: "https://files.app.example/export.csv")!, target: frames.main, source: frames.main, type: .other)
        #expect(await runtime.webView(webView, decidePolicyFor: redirect) == .allow)
        #expect(!browser.isDisplayed(exporter))
        let policy = await runtime.downloadResponsePolicy(webView, url: URL(string: "https://files.app.example/export.csv")!, isMainFrame: true)
        #expect(policy == .download, "利用者が始めた書き出しのダウンロードを、60 秒後には始めなかった")
        #expect(runtime.heldDownloadCount(exporter) == 0, "利用者が始めたものを預かった（確認を出す）")

        // （WKNavigationResponse は自分では作れないので、応答の判定は downloadResponsePolicy を直接呼ぶ）
        // その移動が終わったあと、ページが自分で始めた移動の応答は、すぐには始めず預かる（捨てない）
        runtime.navigationEnded(exporter, key: ObjectIdentifier(navigation))
        let scripted = FakeNavigationAction(url: URL(string: "https://app.example/again")!, target: frames.main, source: frames.main, type: .other)
        #expect(await runtime.webView(webView, decidePolicyFor: scripted) == .allow)
        let next = NSObject()
        runtime.navigationStarted(exporter, key: ObjectIdentifier(next))
        let again = await runtime.downloadResponsePolicy(webView, url: URL(string: "https://app.example/again")!, isMainFrame: true)
        #expect(again == .download)
        #expect(runtime.heldDownloadCount(exporter) == 1, "ページが自分で始めたダウンロードを、預からずに始めた")
        // 移ったら捨てる
        exporterView.webView.loadHTMLString("<p>next</p>", baseURL: URL(string: "https://app.example/next")!)
        #expect(await waitUntil(timeout: .seconds(10)) { runtime.heldDownloadCount(exporter) == 0 })
    }

    /// 裏のタブのページが利用者の操作なしに始めたダウンロード（JS の a.download）は、黙って捨てずに預かり、タブに確認を出す
    /// （表示したときに見える）。断れば保存しない。許可すれば保存する。ページを移ったら捨てる
    @Test func 裏のタブが始めたダウンロードは預かり_確認で許可したときだけ保存する() async throws {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let downloads = directory.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests Regression "),
                                 downloadsDirectory: downloads)
        let shownView = try #require(runtime.view(for: shown))
        let view = try #require(runtime.view(for: background))
        let window = offscreenWindow()
        window.contentView = shownView
        defer { window.close() }
        view.webView.loadHTMLString("<p>report</p>", baseURL: URL(string: "https://app.example/reports")!)
        #expect(await waitUntil(timeout: .seconds(10)) { !view.webView.isLoading && view.webView.url?.host() == "app.example" })
        #expect(!browser.isDisplayed(background))

        func startDownload(_ name: String) async throws {
            _ = try await runJS(view.webView, """
                const a = document.createElement('a');
                a.href = URL.createObjectURL(new Blob(['secret,report'], { type: 'text/csv' }));
                a.download = '\(name)';
                document.body.appendChild(a);
                a.click();
                return true
                """)
        }
        func saved() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) ?? [] }

        // 1. 断る
        try await startDownload("declined.csv")
        #expect(await waitUntil(timeout: .seconds(30)) { view.prompts.count == 1 }, "裏のタブのダウンロードを、確認を出さずに捨てた")
        #expect(runtime.heldDownloadCount(background) == 1)
        #expect(runtime.downloads.items.isEmpty, "確認の前に保存を始めた")
        window.contentView = view // 利用者がタブを表示した
        try await view.prompts.first?.press(0)
        #expect(await waitUntil(timeout: .seconds(5)) { runtime.heldDownloadCount(background) == 0 })
        #expect(runtime.downloads.items.isEmpty)
        #expect(saved().isEmpty)

        // 2. 許可する
        window.contentView = shownView
        try await startDownload("approved.csv")
        #expect(await waitUntil(timeout: .seconds(30)) { view.prompts.count == 1 })
        window.contentView = view
        try await view.prompts.first?.press(1)
        #expect(await waitUntil(timeout: .seconds(30)) { runtime.downloads.items.first?.status == .finished })
        #expect(saved() == ["approved.csv"])
        #expect(runtime.heldDownloadCount(background) == 0)

        // 3. 預かったままページを移ると捨てる
        window.contentView = shownView
        try await startDownload("left.csv")
        #expect(await waitUntil(timeout: .seconds(30)) { view.prompts.count == 1 })
        view.webView.loadHTMLString("<p>other</p>", baseURL: URL(string: "https://other.example/")!)
        // 全体のテストと並ぶとページの確定が遅れることがあるので、確定を待ってから確かめる
        #expect(await waitUntil(timeout: .seconds(30)) { !view.webView.isLoading && view.webView.url?.host() == "other.example" })
        #expect(await waitUntil(timeout: .seconds(5)) { runtime.heldDownloadCount(background) == 0 }, "ページを移っても預かったまま")
        #expect(await waitUntil(timeout: .seconds(5)) { view.prompts.isEmpty }, "ページを移っても確認が残った")
        #expect(saved() == ["approved.csv"])
        #expect(runtime.downloads.items.count == 1)
    }

    /// 1 つのタブで預かるのは 3 件まで。超えた分は断る（確認を積み上げない）。タブを閉じたら捨てる
    @Test func 預かるダウンロードは1タブ3件まで_タブを閉じたら捨てる() async throws {
        let browser = Browser(state: .initial())
        _ = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let background = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = TabRuntime(browser: browser, directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests Regression "),
                                 downloadsDirectory: directory.appending(path: "Downloads"))
        let view = try #require(runtime.view(for: background))
        let frames = try await FrameCollector.collect(origin: "https://app.example/")
        for n in 0..<TabRuntime.maxHeldDownloads {
            let action = FakeNavigationAction(url: URL(string: "https://app.example/\(n)")!, target: frames.main, source: frames.main, type: .other)
            #expect(await runtime.webView(view.webView, decidePolicyFor: action) == .allow)
            #expect(await runtime.downloadResponsePolicy(view.webView, url: URL(string: "https://app.example/\(n)")!, isMainFrame: true) == .download)
        }
        #expect(runtime.heldDownloadCount(background) == TabRuntime.maxHeldDownloads)
        #expect(await runtime.downloadResponsePolicy(view.webView, url: URL(string: "https://app.example/over")!, isMainFrame: true) == .cancel)
        runtime.discard([background], removeSavedState: true)
        #expect(runtime.heldDownloadCount(background) == 0)
    }

    // MARK: - 取り直したリストの trusted- の範囲

    /// 範囲の外のドメインが 1 つでも並ぶと、範囲の中のドメイン（www.youtube.com）の分まで規則ごと捨てる。
    /// uBO の YouTube の規則は `www.youtube.com,m.youtube.com,music.youtube.com,youtube-nocookie.com##+js(trusted-…)` の形で直されることが多い
    @Test func 取り直したYouTubeのtrustedは_m_youtubeと並んでもwwwには当てる() throws {
        let bundled = try #require(ContentBlocker.bundledSet())
        let scope = bundled.scriptlets.trustedDomains
        #expect(!ScriptletIndex.covers(scope, "m.youtube.com"))
        #expect(!ScriptletIndex.covers(scope, "music.youtube.com"))
        #expect(!ScriptletIndex.covers(scope, "www.youtube-nocookie.com"))
        var downloaded = ScriptletIndex()
        downloaded.add(lines: ["www.youtube.com,m.youtube.com,music.youtube.com##+js(trusted-replace-fetch-response, /\"adPlacements.*?\\]/, , player?)"],
                       trusted: true, trustedScope: scope)
        #expect(!downloaded.calls(for: "www.youtube.com").isEmpty, "m.youtube.com と並んだため、www.youtube.com の新しい trusted- の規則も捨てた")
        // 範囲の外のドメインには当てない
        #expect(downloaded.calls(for: "m.youtube.com").isEmpty)
        #expect(downloaded.calls(for: "music.youtube.com").isEmpty)

        // `~` の除外は、範囲の中のドメインに絞ったあとも効く。範囲の中が残らないものと、ドメインのないものは捨てる
        var mixed = ScriptletIndex()
        mixed.add(lines: [
            "www.youtube.com,bank.example,~embed.www.youtube.com##+js(trusted-set, kept, json:1)",
            "bank.example,shop.example##+js(trusted-set, outside, json:2)",
            "~bank.example##+js(trusted-set, generic, json:3)",
        ], trusted: true, trustedScope: ["www.youtube.com"])
        #expect(mixed.calls(for: "www.youtube.com").map { mixed.calls[$0] } == [["trusted-set-constant", "kept", "json:1"]])
        #expect(mixed.calls(for: "embed.www.youtube.com").isEmpty, "~ の除外が効かない")
        #expect(mixed.calls(for: "bank.example").isEmpty)
        #expect(mixed.calls(for: "shop.example").isEmpty)
        #expect(mixed.genericCalls().isEmpty)
        #expect(mixed.discarded == 2)
    }

    // MARK: - プロファイルを消すと、ほかのプロファイルの振り分けの学習も消える

    @Test func プロファイルを消しても_ほかのプロファイルの振り分けの学習は残る() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: TestKeychain.service("VamosTests Regression "))
        let browser = session.browser
        _ = browser.createSpace(name: "Work", color: SpaceColor.swatches[1], profileID: browser.state.profiles[0].id)
        var clock = Date()
        session.routing.now = { clock }
        session.routing.router.now = { clock }
        let tab = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(session.runtime.view(for: tab))
        view.webView.loadHTMLString("<title>Docs</title>", baseURL: URL(string: "https://docs.example/a")!)
        _ = await waitUntil(timeout: .seconds(45)) { !view.webView.isLoading && view.webView.url?.host() == "docs.example" }
        clock += 120
        session.saveEverything()
        let before = try Data(contentsOf: directory.appending(path: "routing.json"))
        let model = try #require(SpaceRouter.decode(before, now: clock))
        let hash = RoutingFeatures.hash(.init(group: .domain, key: "docs.example", value: 1), salt: model.salt)
        #expect(String(decoding: before, as: UTF8.self).contains(hash))

        // 使っていない別のプロファイルを作って消す
        let spare = browser.createProfile(name: "Spare")
        browser.deleteProfile(spare)
        session.saveEverything()
        let after = String(decoding: try Data(contentsOf: directory.appending(path: "routing.json")), as: UTF8.self)
        #expect(after.contains(hash), "空のプロファイルを消しただけで、Personal の振り分けの学習がすべて消えた")
        #expect(try #require(SpaceRouter.decode(Data(after.utf8), now: clock)).salt == model.salt, "プロファイルを消しただけで塩が替わった")
        // 利用者の「履歴を消す」は、これまでどおりすべて消す
        session.history.clear(profileID: browser.state.profiles[0].id, source: .user)
        session.saveEverything()
        let cleared = String(decoding: try Data(contentsOf: directory.appending(path: "routing.json")), as: UTF8.self)
        #expect(!cleared.contains(hash))
    }
}
