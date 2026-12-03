import Foundation
import Testing
import WebKit
@testable import Vamos

/// 広告ブロックの実測（9.10）。本物のサイトを画面の外の WebView で開き、広告の通信・広告ブロックの警告・壊れ方を数える。
/// 通信するので既定では動かさない。`TEST_RUNNER_VAMOS_MEASURE=1 xcodebuild … -only-testing:VamosTests/BlockerMeasureTests test` で動かす。
/// 結果はコンテナの tmp/VamosMeasure/<ラベル>.tsv（`TEST_RUNNER_VAMOS_MEASURE_LABEL`）。音はページごと消し、動画も消音でだけ再生する
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["VAMOS_MEASURE"] != nil))
struct BlockerMeasureTests {
    /// 数える広告の通信のホスト（なしと比べるための目安。止める規則とは別に固定）
    static let adHosts = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com", "googletagservices.com", "adservice.google.",
        "amazon-adsystem.com", "criteo.com", "criteo.net", "adnxs.com", "rubiconproject.com", "pubmatic.com", "openx.net",
        "taboola.com", "outbrain.com", "i-mobile.co.jp", "microad.jp", "fluct.jp", "adingo.jp", "impact-ad.jp", "yads.yahoo.co.jp",
        "yjtag.yahoo.co.jp", "logly.co.jp", "popin.cc", "ad-stir.com", "gmossp-sp.jp", "genieesspv.jp", "socdm.com", "scaleout.jp",
        "casalemedia.com", "smartadserver.com", "teads.tv", "adsrvr.org", "bidswitch.net", "sharethrough.com", "3lift.com",
        "33across.com", "indexww.com", "adform.net", "moatads.com", "doubleverify.com", "adsafeprotected.com", "imasdk.googleapis.com",
        "ladsp.com", "adtdp.com", "trvdp.com", "im-apps.net", "uniquest.co.jp", "ad-score.com", "yieldmo.com", "media.net",
        "google-analytics.com", "googletagmanager.com", "scorecardresearch.com", "quantserve.com", "facebook.net", "hotjar.com",
        "clarity.ms", "bing.com/bat", "ads-twitter.com", "linksynergy.com", "valuecommerce.com", "a8.net", "accesstrade.net",
        "afi-b.com", "moshimo.com", "gsspat.jp", "ssp.yahoo.co.jp", "geniee.jp", "adpushup.com", "prebid", "/ads?", "/pagead/",
    ]

    struct Page {
        var group: String
        var name: String
        var url: String
        var settle: Double = 8
    }

    static let pages: [Page] = [
        .init(group: "検出", name: "turtlecute", url: "https://adblock.turtlecute.org/", settle: 15),
        .init(group: "検出", name: "detectadblock", url: "https://www.detectadblock.com/", settle: 8),
        .init(group: "検出", name: "adblock-tester", url: "https://adblock-tester.com", settle: 15),
        .init(group: "検出", name: "canyoublockit", url: "https://canyoublockit.com/extreme-test/", settle: 12),
        .init(group: "検出", name: "fivefilters", url: "https://blockads.fivefilters.org", settle: 10),
        .init(group: "警告", name: "response", url: "https://response.jp/", settle: 10),
        .init(group: "警告", name: "inside-games", url: "https://www.inside-games.jp/", settle: 10),
        .init(group: "警告", name: "nazology", url: "https://nazology.kusuguru.co.jp/", settle: 10),
        .init(group: "警告", name: "pointi", url: "https://pointi.jp/", settle: 10),
        .init(group: "警告", name: "gigazine", url: "https://gigazine.net/", settle: 10),
        .init(group: "警告", name: "4gamer", url: "https://www.4gamer.net/", settle: 10),
        .init(group: "警告", name: "toyokeizai", url: "https://toyokeizai.net/", settle: 10),
        .init(group: "警告", name: "nikkansports", url: "https://www.nikkansports.com/", settle: 10),
        .init(group: "ニュース", name: "itmedia", url: "https://www.itmedia.co.jp/news/", settle: 10),
        .init(group: "ニュース", name: "livedoor", url: "https://news.livedoor.com/", settle: 10),
        .init(group: "ニュース", name: "excite", url: "https://www.excite.co.jp/news/", settle: 10),
        .init(group: "壊れ", name: "yahoo", url: "https://www.yahoo.co.jp/", settle: 6),
        .init(group: "壊れ", name: "kakaku", url: "https://kakaku.com/", settle: 6),
        .init(group: "壊れ", name: "google", url: "https://www.google.com/search?q=%E5%A4%A9%E6%B0%97", settle: 5),
        .init(group: "壊れ", name: "github", url: "https://github.com/WebKit/WebKit", settle: 5),
        .init(group: "壊れ", name: "amazon", url: "https://www.amazon.co.jp/", settle: 6),
    ]

    static let videos = ["dQw4w9WgXcQ", "9bZkp7q19f0", "kJQP7kiw5Fk"]

    static let world = WKContentWorld.world(name: "VamosMeasure")

    /// 測る側のスクリプト（ページから見えない別の世界）。資源の記録を増やし、エラーを数え、動画は消音でだけ鳴らす
    static let probe = """
    try { performance.setResourceTimingBufferSize(10000); } catch (e) {}
    window.__errors = 0;
    // ページから見える読み込みの失敗（document で受ける。window で先に受けて load に変えたものは数えない）
    document.addEventListener('error', () => { window.__errors++; }, true);
    const mute = (e) => { if (e.target instanceof HTMLMediaElement) { e.target.muted = true; e.target.volume = 0; } };
    for (const t of ['loadstart', 'play', 'playing', 'volumechange']) document.addEventListener(t, mute, true);
    """

    final class Delegate: NSObject, WKNavigationDelegate {
        var prepare: ((WKWebView, URL, Bool) -> Void)?
        var finished = false
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if let url = action.request.url { prepare?(webView, url, action.targetFrame?.isMainFrame ?? true) }
            return .allow
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finished = true }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finished = true }
    }

    /// 広告ブロックの付け方（なし／あり）
    struct Mode {
        var name: String
        var prepare: ((WKWebView, URL, Bool) -> Void)?
    }

    private func makeWebView(_ mode: Mode) -> (WKWebView, Delegate, NSWindow) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.applicationNameForUserAgent = WebViewSettings.applicationNameForUserAgent
        // 音のある自動再生は WebKit に止めさせる（消音の再生だけ許す）
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.userContentController.addUserScript(WKUserScript(source: Self.probe, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: Self.world))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 900), configuration: configuration)
        webView.customUserAgent = nil
        PageAudio.setMuted(true, webView)
        let delegate = Delegate()
        delegate.prepare = mode.prepare
        webView.navigationDelegate = delegate
        // 画面には出さない窓に入れる（窓がないとレイアウトが進まないサイトがある）
        let window = offscreenWindow()
        window.setContentSize(NSSize(width: 1280, height: 900))
        window.contentView = webView
        return (webView, delegate, window)
    }

    /// 文字列を返す JS。8 秒で諦める
    private func eval(_ webView: WKWebView, _ body: String) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            var done = false
            webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: Self.world) { result in
                guard !done else { return }
                done = true
                continuation.resume(returning: try? result.get() as? String)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                guard !done else { return }
                done = true
                continuation.resume(returning: nil)
            }
        }
    }

    private func open(_ url: String, mode: Mode, settle: Double) async -> (WKWebView, NSWindow) {
        let (webView, delegate, window) = makeWebView(mode)
        webView.load(URLRequest(url: URL(string: url)!))
        _ = await waitUntil(timeout: .seconds(25)) { delegate.finished }
        try? await Task.sleep(for: .seconds(settle))
        return (webView, window)
    }

    static var hostsJS: String {
        "[" + adHosts.map { "'\($0)'" }.joined(separator: ",") + "]"
    }

    /// 1 ページの結果：広告の通信の数、全体の通信の数、警告の語、本文の長さ、リンクの数、エラーの数、抜き出し
    private func measurePage(_ page: Page, mode: Mode) async -> [String] {
        let (webView, window) = await open(page.url, mode: mode, settle: page.settle)
        defer { window.contentView = nil; webView.stopLoading() }
        let script = """
        const hosts = \(Self.hostsJS);
        const entries = performance.getEntriesByType('resource');
        const ads = entries.filter((e) => hosts.some((h) => e.name.includes(h)));
        const text = (document.body && document.body.innerText) || '';
        const words = ['広告ブロック', 'アドブロック', '広告ブロッカー', 'AdBlock', 'Adblock', 'adblock', 'ad blocker', 'Ad blocker', 'Ad Blocker', 'disable your ad', 'whitelist'];
        const hits = words.filter((w) => text.includes(w));
        let excerpt = '';
        if (\(page.group == "検出" ? "true" : "false")) excerpt = text.replace(/\\s+/g, ' ').slice(0, 2500);
        else if (hits.length) { const i = text.indexOf(hits[0]); excerpt = text.slice(Math.max(0, i - 80), i + 120).replace(/\\s+/g, ' '); }
        return JSON.stringify({ ads: ads.length, all: entries.length, hits: hits.join('|'), text: text.length,
          links: document.links.length, errors: window.__errors, title: document.title.slice(0, 60), excerpt,
          adHosts: [...new Set(ads.map((e) => new URL(e.name).hostname))].slice(0, 12).join(' ') });
        """
        let value = await eval(webView, script) ?? "{}"
        return [mode.name, page.group, page.name, value]
    }

    /// YouTube：25 秒のあいだ 0.5 秒ごとに、広告が流れたか・警告が出たか・本編が進んだかを見る（測る側だけが見回る）
    private func measureVideo(_ id: String, mode: Mode) async -> [String] {
        let (webView, window) = await open("https://www.youtube.com/watch?v=\(id)", mode: mode, settle: 1)
        defer { window.contentView = nil; webView.stopLoading() }
        var adSeen = false, warning = false, maxTime = 0.0, adInResponse = "?", samples = 0
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(25) {
            let script = """
            const player = document.querySelector('#movie_player');
            const video = document.querySelector('#movie_player video');
            if (video && video.paused && !(player && player.classList.contains('ad-showing'))) { video.muted = true; video.play().catch(() => {}); }
            const text = (document.body && document.body.innerText) || '';
            return JSON.stringify({
              ad: !!(player && player.classList.contains('ad-showing')),
              warn: !!document.querySelector('ytd-enforcement-message-view-model') || text.includes('広告ブロッカー') || /ad blockers? (are|is) not allowed/i.test(text),
              time: (video && !(player && player.classList.contains('ad-showing'))) ? video.currentTime : 0,
              resp: (() => { try { const r = document.querySelector('#movie_player')?.getPlayerResponse?.(); return r ? String(!!(r.adPlacements || r.playerAds || r.adSlots)) : '?'; } catch (e) { return 'err'; } })()
            });
            """
            if let json = await eval(webView, script), let data = json.data(using: .utf8),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                samples += 1
                if o["ad"] as? Bool == true { adSeen = true }
                if o["warn"] as? Bool == true { warning = true }
                maxTime = max(maxTime, o["time"] as? Double ?? 0)
                if let r = o["resp"] as? String, r != "?" { adInResponse = r }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        let value = "{\"adPlayed\":\(adSeen),\"warning\":\(warning),\"mainVideoSeconds\":\(String(format: "%.1f", maxTime)),\"adsInPlayerResponse\":\"\(adInResponse)\",\"samples\":\(samples)}"
        return [mode.name, "YouTube", id, value]
    }

    private func outputURL() -> URL {
        let label = ProcessInfo.processInfo.environment["VAMOS_MEASURE_LABEL"] ?? "run"
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosMeasure")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appending(path: "\(label).tsv")
    }

    /// 広告ブロックを付ける。規則はテスト用の保存場所でコンパイルする
    private func blockerMode() async throws -> (Mode, ContentBlocker, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosMeasureRules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = ContentBlocker()
        await blocker.load(store: WKContentRuleListStore(url: directory))
        let mode = Mode(name: "blocker") { webView, url, isMain in
            // TabRuntime と同じ：一番上の枠で付け、iframe はそのホストのスクリプトを足す
            if isMain {
                blocker.apply(to: webView.configuration.userContentController, enabled: true, host: url.host())
            } else {
                blocker.prepareFrame(webView.configuration.userContentController, host: url.host())
            }
        }
        return (mode, blocker, directory)
    }

    @Test func 測る() async throws {
        let only = ProcessInfo.processInfo.environment["VAMOS_MEASURE_ONLY"]
        let (blocker, keep, directory) = try await blockerMode()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = keep
        let modes = [Mode(name: "none"), blocker]
        var rows: [[String]] = []
        let url = outputURL()
        func flush() { try? rows.map { $0.joined(separator: "\t") }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8) }
        for mode in modes {
            if only == nil || only == "youtube" {
                for id in Self.videos {
                    rows.append(await measureVideo(id, mode: mode))
                    flush()
                }
            }
            for page in Self.pages where only == nil || only == page.group || only == page.name {
                rows.append(await measurePage(page, mode: mode))
                flush()
            }
        }
        flush()
    }
}
