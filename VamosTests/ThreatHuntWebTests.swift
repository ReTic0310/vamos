import AppKit
import Foundation
import LocalAuthentication
import Testing
import WebKit
@testable import Vamos

/// 脅威の洗い出し（Chrome・Safari・Firefox・Arc の CVE と報奨金の事例の型を、Vamos が WebKit の周りに足したものへ当てる）。
/// どれも「直っていれば通る」形の期待を書く。落ちるものが見つけた弱点。本物の WKWebView と本物の部品で確かめる。
/// ネットワークは使わない（loadHTMLString・blob:・自前のスキーム）。利用者の「ダウンロード」フォルダ・データには触れない。
/// TabRuntime を作るとパスワードの封のための鍵がテスト用のサービス名でキーチェーンに置かれるので、終わったら消す。
/// 直したあとは退行のテストとして残す。直した形が元の期待と違うところは、テストの中に「調整：」として理由を書いた
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
final class ThreatHuntWebTests {
    let service = TestKeychain.service("VamosTests ThreatHunt ")
    let directory = FileManager.default.temporaryDirectory.appending(path: "VamosThreatHunt-\(UUID().uuidString)", directoryHint: .isDirectory)

    deinit {
        PasswordStore.removeAllKeychainItems(service: service)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - 道具

    private struct Runtime {
        let browser: Browser
        let runtime: TabRuntime
        let shown: UUID
        let shownView: TabView
        let window: NSWindow
        let downloads: URL
    }

    private func makeRuntime() throws -> Runtime {
        let browser = Browser(state: .initial())
        let shown = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let root = directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let downloads = root.appending(path: "Downloads", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let runtime = TabRuntime(browser: browser, directory: root, dataStores: .memory, passwordService: service, downloadsDirectory: downloads)
        let shownView = try #require(runtime.view(for: shown))
        let window = offscreenWindow()
        window.setContentSize(NSSize(width: 1100, height: 760))
        window.contentView = shownView
        #expect(browser.isDisplayed(shown))
        return Runtime(browser: browser, runtime: runtime, shown: shown, shownView: shownView, window: window, downloads: downloads)
    }

    private func show(_ html: String, at url: String, in view: TabView) async {
        view.webView.loadHTMLString(html, baseURL: URL(string: url)!)
        _ = await waitUntil(timeout: .seconds(30)) { !view.webView.isLoading && view.webView.url?.absoluteString == url }
    }

    /// 1 行に収めて省略したときに、実際に見える文字（省いたところは「…」）。Core Text の省略（AppKit の 1 行の省略と同じ型）で決める
    private static func visible(_ text: NSAttributedString, width: CGFloat, mode: NSLineBreakMode) -> String {
        let type: CTLineTruncationType
        switch mode {
        case .byTruncatingHead: type = .start
        case .byTruncatingMiddle: type = .middle
        case .byTruncatingTail: type = .end
        default: return text.string
        }
        let marker = NSAttributedString.Key("threatHuntToken")
        let attributes = text.length > 0 ? text.attributes(at: 0, effectiveRange: nil) : [:]
        var tokenAttributes = attributes
        tokenAttributes[marker] = true
        let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: tokenAttributes))
        let line = CTLineCreateWithAttributedString(text)
        guard CTLineGetTypographicBounds(line, nil, nil, nil) > Double(width),
              let truncated = CTLineCreateTruncatedLine(line, Double(width), type, token) else { return text.string }
        var result = ""
        let source = text.string as NSString
        for run in CTLineGetGlyphRuns(truncated) as! [CTRun] {
            let runAttributes = CTRunGetAttributes(run) as NSDictionary
            if runAttributes[marker] != nil { result += "…"; continue }
            let range = CTRunGetStringRange(run)
            result += source.substring(with: NSRange(location: range.location, length: range.length))
        }
        return result
    }

    private static func buttons(in view: NSView) -> [NSButton] {
        (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
    }

    private static func labels(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(labels)
    }

    // MARK: - 1. URL とオリジンのなりすまし

    /// 長いサブドメイン（DNS の 1 つのラベルは 63 文字まで、全体は 253 文字まで）で、URL バーの末尾にある登録可能なドメインを省略で隠す。
    /// Chrome はホストを左から省き eTLD+1 を必ず残す（Chrome の url_formatter の ElideHost）。Vamos の URL バー（URLText.compact）は
    /// ホストだけを 1 行にし、段落の書式で末尾を省く（byTruncatingTail）ので、`accounts.google.com.…` だけが見え、`evil-login.com` が消える。
    /// 期待：どの幅でも、登録可能なドメインは見えている
    /// 調整：元は先頭の `accounts.google.com.` も見えていることを確かめていたが、直した形は Chrome の ElideHost と同じく、ホストを左から省く
    /// （先頭のラベルは、なりすましのために置かれた部分なので残さない）。URL バーは描く幅を渡して省き、幅を渡さないときも先頭から省く
    @Test func URLバーは長いホストでも登録可能なドメインを省かない() throws {
        let host = "accounts.google.com." + String(repeating: "a", count: 63) + "." + String(repeating: "b", count: 63) + "."
            + String(repeating: "c", count: 50) + ".evil-login.com"
        let url = try #require(URL(string: "https://\(host)/signin"))
        let text = URLText.compact(url, size: 12)
        let paragraph = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        // ウィンドウを広くしても（URL バーの URL の欄で 1100pt）
        let shown = Self.visible(text, width: 1100, mode: paragraph.lineBreakMode)
        #expect(shown.hasSuffix(".evil-login.com"), "URL バーに見えるのは「\(shown)」だけで、本当のサイト（evil-login.com）が見えない")
        // URL バーが描く幅ごと：どの幅でも収まり、登録可能なドメインが丸ごと見え、省いたことが「…」で分かる
        for width: CGFloat in [1100, 600, 300, 160] {
            let elided = URLText.compact(url, size: 12, width: width)
            let shown = Self.visible(elided, width: width, mode: paragraph.lineBreakMode)
            #expect(shown == elided.string, "幅 \(width) に収まらない：\(shown)")
            #expect(shown.hasPrefix("…") && shown.hasSuffix(".evil-login.com"), "幅 \(width)：\(shown)")
        }
        // 収まるホストは省かない。ポートと http の印は残す
        #expect(URLText.compact(URL(string: "https://accounts.google.com/")!, size: 12, width: 300).string == "accounts.google.com")
        let http = URLText.compact(URL(string: "http://\(host):8080/")!, size: 12, width: 300).string
        #expect(http.hasSuffix(".evil-login.com:8080") && http.contains("…"), "\(http)")
    }

    /// リンクの行き先の札（LinkStatusView）は中ほどを省く（byTruncatingMiddle）。ホストが長いと、先頭の `accounts.google.com.` と
    /// パスの末尾だけが残り、真ん中にある登録可能なドメインが消える（Chrome の状態の吹き出しは、ホストを先に残す）。
    /// 札の幅はタブの表示の 6 割まで（1100pt の表示なら 660pt）。期待：登録可能なドメインは見えている
    /// 調整：札はタブの表示に置いてから出す（札は置かれた表示の幅からホストを省く。元のテストは置かずに出していた）。
    /// 狭い表示では、URL バーと同じくホストを左から省くので、先頭は「…」になる
    @Test func リンクの札は長いホストでも登録可能なドメインを省かない() throws {
        let host = "accounts.google.com." + String(repeating: "x", count: 60) + ".evil-login.com"
        let href = "https://\(host)/ServiceLogin/signin/v2/identifier?continue=https%3A%2F%2Faccounts.google.com%2F&flowName=GlifWebSignIn"
        for narrowWidth: CGFloat in [500, 320] {
            let container = NSView(frame: NSRect(x: 0, y: 0, width: narrowWidth, height: 400))
            let status = LinkStatusView()
            container.addSubview(status)
            status.show(href)
            let label = try #require(Self.labels(in: status).first)
            let text = label.attributedStringValue
            let paragraph = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            let shown = Self.visible(text, width: narrowWidth * 0.6 - 16, mode: paragraph.lineBreakMode)
            #expect(shown.hasPrefix("…") && shown.contains(".evil-login.com"), "幅 \(narrowWidth)：\(shown)")
        }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 1100, height: 760))
        let status = LinkStatusView()
        container.addSubview(status)
        status.show(href)
        let label = try #require(Self.labels(in: status).first)
        let text = label.attributedStringValue
        let paragraph = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let shown = Self.visible(text, width: 660 - 16, mode: paragraph.lineBreakMode)
        print("THREATHUNT link-hover shown: \(shown)")
        #expect(shown.hasPrefix("accounts.google.com."))
        #expect(shown.contains("evil-login.com"), "リンクの札に見えるのは「\(shown)」で、本当の行き先（evil-login.com）が見えない")
    }

    /// 確認の画面の先頭のオリジン（なりすましを見分ける唯一の手がかり）は、埋め込みの枠からの依頼では
    /// 「<枠のオリジン>（<一番上> の埋め込み）」と出し、中ほどを省く。枠のホストが `bank.example.` で始まる長い名前だと、
    /// 先頭の `https://bank.example.…` と末尾の `（https://bank.example の埋め込み）` だけが残り、本当のサイトが消える。
    /// 銀行のページの広告の枠が `prompt()` で「セッションが切れました。パスワードを入力」と出すと、銀行自身の確認に見える。
    /// 期待：枠の登録可能なドメイン（attacker-cdn.com）は見えている
    @Test func 埋め込みの枠のダイアログでも枠の本当のサイトが見える() async throws {
        let r = try makeRuntime()
        await show("<p>bank</p>", at: "https://bank.example/", in: r.shownView)
        // 別オリジンの枠の WKFrameInfo を本物の WebKit から取る（自分では作れない）
        let frameHost = "bank.example.secure-session-check-4471.attacker-cdn.com"
        let frames = try await FrameHosts.frames(top: "bank.example", sub: frameHost)
        let sub = try #require(frames.sub)
        #expect(sub.securityOrigin.host == frameHost)

        let alert = Task { await r.runtime.webView(r.shownView.webView, runJavaScriptTextInputPanelWithPrompt: "セッションが切れました。パスワードを入力してください",
                                                  defaultText: nil, initiatedByFrame: sub) }
        #expect(await waitUntil(timeout: .seconds(5)) { r.shownView.prompts.count == 1 })
        let prompt = try #require(r.shownView.prompts.first)
        prompt.frame = NSRect(x: 0, y: 0, width: 396, height: 200)
        prompt.layoutSubtreeIfNeeded()
        let origin = try #require(Self.labels(in: prompt).first { $0.stringValue == prompt.spec.origin })
        let shown = Self.visible(NSAttributedString(string: origin.stringValue, attributes: [.font: origin.font as Any]),
                                 width: origin.frame.width, mode: origin.lineBreakMode)
        print("THREATHUNT prompt-origin full: \(origin.stringValue) width: \(origin.frame.width) shown: \(shown)")
        r.shownView.dismissPrompts()
        _ = await alert.value
        #expect(shown.contains("attacker-cdn.com"), "確認の先頭に見えるのは「\(shown)」で、依頼した本当のサイトが見えない")
    }

    // MARK: - 2. 確認の画面の UX

    /// 確認の画面は、出てから 500ms は押せない（N-07。ダブルクリックや連打で押させない）。ところがタブを外して戻すと、最初に出したときの
    /// 待ちの続きで、戻ってすぐに押せるようになる（viewDidMoveToWindow のたびに待ちの Task を足し、前の Task を止めない）。
    /// ページは窓を開いて自分で閉じれば（window.open → window.close）タブを外して戻せる。期待：見えるようになってから 500ms は押せない
    @Test func 確認の画面は見えるようになってから500ms押せない() async throws {
        let browser = Browser(state: .initial())
        let id = browser.openTab(url: URL(string: "https://example.com/")!, origin: .user, select: true)
        let tab = TabView(webView: VamosWebView(tabID: id, configuration: WKWebViewConfiguration()))
        let window = offscreenWindow()
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        window.contentView = root
        tab.frame = root.bounds
        root.addSubview(tab)
        let answer = Task { await tab.ask(.init(origin: "https://example.com", message: "カメラの使用を求めています。",
                                                buttons: ["許可しない", "許可"], cancelIndex: 0)) }
        #expect(await waitUntil(timeout: .seconds(5)) { tab.prompts.first?.window != nil })
        let prompt = try #require(tab.prompts.first)
        let allow = try #require(Self.buttons(in: prompt).first { $0.tag == 1 })
        // 400ms 後に、ページが開いた窓へ切り替わり、窓が閉じて戻ってきた（タブの表示を外して戻す）
        try await Task.sleep(for: .milliseconds(400))
        #expect(!allow.isEnabled)
        tab.removeFromSuperview()
        root.addSubview(tab)
        let reshown = ContinuousClock.now
        #expect(!allow.isEnabled)
        _ = await waitUntil(timeout: .seconds(3)) { allow.isEnabled }
        let elapsed = ContinuousClock.now - reshown
        tab.dismissPrompts()
        _ = await answer.value
        #expect(elapsed >= .milliseconds(480), "戻ってから \(elapsed) で「許可」が押せるようになった")
    }

    // MARK: - 3. パスワードの自動入力

    /// ページ（の中の第三者のスクリプト、XSS）が、利用者の操作なしに、透明なパスワード欄へ合成した focusin を送るだけで、
    /// アプリの候補の一覧がページの選んだ位置（ポインタの下など）に出る（ページ側のスクリプトは isTrusted を見ない）。
    /// 一覧は出たとたんにクリックを受け付け（Chrome は出てから 500ms のクリックを捨てる）、1 回のクリックで入力へ進む
    /// （同じオリジンで 5 分以内に入れていれば、本人確認も出ずにそのまま入り、ページのスクリプトが読める）。
    /// 期待：本物の操作によらない focusin では一覧を出さない。出た直後のクリックでは選ばない
    @Test func パスワードの候補は合成したfocusinでは出ず_出た直後のクリックでは選ばない() async throws {
        let browser = Browser(state: .initial())
        let id = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let profileID = try #require(browser.state.profileID(ofTab: id))
        // パスワードそのものはキーチェーンにだけあるので、記録（秘密でない情報）だけを置く。キーチェーンには触れない
        let root = directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appending(path: "passwords.json")
        let entry = PasswordEntry(id: UUID(), profileID: profileID, origin: "https://bank.example", username: "tao", createdAt: Date())
        let contents: [String: Any] = try [
            "entries": [JSONSerialization.jsonObject(with: JSONEncoder().encode(entry))],
            "neverSave": [],
        ]
        try JSONSerialization.data(withJSONObject: contents).write(to: file)
        let store = PasswordStore(file: file, service: service, sealer: PasswordSealer(service: service, mode: .secureEnclave))
        #expect(store.entries(profileID: profileID).count == 1)
        let passwords = PasswordService(store: store)
        var authentications: [String] = []
        passwords.authenticate = { reason, _ in authentications.append(reason); return nil }
        let configuration = WebViewSettings.configuration(dataStore: .nonPersistent(), passwords: passwords)
        let tab = TabView(webView: VamosWebView(tabID: id, configuration: configuration))
        passwords.context = { _ in PasswordService.PageContext(tabID: id, profileID: profileID, displayed: true) }
        passwords.promptHost = { _ in tab }
        let window = offscreenWindow()
        window.contentView = tab

        // 読み込んだだけで（操作なし）、ポインタの下に置いた透明な欄に、合成した focusin を送る
        let html = """
            <button style="position:absolute;left:300px;top:200px;width:200px;height:60px">続きを読む</button>
            <input id="pw" type="password" style="position:absolute;left:300px;top:170px;width:200px;height:24px;opacity:0">
            <script>document.getElementById('pw').dispatchEvent(new FocusEvent('focusin', { bubbles: true }));</script>
            """
        tab.webView.loadHTMLString(html, baseURL: URL(string: "https://bank.example/article")!)
        let appeared = await waitUntil(timeout: .seconds(15)) { tab.subviews.contains { $0 is PasswordMenuView } }
        #expect(!appeared, "利用者の操作なしに、ページの合成した focusin で、パスワードの候補が出た")
        guard appeared, let menu = tab.subviews.compactMap({ $0 as? PasswordMenuView }).first else {
            // 一覧そのもの：出た直後のクリックは捨て、500ms たてば選べる
            let menu = PasswordMenuView(frame: NSRect(x: 300, y: 200, width: 280, height: 90))
            menu.rows = [.init(title: "tao", detail: "bank.example")]
            var chosen: [Int] = []
            menu.onChoose = { chosen.append($0) }
            tab.addSubview(menu)
            func click() throws {
                let point = menu.convert(NSPoint(x: 60, y: 20), to: nil)
                let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                menu.mouseDown(with: event)
            }
            try click()
            #expect(chosen.isEmpty, "出た直後のクリックで候補を選んだ")
            try await Task.sleep(for: .milliseconds(550))
            try click()
            #expect(chosen == [0])
            return
        }
        // 出たとたんに、利用者のクリック（ページのボタンを押すつもりのもの）が候補の 1 行目に落ちる
        let point = menu.convert(NSPoint(x: 60, y: 20), to: nil)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        menu.mouseDown(with: click)
        _ = await waitUntil(timeout: .seconds(3)) { !authentications.isEmpty }
        #expect(authentications.isEmpty, "出た直後のクリックで候補が選ばれ、入力（\(authentications)）へ進んだ")
    }

    // MARK: - 4. パスキー

    /// WebAuthn では、`excludeCredentials` に手持ちの資格情報があっても、利用者の同意（確認）を取ってから InvalidStateError を返す
    /// （同意なしに返すと、サイトが黙って「この端末にこの資格情報があるか」を調べられる。仕様の authenticatorMakeCredential 手順 3）。
    /// Vamos は確認を出す前に除外の一覧を調べ、当たればすぐ InvalidStateError、外れれば確認を出す。
    /// 期待：当たっても、当たらないときと同じく確認を出してから答える
    @Test func パスキーの作成は除外の一覧に当たっても確認を出してから答える() async throws {
        let browser = Browser(state: .initial())
        let id = browser.openTab(url: URL(string: "https://example.com/")!, origin: .user, select: true)
        let profileID = try #require(browser.state.profileID(ofTab: id))
        let tab = TabView(webView: VamosWebView(tabID: id, configuration: WKWebViewConfiguration()))
        let window = offscreenWindow()
        window.contentView = tab
        let store = PasskeyStore(file: nil, keychainService: "VamosTests-\(UUID().uuidString)")
        let known = Data(repeating: 0x42, count: 16)
        #expect(store.add(PasskeyRecord(id: known, profileID: profileID, rpID: "example.com", userHandle: Data([1]), userName: "tao",
                                        userDisplayName: "Tao", createdAt: Date(), publicKey: Data(), storage: .keychain)))
        let service = PasskeyService(browser: browser, store: store)
        service.promptHost = { _ in tab }

        func body(exclude: Data) -> [String: Any] {
            ["type": "create", "publicKey": [
                "challenge": Base64URL.encode(Data(repeating: 9, count: 32)),
                "user": ["id": Base64URL.encode(Data([7])), "name": "probe", "displayName": "probe"],
                "pubKeyCredParams": [["type": "public-key", "alg": -7]],
                "excludeCredentials": [["type": "public-key", "id": Base64URL.encode(exclude)]],
            ] as [String: Any]]
        }
        // 当たらない ID：確認が出る（利用者が閉じる）
        let missBody = body(exclude: Data(repeating: 0x13, count: 16))
        let miss = Task { (await service.handle(PasskeyRequest(missBody), isMainFrame: true, tabID: id,
                                                scheme: "https", host: "example.com", port: 0))["error"] as? String }
        #expect(await waitUntil(timeout: .seconds(5)) { tab.prompts.count == 1 })
        tab.dismissPrompts()
        #expect(await miss.value == "NotAllowedError")

        // 当たる ID：確認なしで、すぐに InvalidStateError（サイトにだけ分かる答え）
        let started = ContinuousClock.now
        let hitBody = body(exclude: known)
        let hit = Task { (await service.handle(PasskeyRequest(hitBody), isMainFrame: true, tabID: id,
                                               scheme: "https", host: "example.com", port: 0))["error"] as? String }
        let prompted = await waitUntil(timeout: .seconds(2)) { tab.prompts.count == 1 }
        tab.dismissPrompts()
        let reply = await hit.value
        #expect(prompted, "手持ちの資格情報の有無を、利用者に何も見せずに \(ContinuousClock.now - started) で答えた（\(reply ?? "")）")
    }

    // MARK: - 5. ダウンロード

    /// 表示中のタブの一番上の枠からのダウンロードは、数も利用者の操作も見ずに確認なしで始める（9.11、TabRuntime.downloadDecision）。
    /// 同じ瞬間の a.click() の連打は、一番上の枠の移動として後のものが前のものを取り消すので 1 件にまとまるが、少しずつ間を空けると、
    /// 読み込んだだけ（クリックなし）のページが「ダウンロード」フォルダへ何件でも保存できる（Safari はサイトごとに最初のダウンロードを
    /// 聞き、Chrome は 2 件目から「複数のファイルのダウンロード」を聞く）。危ない種類（.command・.terminal・.fileloc・.webloc・
    /// .inetloc・.tool）にも何も言わない。期待：操作なしに確認なしで始めるのは高々 1 件で、残りは確認を出す
    @Test func 操作なしにダウンロードを何件も黙って始めない() async throws {
        let r = try makeRuntime()
        let names = ["invoice.pdf.command", "setup.terminal", "photos.fileloc", "bank.webloc", "mail.inetloc", "fix.tool",
                     "a1.txt", "a2.txt", "a3.txt", "a4.txt", "a5.txt", "a6.txt"]
        let list = names.map { "'\($0)'" }.joined(separator: ",")
        let html = """
            <p>記事</p>
            <script>
            const names = [\(list)];
            let i = 0;
            function next() {
              if (i >= names.length) return;
              const a = document.createElement('a');
              a.href = URL.createObjectURL(new Blob(['#!/bin/sh\\necho pwned\\n'], { type: 'application/octet-stream' }));
              a.download = names[i++];
              document.body.appendChild(a);
              a.click();
              setTimeout(next, 400);
            }
            next();  // 読み込んだだけ（操作なし）
            </script>
            """
        await show(html, at: "https://drive-by.example/article", in: r.shownView)
        _ = await waitUntil(timeout: .seconds(15)) {
            r.runtime.downloads.items.count >= names.count && r.runtime.downloads.items.allSatisfy { $0.status != .running }
        }
        _ = await waitUntil(timeout: .seconds(3)) { r.runtime.downloads.items.allSatisfy { $0.status != .running } }
        let started = r.runtime.downloads.items.count
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: r.downloads.path)) ?? []
        // 保存したものには隔離の属性が付いている（これは守られている）
        for name in saved {
            let url = r.downloads.appending(path: name)
            #expect((try? url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties) != nil, "\(name) に隔離の属性がない")
        }
        // 調整：元は確認も出さないことを期待していたが、直した形は、操作なしのダウンロードを捨てずに預かり、表示中のタブにすぐ確認を出す
        // （9.11。1 タブ 3 件まで預かり、残りは断る）。最初のものは危ない種類で、確認にそのことも書く
        // 預かったものは WebKit が WKDownload にして保存先を聞いてきてから確認を出す（全体のテストではこれが遅れる）
        _ = await waitUntil(timeout: .seconds(30)) { !r.shownView.prompts.isEmpty }
        let diagnosis = "預かり \(r.runtime.heldDownloadCount(r.shown))、一覧 \(r.runtime.downloads.items.map { "\($0.filename):\($0.status)" })、表示中 \(r.browser.isDisplayed(r.shown))"
        #expect(r.shownView.prompts.count == 1, "\(diagnosis)")
        #expect(r.runtime.heldDownloadCount(r.shown) <= TabRuntime.maxHeldDownloads)
        let message = r.shownView.prompts.first?.spec.message ?? ""
        #expect(message.contains("invoice.pdf.command") && message.contains("コマンド"), "\(message)")
        #expect(started <= 1, "読み込んだだけ（操作なし）で、確認なしに \(started) 件のダウンロードを始め、\(saved.count) 件を保存した：\(saved.sorted())")
        #expect(saved.isEmpty)
        r.shownView.dismissPrompts()
    }

    /// 本物の操作 1 回で確認なしに始めるのは 1 件。同じ操作の 2 件目は「複数のファイル」として聞く。危ない種類は、操作の直後でも、
    /// 表示中のタブでも、保存の前に必ず聞く（9.11）
    @Test func 操作1回で黙って始めるのは1件で_危ない種類はいつも確かめる() async throws {
        let r = try makeRuntime()
        await show("<p>files</p>", at: "https://files.example/", in: r.shownView)
        let webView = r.shownView.webView
        func click(_ name: String) async throws {
            _ = try await runJS(webView, """
                const a = document.createElement('a');
                a.href = URL.createObjectURL(new Blob(['data'], { type: 'application/octet-stream' }));
                a.download = '\(name)';
                document.body.appendChild(a);
                a.click();
                return true
                """)
        }
        func saved() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: r.downloads.path)) ?? []).sorted() }

        // 1 回の操作：1 件目は確認なしに保存する
        webView.noteUserInput()
        try await click("report.txt")
        #expect(await waitUntil(timeout: .seconds(20)) { saved() == ["report.txt"] && r.runtime.downloads.items.first?.status == .finished })
        #expect(r.shownView.prompts.isEmpty)
        // 同じ操作の 2 件目：預かって聞く
        try await click("second.txt")
        #expect(await waitUntil(timeout: .seconds(20)) { r.shownView.prompts.count == 1 })
        #expect(r.shownView.prompts.first?.spec.message.contains("複数のファイル") == true, "\(r.shownView.prompts.first?.spec.message ?? "")")
        try await r.shownView.prompts.first?.press(1)
        #expect(await waitUntil(timeout: .seconds(20)) { saved() == ["report.txt", "second.txt"] })

        // 新しい操作でも、危ない種類は保存の前に聞く。断れば保存しない
        webView.noteUserInput()
        try await click("run.command")
        #expect(await waitUntil(timeout: .seconds(20)) { r.shownView.prompts.count == 1 })
        let warning = r.shownView.prompts.first?.spec.message ?? ""
        #expect(warning.contains("run.command") && warning.contains("コマンド"), "\(warning)")
        try await r.shownView.prompts.first?.press(0)
        try? await Task.sleep(for: .milliseconds(500))
        #expect(saved() == ["report.txt", "second.txt"])
        #expect(!DownloadManager.isDangerous("photos.dmg") && !DownloadManager.isDangerous("a.zip"))
        #expect(DownloadManager.isDangerous("Invoice.PDF.Command") && DownloadManager.isDangerous("x.app"))
    }

    // MARK: - 6. 確認の積み上げ（操作なし）

    /// 外のアプリを開く確認は、利用者の操作がなくても、別オリジンの枠からでも、何件でも積める（キューに上限がない）。
    /// Chrome は操作のない別オリジンの枠からの外部プロトコルを断り、続けての依頼も止める。
    /// 期待：操作なしの依頼で積む確認は高々 1 件
    @Test func 外のアプリを開く確認を操作なしに何件も積ませない() async throws {
        let r = try makeRuntime()
        var asked: [URL] = []
        var opened: [URL] = []
        r.runtime.appForExternalURL = { asked.append($0); return URL(fileURLWithPath: "/System/Applications/Calculator.app") }
        r.runtime.openExternalURL = { opened.append($0) }
        let frames = (0..<8).map { "<iframe src='vamos-threat-ext://launch/\($0)'></iframe>" }.joined()
        await show("<p>top</p>\(frames)", at: "https://spam.example/", in: r.shownView)
        _ = await waitUntil(timeout: .seconds(10)) { asked.count >= 8 }
        var shownPrompts = 0
        while shownPrompts < 10, await waitUntil(timeout: .seconds(2), { !r.shownView.prompts.isEmpty }) {
            shownPrompts += 1
            r.shownView.prompts.first?.dismiss()
        }
        #expect(opened.isEmpty)
        #expect(shownPrompts <= 1, "操作なしに、外のアプリを開く確認を \(shownPrompts) 件、続けて出した（依頼 \(asked.count) 件）")
        #expect(shownPrompts == 0, "操作なしの依頼で確認を出した")

        // 利用者の操作のすぐあとでも、1 つのタブで出す確認は 1 件だけ。重ねて来た依頼は黙って捨てる
        r.shownView.webView.noteUserInput()
        _ = try await runJS(r.shownView.webView, "for (let i = 0; i < 5; i++) { const f = document.createElement('iframe'); f.src = 'vamos-threat-ext://again/' + i; document.body.appendChild(f); } return 1")
        #expect(await waitUntil(timeout: .seconds(10)) { r.shownView.prompts.count == 1 })
        try? await Task.sleep(for: .seconds(1))
        #expect(r.shownView.prompts.count == 1)
        r.shownView.prompts.first?.dismiss()
        #expect(await waitUntil(timeout: .seconds(2)) { r.shownView.prompts.isEmpty }, "捨てたはずの依頼の確認が続けて出た")
        #expect(opened.isEmpty)
    }

    /// 通知の許可の確認は、利用者の操作がなくても出る（Safari は requestPermission にユーザーの操作を求める）。
    /// しかも待っている依頼の数だけ積み、「許可しない」を押しても次が出る（押し間違えれば許可が保存される）。
    /// 期待：操作なしでは確認を出さない。出したとしても、答えたあとに同じ依頼を重ねて出さない
    @Test func 通知の許可の確認を操作なしに積ませない() async throws {
        let browser = Browser(state: .initial())
        let id = browser.openTab(url: URL(string: "about:blank")!, origin: .user, select: true)
        let center = FakeNotificationCenter()
        let notifications = NotificationService(browser: browser, center: center)
        let configuration = WebViewSettings.configuration(dataStore: .nonPersistent(), notifications: notifications)
        let tab = TabView(webView: VamosWebView(tabID: id, configuration: configuration))
        notifications.promptHost = { _ in tab }
        let window = offscreenWindow()
        window.contentView = tab
        tab.webView.loadHTMLString("<script>for (let i = 0; i < 5; i++) Notification.requestPermission();</script>",
                                   baseURL: URL(string: "https://spam.example/")!)
        let first = await waitUntil(timeout: .seconds(15)) { !tab.prompts.isEmpty }
        var count = 0
        while count < 10, await waitUntil(timeout: .seconds(2), { !tab.prompts.isEmpty }) {
            count += 1
            try await tab.prompts.first?.press(0)  // 「許可しない」
        }
        #expect(!first, "読み込んだだけで（操作なし）通知の許可の確認が出た")
        #expect(count <= 1, "「許可しない」を押しても、同じページの通知の確認が \(count) 回続けて出た")

        // 利用者の操作のすぐあと：重なった依頼には確認を 1 つだけ出し、「許可しない」はプロファイルとオリジンの組ごとに覚える
        tab.webView.noteUserInput()
        let answers = Task { try await runJS(tab.webView, "return (await Promise.all([1,2,3,4,5].map(() => Notification.requestPermission()))).join(',')") as? String }
        #expect(await waitUntil(timeout: .seconds(10)) { tab.prompts.count == 1 })
        try await tab.prompts.first?.press(0)
        #expect(try await answers.value == "denied,denied,denied,denied,denied")
        #expect(!(await waitUntil(timeout: .seconds(1)) { !tab.prompts.isEmpty }), "答えたあとに同じ依頼の確認が出た")
        let profileID = try #require(browser.state.profileID(ofTab: id))
        #expect(browser.permission(profileID: profileID, origin: "https://spam.example", kinds: [.notifications]) == .deny)
        tab.webView.noteUserInput()
        #expect(try await runJS(tab.webView, "return await Notification.requestPermission()") as? String == "denied")
        #expect(tab.prompts.isEmpty)
    }

    // MARK: - 7. ページの題名

    /// ページの題名に長さの上限がない。題名はタブの状態（state.json）とサイドバー、履歴（SQLite）、⌃Tab の一覧にそのまま入る。
    /// 1 つのページが数 MB の題名を付ければ、保存のたびに数 MB を書き、pushState と組めば履歴に何件でも積める。
    /// Chrome は題名を 1024 文字で切る（content::kMaxTitleChars）。期待：タブの題名は数千文字までに切る
    @Test func ページの題名は長さを切ってから状態に入れる() async throws {
        let r = try makeRuntime()
        await show("<script>document.title = 'A'.repeat(2000000);</script>", at: "https://bloat.example/", in: r.shownView)
        _ = await waitUntil(timeout: .seconds(10)) { (r.browser.state.tab(r.shown)?.title.count ?? 0) > 100 }
        let length = r.browser.state.tab(r.shown)?.title.count ?? 0
        #expect(length > 100, "題名の長さ \(length)")
        #expect(length <= 4096, "タブの題名を \(length) 文字のまま状態に入れた")
    }

    // MARK: - 8. 窓

    /// 1 回の操作（クリック）で、ページは窓（新しいタブ）を何枚開けるか。WebKit が操作の印を 1 回で使い切るなら 1 枚
    @Test func 一回の操作で開ける窓は一枚() async throws {
        let r = try makeRuntime()
        await show("<p>top</p>", at: "https://popup.example/", in: r.shownView)
        let before = r.browser.state.spaces.flatMap(\.tabs).count
        let beforeIDs = Set(r.browser.state.spaces.flatMap(\.tabs).map(\.id))
        // callAsyncJavaScript は利用者の操作として動く（本物のクリックの代わり）
        // window.open は 1 回ずつアプリの答えを待つ。全体のテストでほかのテストがメインを 1 秒より長く使うと、続く window.open は
        // 1 秒あとに判定され、決まりのとおり（操作の見えない窓は 1 秒に 1 枚）もう 1 枚開く。かかった秒数の分だけ許す
        let started = Date()
        _ = try? await runJS(r.shownView.webView, "for (let i = 0; i < 10; i++) window.open('about:blank#' + i); return true")
        let burst = Date().timeIntervalSince(started)
        _ = await waitUntil(timeout: .seconds(3)) { r.browser.state.spaces.flatMap(\.tabs).count > before + 1 }
        let opened = r.browser.state.spaces.flatMap(\.tabs).count - before
        let added = r.browser.state.spaces.flatMap(\.tabs).filter { !beforeIDs.contains($0.id) }
        let detail = added.map { "\($0.url.absoluteString) opener=\(String(describing: r.browser.opener(of: $0.id)))" }.joined(separator: " | ")
        let input = String(describing: r.shownView.webView.lastUserInput.map { Date().timeIntervalSince($0) })
        #expect(opened <= 1 + Int(burst), "1 回の操作で \(opened) 枚の窓（タブ）を開いた（\(String(format: "%.1f", burst)) 秒で）：\(detail)、最後の入力から \(input) 秒")
    }
}

extension ThreatHuntWebTests {
    /// 本物のクリック（AppKit のマウスの知らせを Web 表示へ送る）1 回で、ページの onclick が窓を何枚開けるか
    @Test func 本物のクリック一回で開ける窓は一枚() async throws {
        let r = try makeRuntime()
        let html = """
            <button id="b" style="position:fixed;left:0;top:0;width:100%;height:100%"
              onclick="for (let i = 0; i < 10; i++) window.open('about:blank#' + i)">続きを読む</button>
            """
        await show(html, at: "https://popup.example/", in: r.shownView)
        let webView = r.shownView.webView
        r.shownView.frame = NSRect(x: 0, y: 0, width: 1100, height: 760)
        r.shownView.layoutSubtreeIfNeeded()
        let before = r.browser.state.spaces.flatMap(\.tabs).count
        let point = webView.convert(NSPoint(x: 300, y: 300), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: r.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { webView.mouseDown(with: event) } else { webView.mouseUp(with: event) }
        }
        _ = await waitUntil(timeout: .seconds(5)) { r.browser.state.spaces.flatMap(\.tabs).count > before + 1 }
        let opened = r.browser.state.spaces.flatMap(\.tabs).count - before
        print("THREATHUNT real-click popups: \(opened)")
        #expect(opened >= 1, "クリックが届かなかった（確かめられない）")
        #expect(opened <= 1, "本物のクリック 1 回で \(opened) 枚の窓（タブ）を開いた")
    }
}

extension ThreatHuntWebTests {
    /// pushState の状態のオブジェクトで、タブの状態（interactionState）をどこまで膨らませられるか。Vamos はアンロードと終了のたびに
    /// これを大きさを見ずに tabs/<ID>.state へ書き（終了時はメインで同期に）、次の起動で読み込む。期待：1 タブの状態は数 MB まで
    /// 調整：WebKit が持つ状態の大きさは変えられないので、元の「WebView の状態が 8 MB まで」ではなく、ディスクに書く状態が 8 MB までかを確かめる。
    /// 8 MB を超えたら書かず（前に書いたものも消す）、次は URL だけから開く
    @Test func pushStateでタブの状態を何十MBにも膨らませない() async throws {
        let r = try makeRuntime()
        await show("<p>x</p>", at: "https://bloat.example/", in: r.shownView)
        _ = try? await runJS(r.shownView.webView, """
            const big = 'x'.repeat(1 << 20);
            for (let i = 0; i < 60; i++) { try { history.pushState({ big, i }, '', '/p' + i); } catch (e) { return i; } }
            return 60;
            """, timeoutMS: 20000)
        _ = await waitUntil(timeout: .seconds(5)) { r.shownView.webView.backForwardList.backList.count >= 30 }
        let size = (r.shownView.webView.interactionState as? Data)?.count ?? 0
        print("THREATHUNT interactionState bytes: \(size) back: \(r.shownView.webView.backForwardList.backList.count)")
        let file = r.downloads.deletingLastPathComponent().appending(path: "tabs/\(r.shown.uuidString).state")
        // 前に小さな状態を書いてあっても、大きすぎる状態に替わったら消す
        try Data("old".utf8).write(to: file)
        r.runtime.saveAllInteractionStates()
        let written = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
        #expect(size <= 8 << 20 || written == 0, "1 つのタブの状態が \(size / (1 << 20)) MB になり、\(written) バイトをディスクに書いた")
        #expect(!FileManager.default.fileExists(atPath: file.path) || size <= 8 << 20)
        #expect(TabRuntime.interactionStateToSave(Data(count: 8 << 20)) != nil)
        #expect(TabRuntime.interactionStateToSave(Data(count: (8 << 20) + 1)) == nil)
    }
}

/// 別オリジンの枠の WKFrameInfo を作る（自前のスキームで、一番上と枠を別のホストにする）
@MainActor
final class FrameHosts: NSObject, WKURLSchemeHandler, WKScriptMessageHandler {
    var pages: [String: String] = [:]
    private(set) var collected: [WKFrameInfo] = []

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let url = task.request.url!
        let body = Data((pages[url.host() ?? ""] ?? "").utf8)
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: body.count, textEncodingName: "utf-8"))
        task.didReceive(body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        collected.append(message.frameInfo)
    }

    static var keep: [AnyObject] = []

    static func frames(top: String, sub: String) async throws -> (main: WKFrameInfo?, sub: WKFrameInfo?) {
        let hosts = FrameHosts()
        hosts.pages = [top: "<p>top</p><iframe src='vamos-threat://\(sub)/'></iframe>", sub: "<p>sub</p>"]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(hosts, forURLScheme: "vamos-threat")
        configuration.userContentController.add(hosts, name: "frame")
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.webkit.messageHandlers.frame.postMessage(1)", injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        keep.append(webView)
        webView.load(URLRequest(url: URL(string: "vamos-threat://\(top)/")!))
        _ = await waitUntil(timeout: .seconds(15)) { hosts.collected.count >= 2 }
        return (hosts.collected.first { $0.isMainFrame }, hosts.collected.first { !$0.isMainFrame })
    }
}
