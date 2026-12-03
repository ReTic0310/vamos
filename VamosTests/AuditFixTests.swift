import Foundation
import Testing
import WebKit
@testable import Vamos

/// 監査（docs/AUDIT-2026-12-04.md）で見つかった落ちる・固まる箇所の回帰テスト
@MainActor
struct AuditFixTests {
    private func tempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "VamosAudit-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - E-1 ファビコンの sizes

    /// `sizes="-9223372036854775808x1"` で `abs(size - 64)` があふれて Vamos 全体が落ちた
    @Test func ファビコンのsizesは範囲に収めてから比べる() {
        #expect(FaviconStore.declaredSize("-9223372036854775808x1") == 0)
        #expect(FaviconStore.declaredSize("99999999999999999999999999x1") == FaviconStore.maxDeclaredSize)
        #expect(FaviconStore.declaredSize("9223372036854775807x9223372036854775807") == FaviconStore.maxDeclaredSize)
        #expect(FaviconStore.declaredSize("32x32 64x64") == 32)
        #expect(FaviconStore.declaredSize("64X64") == 64)
        #expect(FaviconStore.declaredSize("any") == nil)
        #expect(FaviconStore.declaredSize("") == nil)
        #expect(FaviconStore.declaredSize("-x1") == nil)
        #expect(FaviconStore.declaredSize("１２x１２") == nil)
        #expect(FaviconStore.declaredSize("+32x32") == nil)
        // 点数の計算そのものが落ちない
        for sizes in ["-9223372036854775808x1", "-9223372036854775744x1", "9223372036854775807x1", "0x0", "any", "16x16"] {
            #expect(FaviconStore.score(sizes: sizes, rel: "icon") >= 0)
        }
        #expect(FaviconStore.score(sizes: "", rel: "apple-touch-icon") == 180 - FaviconStore.pixelSize)
        #expect(FaviconStore.score(sizes: "64x64", rel: "icon") == 0)
    }

    // MARK: - E-2 ファビコンの大きさの上限

    /// 終わらない応答でも、上限を超えたところで読むのをやめる（すべてを読んでから比べない）
    @Test func ファビコンは上限を超えたら読むのをやめる() async throws {
        let produced = Counter()
        let endless = AsyncStream<UInt8> { continuation in
            Task {
                // 終わらない応答（上限の 4 倍まで流して、読む側が止めたかを見る）
                for _ in 0..<4_000 {
                    produced.add()
                    if case .terminated = continuation.yield(7) { return }
                    await Task.yield()
                }
                continuation.finish()
            }
        }
        await #expect(throws: FaviconStore.TooLarge.self) { try await FaviconStore.collect(endless, limit: 1_000) }
        let small = AsyncStream<UInt8> { continuation in
            for byte in [UInt8](repeating: 1, count: 1_000) { continuation.yield(byte) }
            continuation.finish()
        }
        #expect(try await FaviconStore.collect(small, limit: 1_000).count == 1_000)
        #expect(FaviconStore.maxIconBytes == 1_000_000)
        #expect(FaviconStore.fetchTimeLimit > 0 && FaviconStore.fetchTimeLimit <= 60)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    // MARK: - ページが決める数のあふれ

    /// ダウンロードの大きさ（Content-Length）を Int64 で足すとあふれて落ちた
    @Test func ダウンロードの進み具合は大きな値でも落ちない() {
        let huge = Int64.max
        let fraction = DownloadManager.overallFraction([(completed: huge, total: huge), (completed: 1, total: huge), (completed: -5, total: 10)])
        #expect(fraction.map { $0.isFinite && $0 >= 0 && $0 <= 1 } == true)
        #expect(DownloadManager.overallFraction([(completed: 0, total: -1)]) == nil)
        #expect(DownloadManager.overallFraction([(completed: 50, total: 100)]) == 0.5)
    }

    @Test func 拡大率の表示は数でない値でも落ちない() {
        #expect(SiteZoom.percent(1.25) == "125%")
        #expect(SiteZoom.percent(.nan) == "100%")
        #expect(SiteZoom.percent(.infinity) == "100%")
        #expect(!SiteZoom.percent(1e300).isEmpty)
    }

    // MARK: - E-8 パスワードの候補の位置

    @Test func 欄の位置のNaNや無限大は描ける値にする() {
        let bad = CGRect(x: CGFloat.nan, y: .infinity, width: -.infinity, height: 1e300)
        let clean = TabView.sanitizedFieldRect(bad)
        #expect([clean.origin.x, clean.origin.y, clean.width, clean.height].allSatisfy { $0.isFinite })
        #expect(clean.width >= 0 && clean.height <= TabView.maxFieldCoordinate)
        let normal = CGRect(x: 10, y: 20, width: 200, height: 30)
        #expect(TabView.sanitizedFieldRect(normal) == normal)
    }

    // MARK: - E-9 Security が理由を返さなかったとき

    @Test func 鍵の決まりを作れず理由もないときは落ちずに投げる() {
        let error = KeyAccess.failure(nil)
        #expect((error as? CocoaError)?.code == .featureUnsupported)
    }

    // MARK: - E-5 重なった ID

    /// 壊れた・手で直した state.json で Space やタブの ID が重なっていても、読み込みで直す（振り分けの辞書で止まらない）
    @Test func 重なったSpaceとタブのIDは読み込みで直す() {
        var state = BrowserState.initial()
        let space = state.spaces[0]
        let tab = Tab(id: UUID(), url: URL(string: "https://a.example/")!, title: "A", customTitle: nil, savedURL: nil, lastActiveAt: Date())
        let folder = Folder(id: UUID(), name: "F", isOpen: true, children: [.tab(tab)])
        var copy = space
        copy.name = "写し"
        copy.tabs = [tab, tab]
        copy.pinned = [.folder(folder), .folder(folder)]
        state.spaces = [space, copy]
        state.profiles[0].favorites = [tab]

        let repaired = state.repaired()
        #expect(Set(repaired.spaces.map(\.id)).count == 2)
        #expect(repaired.spaces.map(\.name) == [space.name, "写し"])
        var ids: [UUID] = repaired.profiles[0].favorites.map(\.id)
        for s in repaired.spaces {
            ids += s.tabs.map(\.id)
            ids += s.pinned.flatMap { node -> [UUID] in
                if case .folder(let f) = node { return [f.id] + f.children.map(\.id) }
                return [node.id]
            }
        }
        #expect(ids.count == 1 + 2 + 4)
        #expect(Set(ids).count == ids.count)
        // 中身（URL）は消さない
        #expect(repaired.spaces[1].tabs.map(\.url) == [tab.url, tab.url])
        // もう一度直しても変わらない
        #expect(repaired.repaired() == repaired)
    }

    @Test func 振り分けは同じSpaceが重なっても止まらない() {
        let a = UUID(), b = UUID()
        let feature = RoutingFeatures.Feature(group: .domain, key: "example.com", value: 1)
        var model = RoutingModel()
        let example = RoutingExample(features: [feature], salt: model.salt, spaces: [a, b, a, b], rules: [.pinned: [a]])
        #expect(example.spaces == [a, b])
        model.train(example, label: a, weight: 1, now: Date(), tuning: .standard)
        var raw = example
        raw.spaces = [a, a, b]
        let evaluation = model.evaluate(raw, now: Date(), tuning: .standard)
        #expect(evaluation.best == a)
    }

    // MARK: - E-6 広告ブロックの索引

    /// ディスクから読んだ索引が範囲の外の番号を指していたら使わない（添字で落ちない）
    @Test func 範囲の外を指す広告ブロックの索引は使わない() throws {
        var index = ScriptletIndex()
        index.add(lines: ["example.com##+js(set, a, 1)", "##+js(nobab)"], trusted: false)
        #expect(index.isValid)
        var broken = index
        broken.filters[0].call = 99
        #expect(!broken.isValid)
        var badDomain = index
        badDomain.byDomain["example.com"] = [42]
        #expect(!badDomain.isValid)
        var badException = index
        badException.exceptions["x.com"] = [7]
        #expect(!badException.isValid)
        var allException = index
        allException.exceptions["x.com"] = [-1]
        #expect(allException.isValid)

        // 壊れた索引を current/ に置いても、読む側は使わない
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let updater = BlockerUpdater(directory: directory, sources: [])
        let current = directory.appending(path: "current", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let manifest = BlockerManifest(converter: FilterConverter.version, generation: "t", parts: [], lists: [], built: nil)
        try encoder.encode(manifest).write(to: current.appending(path: "manifest.json"))
        try JSONEncoder().encode(broken).write(to: current.appending(path: "\(BlockerManifest.scriptletFile).json"))
        #expect(updater.currentSet() == nil)
        try JSONEncoder().encode(index).write(to: current.appending(path: "\(BlockerManifest.scriptletFile).json"))
        #expect(updater.currentSet() != nil)

        // 作る側も、範囲の外の番号を捨てる
        let source = ScriptletLibrary.source(calls: index.calls, plan: ["": [0, 99]])
        #expect(!source.isEmpty)
    }

    // MARK: - E-7 翻訳の言語のデータ

    /// `translationTask` が呼ばれなくても、待っている呼び出しは必ず 1 回だけ返る
    @Test func 翻訳の取り込みは始まらなければ時間で返る() async {
        var gateRef: TranslationDownload.Gate?
        var finished = 0
        let result = await withCheckedContinuation { continuation in
            let gate = TranslationDownload.Gate(continuation)
            gate.onFinish = { finished += 1 }
            gateRef = gate
            gate.armStartTimeout(.milliseconds(50))
        }
        #expect(result == false)
        #expect(finished == 1)
        // あとから来た答えやビューが消えた知らせは、何もしない（2 回返して落ちない）
        gateRef?.finish(true)
        gateRef?.finish(false)
        #expect(finished == 1)
        #expect(gateRef?.isFinished == true)
    }

    @Test func 翻訳の取り込みは始まったら利用者の答えを待つ() async {
        var gateRef: TranslationDownload.Gate?
        let result = await withCheckedContinuation { continuation in
            let gate = TranslationDownload.Gate(continuation)
            gateRef = gate
            gate.markStarted()
            gate.armStartTimeout(.milliseconds(20))
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(200))
                gate.finish(true)
            }
        }
        #expect(result == true)
        #expect(gateRef?.isFinished == true)
    }

    // MARK: - E-10 sourceFrame

    /// WebKit は始めた枠のない移動で `sourceFrame` に nil を返しうる。読む関数は nil を nil として返す（落ちない）
    @Test func 始めた枠は実際の移動で読める() async throws {
        let probe = SourceFrameProbe()
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = probe
        webView.loadHTMLString("<a id=l href='https://link.invalid/'>l</a>", baseURL: URL(string: "https://source.invalid/")!)
        #expect(await waitUntil { probe.seen.count >= 1 })
        _ = await waitUntil { !webView.isLoading }
        _ = try? await webView.evaluateJavaScript("document.getElementById('l').click(); true")
        #expect(await waitUntil { probe.seen.count >= 2 })
        // ページの中のリンクは、始めた枠（一番上）を持つ
        #expect(probe.seen.last == .some(true))
        // 確かめた結果を残す（API から始めた移動の値は WebKit の版で変わりうるので、決めつけない）
        try? "\(probe.seen)".write(to: FileManager.default.temporaryDirectory.appending(path: "vamos-sourceframe.txt"), atomically: true, encoding: .utf8)
    }

    @MainActor
    final class SourceFrameProbe: NSObject, WKNavigationDelegate {
        /// 移動ごとに、始めた枠があり一番上か（nil は枠なし）
        var seen: [Bool?] = []
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            seen.append(TabRuntime.sourceFrame(of: action).map(\.isMainFrame))
            return action.request.url?.host == "link.invalid" ? .cancel : .allow
        }
    }

    // MARK: - F-22 位置情報

    /// 位置情報は実装しない（要件定義書 9.9）。WebKit は委譲先がなければ確認を出さずに断るので、ページには権限のエラー（1）が返る。
    /// 位置情報の権限と使用目的の文も持たない
    @Test func 位置情報はページに権限のエラーを返す() async throws {
        let f = RuntimeFixture()
        defer { f.tearDown() }
        let id = f.browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let view = try #require(f.runtime.view(for: id))
        view.webView.loadHTMLString("<p>geo</p>", baseURL: URL(string: "https://geo.invalid/")!)
        _ = await waitUntil(timeout: .seconds(30)) { !view.webView.isLoading && view.webView.url?.host() == "geo.invalid" }
        let code = try await runJS(view.webView, """
            if (!window.isSecureContext || !navigator.geolocation) return -1;
            return await new Promise(resolve => navigator.geolocation.getCurrentPosition(
              () => resolve(0), error => resolve(error.code), { timeout: 5000 }));
            """, timeoutMS: 10_000)
        #expect((code as? Int) == 1)
        let entitlements = Bundle.main.object(forInfoDictionaryKey: "NSLocationUsageDescription")
        #expect(entitlements == nil)
        #expect(Bundle.main.object(forInfoDictionaryKey: "NSLocationWhenInUseUsageDescription") == nil)
    }

    // MARK: - E-3 パスワードの使った日時

    private struct PasswordFile: Codable {
        var entries: [PasswordEntry]
        var neverSave: [PasswordNeverSave]
    }

    private func seedPasswords(_ file: URL, profileID: UUID) throws -> PasswordEntry {
        let entry = PasswordEntry(id: UUID(), profileID: profileID, origin: "https://site.example", username: "tao",
                                  createdAt: Date(timeIntervalSince1970: 1_800_000_000), lastUsedAt: nil, fingerprint: nil)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(PasswordFile(entries: [entry], neverSave: [])).write(to: file)
        return entry
    }

    private func storedLastUsed(_ file: URL) throws -> Date? {
        try JSONDecoder().decode(PasswordFile.self, from: Data(contentsOf: file)).entries.first?.lastUsedAt
    }

    private func passwordBackups(_ directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "backups").path)) ?? []).filter { $0.hasPrefix("passwords-") }
    }

    /// 自動入力のたびにメインで fsync し、控えも増やしていた。使った日時はまとめて書き、控えは取らない
    @Test func 使った日時はまとめて書き_控えを増やさない() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "passwords.json")
        let entry = try seedPasswords(file, profileID: UUID())
        let store = PasswordStore(file: file, service: TestKeychain.service("Vamos Passwords Test "))
        store.usedSaveDelay = .milliseconds(200)
        let used = Date(timeIntervalSince1970: 1_800_000_100)
        for i in 0..<5 { store.markUsed(entry.id, at: used.addingTimeInterval(Double(i))) }
        // その場では書かない（画面の値は変わる）
        #expect(try storedLastUsed(file) == nil)
        #expect(store.entry(entry.id)?.lastUsedAt == used.addingTimeInterval(4))
        #expect(store.hasPendingUsedSave)
        // 少しあとに 1 回で書く
        #expect(await waitUntil { (try? self.storedLastUsed(file)) == used.addingTimeInterval(4) })
        #expect(!store.hasPendingUsedSave)
        #expect(passwordBackups(directory).isEmpty)
    }

    @Test func 中身の変更はすぐ書き_たまった使った日時も一緒に書く() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "passwords.json")
        let profile = UUID()
        let entry = try seedPasswords(file, profileID: profile)
        let store = PasswordStore(file: file, service: TestKeychain.service("Vamos Passwords Test "))
        store.usedSaveDelay = .seconds(3600)
        let used = Date(timeIntervalSince1970: 1_800_000_200)
        store.markUsed(entry.id, at: used)
        #expect(try storedLastUsed(file) == nil)
        // 「保存しない」の追加は中身の変更：その場で書き、控えも取る
        store.addNeverSave(profileID: profile, origin: PasswordOrigin("https://other.example")!)
        let written = try JSONDecoder().decode(PasswordFile.self, from: Data(contentsOf: file))
        #expect(written.neverSave.count == 1)
        #expect(written.entries.first?.lastUsedAt == used)
        #expect(passwordBackups(directory).count == 1)
        #expect(!store.hasPendingUsedSave)
        // flush は、ためたものがなければ書かない
        store.markUsed(entry.id, at: used.addingTimeInterval(1))
        store.flush()
        #expect(try storedLastUsed(file) == used.addingTimeInterval(1))
        #expect(passwordBackups(directory).count == 1)
    }

    /// 終了・スリープの書き切り（saveEverything）で、まとめていた使った日時を書く
    @Test func 終了とスリープの書き切りで使った日時を書く() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "passwords.json")
        let entry = try seedPasswords(file, profileID: UUID())
        let session = AppSession(directory: directory, dataStores: .memory, passwordService: TestKeychain.service("Vamos Passwords Test "))
        let store = session.runtime.passwords.store
        store.usedSaveDelay = .seconds(3600)
        let used = Date(timeIntervalSince1970: 1_800_000_300)
        store.markUsed(entry.id, at: used)
        #expect(try storedLastUsed(file) == nil)
        session.saveEverything()
        #expect(try storedLastUsed(file) == used)
    }

    // MARK: - E-4 履歴の起動

    /// 履歴のファイルの検査と読み込みを待たずに起動でき、その間の記録は失わない
    @Test func 履歴は読み込みを待たずに記録でき_あとで当てる() async throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "history.sqlite")
        let profile = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        do {
            let store = HistoryStore(file: file, now: t0)
            store.record(profileID: profile, url: URL(string: "https://before.example/")!, title: "前", weight: 1, at: t0)
            store.flush()
        }
        let store = HistoryStore(file: file, now: t0)
        // 受け取る前の記録はためるだけ（待たない）
        store.record(profileID: profile, url: URL(string: "https://before.example/")!, title: nil, weight: 1, at: t0)
        store.record(profileID: profile, url: URL(string: "https://during.example/")!, title: nil, weight: 1, at: t0)
        store.updateTitle(profileID: profile, url: URL(string: "https://during.example/")!, title: "途中")
        // 裏で読み終わったら、メインで受け取ってためた記録を当てる
        #expect(await waitUntil { store.hasLoaded })
        let entries = store.all(profileID: profile)
        #expect(Set(entries.map(\.title)) == ["前", "途中"])
        // 前からあった項目に重みが足される（読み込んだ値の上に当てる）
        #expect((entries.first { $0.title == "前" }?.score ?? 0) > 1.5)
        store.flush()
        #expect(Set(HistoryStore(file: file, now: t0).all(profileID: profile).map(\.title)) == ["前", "途中"])
    }

    @Test func 履歴の読み込みの前に終了しても書き切る() throws {
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "history.sqlite")
        let profile = UUID()
        do {
            let store = HistoryStore(file: file)
            store.record(profileID: profile, url: URL(string: "https://quit.example/")!, title: "すぐ終了", weight: 1)
            store.flush()
        }
        #expect(HistoryStore(file: file).all(profileID: profile).map(\.title) == ["すぐ終了"])
    }
}
