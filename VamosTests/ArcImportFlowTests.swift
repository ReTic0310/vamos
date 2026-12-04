import AppKit
import Testing
import WebKit
@testable import Vamos

/// Arc の取り込みで、選んだものだけを足す（9.12）と、はじめの案内の「何を取り込みますか？」の画面（10.5）
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct ArcImportFlowTests {
    private static func tab(_ url: String, _ title: String = "T") -> ArcImport.Item {
        ArcImport.Item(kind: .tab(url: URL(string: url)!, title: title, customTitle: nil))
    }

    private static func plan(in directory: URL) throws -> ArcImportFlow.Plan {
        let sidebar = directory.appending(path: "StorableSidebar.json")
        try Data("{}".utf8).write(to: sidebar)
        let spaces = [
            ArcImport.ImportedSpace(name: "Work <b>bold</b>", color: "#3f8ee0", profile: nil,
                                    pinned: [tab("https://a.example/"), ArcImport.Item(kind: .folder(name: "F", children: [tab("https://b.example/")]))],
                                    arcID: "space-work", today: [tab("https://today.example/")]),
            ArcImport.ImportedSpace(name: "Home", color: "#e8664a", profile: "Profile 2", pinned: [tab("https://c.example/")], arcID: "space-home"),
            ArcImport.ImportedSpace(name: "Old", color: "#7fa34a", profile: nil, pinned: [tab("https://d.example/")], arcID: "space-old"),
        ]
        let result = ArcImport.Result(spaces: spaces, favorites: [nil: [tab("https://fav.example/")]], profileNames: ["Profile 2": "Family"])
        let history = [HistoryEntry(url: URL(string: "https://h.example/")!, host: "h.example", title: "H", score: 1, lastVisit: .now)]
        // フォルダを選んだ形（履歴を読める）
        var source = AppDelegate.ArcSource(directory)
        source.sidebar = sidebar
        return ArcImportFlow.Plan(source: source, result: result, histories: ["Default": history])
    }

    private static func browserWithOldSpace() -> Browser {
        var state = BrowserState.initial()
        var old = Space(id: UUID(), name: "Old", color: "#7fa34a", profileID: state.profiles[0].id, pinned: [], tabs: [], selectedTabID: nil, split: nil)
        old.arcID = "space-old"
        state.spaces.append(old)
        return Browser(state: state)
    }

    @Test func 選んだSpaceと選んだものだけを足す() throws {
        let directory = try ExtensionServiceTests.temp("VamosArcFlow")
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try Self.plan(in: directory)
        let browser = Self.browserWithOldSpace()
        let defaults = ArcImportFlow.defaultChoice(plan, browser: browser)
        #expect(defaults.spaces == [0, 1], "前に取り込んだ Space を初めから選んだ")
        #expect(defaults.today && defaults.favorites && defaults.history)

        let before = browser.state.spaces.count
        let history = HistoryStore(file: nil)
        let summary = ArcImportFlow.apply(plan, .init(spaces: [0, 2], today: false, favorites: false, history: true),
                                          browser: browser, history: history, directory: directory)
        #expect(browser.state.spaces.count == before + 1, "選んでいない Space・取り込み済みの Space を足した")
        let work = try #require(browser.state.spaces.last)
        #expect(work.arcID == "space-work")
        #expect(work.tabs.isEmpty, "今日のタブを外したのに足した")
        #expect(browser.state.profiles.allSatisfy { $0.favorites.isEmpty }, "お気に入りを外したのに足した")
        #expect(!browser.state.profiles.contains { $0.name == "Family" }, "選んでいない Space のプロファイルを作った")
        #expect(summary.spaces == 1 && summary.pinned == 2 && summary.folders == 1 && summary.today == 0 && summary.favorites == 0)
        #expect(summary.history == 1)
    }

    @Test func 何も足さなければ何も変えない() throws {
        let directory = try ExtensionServiceTests.temp("VamosArcFlowNone")
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try Self.plan(in: directory)
        let browser = Self.browserWithOldSpace()
        let before = browser.state
        let summary = ArcImportFlow.apply(plan, .init(spaces: [], today: true, favorites: false, history: false),
                                          browser: browser, history: nil, directory: directory)
        #expect(summary.isEmpty)
        #expect(browser.state == before)
        #expect(!FileManager.default.fileExists(atPath: ImportCopies.folder(in: directory).path(percentEncoded: false)), "何も足さないのに控えを写した")
    }

    @Test func 案内で選んで取り込むと次の画面へ進む() async throws {
        let directory = try ExtensionServiceTests.temp("VamosArcWelcome")
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = try Self.plan(in: directory)
        let browser = Self.browserWithOldSpace()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 780), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = WelcomeView(currentColor: "#3f8ee0", isDefaultBrowser: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        window.orderBack(nil)
        var chosen: ArcImportFlow.Choice?
        view.onImportArc = { [weak view] in view?.showArcPreview(plan, choice: ArcImportFlow.defaultChoice(plan, browser: browser), browser: browser) }
        view.onArcImport = { [weak view] choice in
            chosen = choice
            view?.showArcDone()
        }
        let web = try #require(view.subviews.compactMap { $0 as? WKWebView }.first)
        let ready = await waitUntil(timeout: .seconds(15)) {
            (try? await web.evaluateJavaScript("document.readyState === 'complete' && !!document.querySelector('.import')") as? Bool) == true
        }
        try #require(ready)
        _ = try? await web.evaluateJavaScript("document.body.classList.add('opened'); true")
        let settle = "await new Promise(r => setTimeout(r, 400)); document.getAnimations().filter(a => a.effect?.getComputedTiming().iterations !== Infinity).forEach(a => a.finish());"
        let step = "return document.body.dataset.step;"

        // Arc の画面へ進み、「Arc から取り込む…」
        _ = try await runJS(web, "document.querySelector('.step:not([hidden]) [data-next]').click(); \(settle) document.querySelector('.step:not([hidden]) [data-next]').click(); \(settle) return true;")
        #expect(try await runJS(web, step) as? String == "arc")
        _ = try await runJS(web, "document.querySelector('.import').click(); return true;")
        let picking = await waitUntil(timeout: .seconds(10)) { (try? await runJS(web, step) as? String) == "arcpick" }
        #expect(picking, "選ぶ画面へ移らない")

        let rows = try #require(try await runJS(web, settle + """
            const rows = [...document.querySelectorAll('.spaces-list .item')];
            return JSON.stringify({ names: rows.map(r => r.querySelector('.name').textContent), checked: rows.map(r => r.querySelector('input').checked),
              disabled: rows.map(r => r.querySelector('input').disabled), bold: document.querySelectorAll('.spaces-list b').length,
              options: [...document.querySelectorAll('.options-list input')].map(b => b.checked), dots: document.querySelectorAll('.dots i').length });
            """) as? String)
        struct Rows: Decodable { var names: [String]; var checked: [Bool]; var disabled: [Bool]; var bold: Int; var options: [Bool]; var dots: Int }
        let shown = try JSONDecoder().decode(Rows.self, from: Data(rows.utf8))
        #expect(shown.names == ["Work <b>bold</b>", "Home", "Old"])
        #expect(shown.bold == 0, "Space の名前を HTML として読んだ")
        #expect(shown.checked == [true, true, false])
        #expect(shown.disabled == [false, false, true], "取り込み済みを選べる")
        #expect(shown.options == [true, true, true])
        #expect(shown.dots == 4, "選ぶ画面で点が増えた")
        if let image = try? await web.takeSnapshot(configuration: nil), let tiff = image.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? FileManager.default.createDirectory(at: ExtensionsUITests.renders, withIntermediateDirectories: true)
            try? png.write(to: ExtensionsUITests.renders.appending(path: "welcome-arcpick.png"))
        }

        // 何も選ばなければ押せない
        let disabled = try await runJS(web, """
            document.querySelectorAll('.spaces-list input, .options-list input').forEach(b => { if (!b.disabled && b.checked) b.click(); });
            return document.querySelector('.do-import').disabled;
            """) as? Bool
        #expect(disabled == true)
        // 「Home」と履歴だけを選んで取り込む
        _ = try await runJS(web, """
            document.querySelectorAll('.spaces-list .item')[1].querySelector('input').click();
            document.querySelectorAll('.options-list input')[2].click();
            document.querySelector('.do-import').click(); return true;
            """)
        let moved = await waitUntil(timeout: .seconds(10)) { (try? await runJS(web, step) as? String) == "browser" }
        #expect(moved, "取り込んだあと次の画面へ進まない")
        #expect(chosen == ArcImportFlow.Choice(spaces: [1], today: false, favorites: false, history: true))
        // 戻ると、Arc の画面に済んだ印
        let back = try await runJS(web, "document.querySelector('.back').click(); \(settle) return JSON.stringify([document.body.dataset.step, document.querySelector('.arc-state').classList.contains('on')]);") as? String
        #expect(back == #"["arc",true]"#)
    }

    @Test func 読めなかったら理由を出しボタンを戻す() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = WelcomeView(currentColor: "#3f8ee0", isDefaultBrowser: false)
        view.frame = window.contentView!.bounds
        window.contentView!.addSubview(view)
        window.orderBack(nil)
        view.onImportArc = { [weak view] in view?.showArcError(ArcImportFlow.Failure.notSidebar.message) }
        let web = try #require(view.subviews.compactMap { $0 as? WKWebView }.first)
        let ready = await waitUntil(timeout: .seconds(15)) {
            (try? await web.evaluateJavaScript("document.readyState === 'complete' && !!document.querySelector('.import')") as? Bool) == true
        }
        try #require(ready)
        _ = try await runJS(web, "document.querySelector('.import').click(); return true;")
        let shown = await waitUntil(timeout: .seconds(5)) {
            (try? await runJS(web, "return document.querySelector('.arc-state').classList.contains('on') && !document.querySelector('.import').disabled;") as? Bool) == true
        }
        #expect(shown)
        let text = try await runJS(web, "return document.querySelector('.arc-state').textContent;") as? String
        #expect(text == ArcImportFlow.Failure.notSidebar.message)
    }
}
