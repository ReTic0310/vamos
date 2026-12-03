import Foundation
import Testing
import WebKit
@testable import Vamos

/// サイトごとの拡大率（9.0）。本物の WKWebView と TabRuntime で、覚える・当てる・プロファイルで分ける・戻す・保存を確かめる
@MainActor
struct SiteZoomTests {
    /// RuntimeFixture に、拡大率の知らせを TabRuntime へ渡す配線を足す（AppSession と同じ）
    private func fixture() -> RuntimeFixture {
        let f = RuntimeFixture()
        f.browser.onEvent = { [unowned f] event in
            switch event {
            case .discard(let ids, let remove): f.runtime.discard(ids, removeSavedState: remove)
            case .zoomChanged(let profileID, let host): f.runtime.applyZoom(profileID: profileID, host: host)
            default: break
            }
        }
        return f
    }

    /// タブを開き、そのタブの WebView で base の URL のページにする（ネットワークは使わない）。didCommit は TabRuntime に届く
    private func open(_ f: RuntimeFixture, _ base: String, select: Bool = false) async throws -> UUID {
        let id = await f.openLoaded(select: select)
        try await show(f, id, base)
        return id
    }

    private func show(_ f: RuntimeFixture, _ id: UUID, _ base: String) async throws {
        let webView = try #require(f.runtime.webView(for: id))
        webView.loadHTMLString("<p>zoom</p>", baseURL: URL(string: base))
        #expect(await waitUntil { webView.url?.absoluteString == base && !webView.isLoading })
    }

    private func zoom(_ f: RuntimeFixture, _ id: UUID) -> Double {
        Double(f.runtime.webView(for: id)?.pageZoom ?? -1)
    }

    @Test func キーはhttpとhttpsのホスト名() {
        #expect(SiteZoom.key(for: URL(string: "https://Docs.Example.com./a?b")) == "docs.example.com")
        #expect(SiteZoom.key(for: URL(string: "http://localhost:8080/")) == "localhost")
        #expect(SiteZoom.key(for: URL(string: "about:blank")) == nil)
        #expect(SiteZoom.key(for: URL(string: "file:///tmp/a.html")) == nil)
        #expect(SiteZoom.key(for: nil) == nil)
        #expect(SiteZoom.zoomedIn(from: 1) == 1.1)
        #expect(SiteZoom.zoomedOut(from: 1) == 0.9)
        #expect(SiteZoom.zoomedIn(from: 3) == 3)
        #expect(SiteZoom.zoomedOut(from: 0.5) == 0.5)
        #expect(SiteZoom.percent(1.25) == "125%")
    }

    @Test func 覚えた拡大率は同じサイトの新しいタブと開き直しに当たる() async throws {
        let f = fixture()
        defer { f.tearDown() }
        let profileID = f.browser.state.profiles[0].id
        let a = try await open(f, "https://zoom.example/one", select: true)
        f.runtime.changeZoom(a, .zoomIn)
        f.runtime.changeZoom(a, .zoomIn)
        #expect(zoom(f, a) == 1.25)
        #expect(f.browser.state.profile(profileID)?.zoom == ["zoom.example": 1.25])
        #expect(f.runtime.view(for: a)?.zoomHUDText == "125%")

        // 同じサイトの別のページを、新しいタブで開く：確定した時点で当たる
        let b = try await open(f, "https://zoom.example/two")
        #expect(zoom(f, b) == 1.25)
        // 別のサイトは 100%
        let c = try await open(f, "https://other.example/")
        #expect(zoom(f, c) == 1)
        // 同じタブで別のサイトへ移れば 100%、戻れば 125%
        try await show(f, b, "https://other.example/x")
        #expect(zoom(f, b) == 1)
        try await show(f, b, "https://zoom.example/three")
        #expect(zoom(f, b) == 1.25)

        // 読み込む前（WebView を作った直後）に当てておく：保存した URL のタブを開き直す
        let restored = f.browser.openTab(url: URL(string: "https://zoom.example/restored")!, origin: .user, select: false)
        let view = try #require(f.runtime.view(for: restored))
        #expect(view.webView.pageZoom == 1.25)
        view.webView.stopLoading()
    }

    @Test func 開いている同じサイトのタブにもすぐ当たり_戻すと全部100() async throws {
        let f = fixture()
        defer { f.tearDown() }
        let a = try await open(f, "https://live.example/a", select: true)
        let b = try await open(f, "https://live.example/b")
        let other = try await open(f, "https://elsewhere.example/")
        f.runtime.changeZoom(a, .zoomOut)
        #expect(zoom(f, a) == 0.9)
        #expect(zoom(f, b) == 0.9)
        #expect(zoom(f, other) == 1)

        // ⌘0：忘れて、どのタブも 100%
        f.runtime.changeZoom(b, .reset)
        #expect(zoom(f, a) == 1 && zoom(f, b) == 1)
        #expect(f.browser.state.profiles[0].zoom == nil)

        // 設定から消しても同じ
        f.runtime.changeZoom(a, .zoomIn)
        #expect(zoom(f, b) == 1.1)
        f.browser.removeZoom(profileID: f.browser.state.profiles[0].id, host: "live.example")
        #expect(zoom(f, a) == 1 && zoom(f, b) == 1)
    }

    @Test func プロファイルが違えば別に覚える() async throws {
        let f = fixture()
        defer { f.tearDown() }
        let home = f.browser.state.profiles[0].id
        let a = try await open(f, "https://split.example/", select: true)
        let workID = f.browser.createProfile(name: "仕事")
        let workSpace = f.browser.createSpace(name: "仕事", color: "#3478f6", profileID: workID)
        f.browser.switchSpace(workSpace)
        let w = try await open(f, "https://split.example/", select: true)
        #expect(f.browser.state.profileID(ofTab: w) == workID)

        f.runtime.changeZoom(a, .zoomIn)
        #expect(zoom(f, a) == 1.1)
        #expect(zoom(f, w) == 1)
        f.runtime.changeZoom(w, .zoomOut)
        f.runtime.changeZoom(w, .zoomOut)
        #expect(zoom(f, w) == 0.8)
        #expect(zoom(f, a) == 1.1)
        #expect(f.browser.state.profile(home)?.zoom == ["split.example": 1.1])
        #expect(f.browser.state.profile(workID)?.zoom == ["split.example": 0.8])
    }

    @Test func httpでないページはそのタブだけで覚えない() async throws {
        let f = fixture()
        defer { f.tearDown() }
        let a = await f.openLoaded(select: true)
        let b = await f.openLoaded()
        f.runtime.changeZoom(a, .zoomIn)
        #expect(zoom(f, a) == 1.1)
        #expect(zoom(f, b) == 1)
        #expect(f.browser.state.profiles[0].zoom == nil)
    }

    /// プライベートのウィンドウなど：保存せず、メモリだけで覚える
    @Test func 保存しない拡大率() {
        let browser = Browser(state: .initial())
        let profileID = browser.state.profiles[0].id
        let url = URL(string: "https://private.example/")!
        var saved = 0
        browser.persist = { _, _ in saved += 1 }
        browser.setZoom(1.5, profileID: profileID, host: "private.example", persist: false)
        #expect(browser.zoom(profileID: profileID, url: url) == 1.5)
        #expect(browser.state.profiles[0].zoom == nil)
        #expect(saved == 0)
        // state にないプロファイル（使い捨てのもの）も保存しない
        let ephemeral = UUID()
        browser.setZoom(2, profileID: ephemeral, host: "private.example")
        #expect(browser.zoom(profileID: ephemeral, url: url) == 2)
        #expect(saved == 0)
        // 範囲の外・数でない値は受け付けない
        browser.setZoom(.nan, profileID: profileID, host: "x.example")
        browser.setZoom(40, profileID: profileID, host: "x.example")
        #expect(browser.zoom(profileID: profileID, url: URL(string: "https://x.example/")) == 1)
    }

    @Test func 保存して読み戻せる_前の版の状態も読める() throws {
        let browser = Browser(state: .initial())
        let profileID = browser.state.profiles[0].id
        browser.setZoom(1.75, profileID: profileID, host: "keep.example")
        let data = try StateCoding.encoder().encode(browser.state)
        let decoded = try StateCoding.decoder().decode(BrowserState.self, from: data)
        #expect(decoded == browser.state)
        #expect(decoded.zoom(profileID: profileID, url: URL(string: "https://keep.example/p")) == 1.75)
        #expect(decoded.repaired() == decoded)

        // 拡大率のない（前の版の）プロファイル
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var profiles = try #require(object["profiles"] as? [[String: Any]])
        profiles[0]["zoom"] = nil
        object["profiles"] = profiles
        let old = try StateCoding.decoder().decode(BrowserState.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.profiles[0].zoom == nil)
        #expect(old.profiles[0].id == profileID)
    }

    /// 壊れた拡大率で、プロファイルや state.json 全体を失わない。壊れた項目だけを捨てる
    @Test func 壊れた拡大率は捨てて_ほかは読む() throws {
        let browser = Browser(state: .initial())
        let data = try StateCoding.encoder().encode(browser.state)
        func decode(zoom: Any) throws -> BrowserState {
            var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            var profiles = try #require(object["profiles"] as? [[String: Any]])
            profiles[0]["zoom"] = zoom
            object["profiles"] = profiles
            return try StateCoding.decoder().decode(BrowserState.self, from: JSONSerialization.data(withJSONObject: object)).repaired()
        }
        #expect(try decode(zoom: "oops").profiles[0].zoom == nil)
        #expect(try decode(zoom: [1, 2]).profiles[0].zoom == nil)
        #expect(try decode(zoom: ["a.example": "x", "b.example": 1.5]).profiles[0].zoom == ["b.example": 1.5])
        // 数でない値・範囲の外・100%・空のキーは、読み込み時の修復で捨てる
        let repaired = try decode(zoom: ["nan.example": "nan", "big.example": 99, "one.example": 1, "": 1.5, "ok.example": 0.8])
        #expect(repaired.profiles[0].zoom == ["ok.example": 0.8])
        #expect(try decode(zoom: ["one.example": 1]).profiles[0].zoom == nil)
        #expect(try decode(zoom: "oops").profiles[0].id == browser.state.profiles[0].id)
    }
}
