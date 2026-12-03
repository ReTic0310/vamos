import Foundation
import Testing
import WebKit
@testable import Vamos

/// スクリプトの差し込み（`##+js(…)`）の読み方と引き方（9.10）
struct ScriptletIndexTests {
    private func index(_ lines: [String], trusted: Bool = true) -> ScriptletIndex {
        var index = ScriptletIndex()
        index.add(lines: lines.map { Substring($0) }, trusted: trusted)
        return index
    }

    private func names(_ index: ScriptletIndex, _ host: String) -> [[String]] {
        index.calls(for: host).map { index.calls[$0] }
    }

    @Test func ドメインとサブドメインに当たる() {
        let i = index(["example.com##+js(set, a, true)", "news.other.jp##+js(aopr, b)"])
        #expect(names(i, "example.com") == [["set-constant", "a", "true"]])
        #expect(names(i, "www.example.com") == [["set-constant", "a", "true"]])
        #expect(names(i, "badexample.com").isEmpty)
        #expect(names(i, "news.other.jp") == [["abort-on-property-read", "b"]])
        #expect(names(i, "other.jp").isEmpty)
    }

    @Test func 除くドメイン() {
        let i = index(["example.com,~shop.example.com##+js(nostif, adb)", "~safe.org##+js(acs, x)"])
        #expect(Set(names(i, "example.com")) == [["abort-current-script", "x"], ["no-setTimeout-if", "adb"]])
        #expect(names(i, "www.example.com").contains(["no-setTimeout-if", "adb"]))
        #expect(!names(i, "shop.example.com").contains(["no-setTimeout-if", "adb"]))
        // 除くだけの規則は、ほかのどこでも当たる
        #expect(names(i, "any.test").contains(["abort-current-script", "x"]))
        #expect(!names(i, "safe.org").contains(["abort-current-script", "x"]))
        #expect(!names(i, "a.safe.org").contains(["abort-current-script", "x"]))
    }

    /// `example.*` は公開サフィックスがなんであっても当たる
    @Test func TLDのワイルドカード() {
        let i = index(["example.*##+js(set, w, 1)", "~example.co.uk,example.*##+js(set, v, 2)"])
        #expect(names(i, "example.com").contains(["set-constant", "w", "1"]))
        #expect(names(i, "www.example.co.jp").contains(["set-constant", "w", "1"]))
        #expect(names(i, "example.co.uk") == [["set-constant", "w", "1"]])
        #expect(names(i, "notexample.com").isEmpty)
        #expect(ScriptletIndex.keys(for: "a.b.example.co.jp").contains("b.example.*"))
    }

    @Test func 例外() {
        let i = index([
            "example.com##+js(set, a, true)",
            "example.com##+js(aopr, b)",
            "shop.example.com#@#+js(set, a, true)",
            "other.com##+js(set, a, true)",
            "other.com#@#+js()",
            "##+js(nobab)",
            "#@#+js(nobab)",
        ])
        #expect(names(i, "example.com").count == 2)
        #expect(names(i, "shop.example.com") == [["abort-on-property-read", "b"]])
        #expect(names(i, "other.com").isEmpty)
        #expect(i.genericCalls().isEmpty)
    }

    @Test func 引数_別名_引用符_逃がした区切り() {
        let i = index([
            #"a.com##+js(trusted-rpfr, '"adSlots"', '"no_ads"', player?)"#,
            #"a.com##+js(rpnt, script, /a\,b/, x)"#,
            "a.com##+js(acs.js, Math.random, /\\.[a-z]+\\(/)",
            "a.com##+js(unknown-scriptlet, x)",
        ])
        let calls = names(i, "a.com")
        #expect(calls.contains(["trusted-replace-fetch-response", "\"adSlots\"", "\"no_ads\"", "player?"]))
        #expect(calls.contains(["trusted-replace-node-text", "script", "/a,b/", "x"]))
        #expect(calls.contains(["abort-current-script", "Math.random", "/\\.[a-z]+\\(/"]))
        #expect(calls.count == 3)
        #expect(i.discarded == 1)
    }

    /// `trusted-` は uBlock のリストにだけ許す
    @Test func trustedは許したリストだけ() {
        let i = index(["a.com##+js(trusted-set, x, json:{})"], trusted: false)
        #expect(names(i, "a.com").isEmpty)
        #expect(i.discarded == 1)
    }

    @Test func 正規表現のドメインは扱わない() {
        let i = index(["/^ads\\./##+js(set, a, 1)"])
        #expect(i.filters.isEmpty)
    }

    @Test func 前処理の条件() {
        let text = """
        !#if env_firefox
        a.com##+js(set, ff, 1)
        !#else
        a.com##+js(set, other, 1)
        !#endif
        !#if !cap_html_filtering && env_safari
        a.com##+js(set, safari, 1)
        !#endif
        """
        let lines = FilterPreprocessor.lines(text).map(String.init)
        #expect(lines == ["a.com##+js(set, other, 1)", "a.com##+js(set, safari, 1)"])
        #expect(FilterPreprocessor.evaluate("ext_ublock && !(env_firefox || env_chromium)"))
        #expect(!FilterPreprocessor.evaluate("env_mobile"))
    }

    @Test func 保存して読み直せる() throws {
        let i = index(["example.*##+js(set, a, 1)", "b.com#@#+js()"])
        let decoded = try JSONDecoder().decode(ScriptletIndex.self, from: JSONEncoder().encode(i))
        #expect(decoded == i)
        #expect(names(decoded, "example.org") == [["set-constant", "a", "1"]])
    }
}

/// 各スクリプトの動き。本物の WKWebView に文字列のページを読ませる（通信しない）
@MainActor
struct ScriptletBehaviorTests {
    /// `site.test` のページを、そのホストのスクリプトを入れて開く。`rules` は WebKit の規則（JSON）
    static func page(_ filters: [String], _ html: String, rules: String? = nil) async throws -> WKWebView {
        var index = ScriptletIndex()
        index.add(lines: filters.map { Substring($0) }, trusted: true)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(AdScriptlets.userScript(index: index, hosts: ["site.test"]))
        if let rules {
            let directory = FileManager.default.temporaryDirectory.appending(path: "VamosScriptletRules-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let store: WKContentRuleListStore = WKContentRuleListStore(url: directory)
            let list = try #require(try await store.compileContentRuleList(forIdentifier: "test", encodedContentRuleList: rules))
            configuration.userContentController.add(list)
        }
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString(html, baseURL: URL(string: "https://site.test/"))
        try await waiter.wait()
        return webView
    }

    /// ページの `window.r` が条件を満たすまで待って返す
    static func results(_ webView: WKWebView, until count: Int = 0) async throws -> [String] {
        var out: [String] = []
        _ = try await waitUntil(timeout: .seconds(5)) {
            out = (try await runJS(webView, "return JSON.stringify(window.r || [])") as? String).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
            return out.count >= count
        }
        return out
    }

    @Test func set_constant() async throws {
        let webView = try await Self.page(["site.test##+js(set, ads.enabled, false)", "site.test##+js(set, adblock, false)", "site.test##+js(set, check, noopFunc)"], """
        <script>
        window.ads = { enabled: true };
        window.adblock = true;
        window.r = [String(ads.enabled), String(window.adblock), typeof check];
        </script>
        """)
        #expect(try await Self.results(webView) == ["false", "false", "function"])
    }

    @Test func abort_on_property_read_と_write() async throws {
        let webView = try await Self.page(["site.test##+js(aopr, detectAdBlock)", "site.test##+js(aopw, adblockFound)"], """
        <script>
        window.r = [];
        window.onerror = () => { r.push('onerror'); };
        try { detectAdBlock.run(); r.push('read'); } catch (e) { r.push('threw-read'); }
        try { window.adblockFound = true; r.push('wrote'); } catch (e) { r.push('threw-write'); }
        </script>
        <script>detectAdBlock.run();</script>
        <script>r.push('after');</script>
        """)
        // 投げたエラーはページの onerror に届かない
        let got = try await Self.results(webView, until: 3)
        #expect(got == ["threw-read", "threw-write", "after"], "\(got)")
    }

    @Test func abort_current_script() async throws {
        let webView = try await Self.page(["site.test##+js(acs, document.createElement, adblock)"], """
        <script>window.r = [];</script>
        <script>/* adblock check */ try { document.createElement('div'); r.push('created'); } catch (e) { r.push('aborted'); }</script>
        <script>document.createElement('p'); r.push('other');</script>
        """)
        #expect(try await Self.results(webView, until: 2) == ["aborted", "other"])
    }

    @Test func json_prune() async throws {
        let webView = try await Self.page(["site.test##+js(json-prune, playerResponse.adPlacements adSlots, )", "site.test##+js(json-prune, needleOnly, mustHave)"], """
        <script>
        const a = JSON.parse('{"playerResponse":{"adPlacements":[1],"video":2},"adSlots":[3]}');
        const b = JSON.parse('{"needleOnly":1}');
        const c = JSON.parse('{"needleOnly":1,"mustHave":2}');
        window.r = [JSON.stringify(a), JSON.stringify(b), JSON.stringify(c)];
        </script>
        """)
        #expect(try await Self.results(webView) == [#"{"playerResponse":{"video":2}}"#, #"{"needleOnly":1}"#, #"{"mustHave":2}"#])
    }

    @Test func 応答の書き換え_fetch_と_XHR() async throws {
        let webView = try await Self.page([
            "site.test##+js(json-prune-fetch-response, adPlacements, , propsToMatch, /prune=1/)",
            "site.test##+js(json-prune-xhr-response, adPlacements, , propsToMatch, /prune=1/)",
            #"site.test##+js(trusted-rpfr, '"adSlots"', '"no_ads"', /replace=1/)"#,
        ], """
        <script>
        window.r = [];
        const url = (q) => 'data:application/json;' + q + ',' + encodeURIComponent('{"adPlacements":[1],"adSlots":[2],"keep":3}');
        (async () => {
          const a = await fetch(url('prune=1'));
          r.push('fetch:' + a.status + ':' + await a.text());
          const b = await fetch(url('replace=1'));
          r.push('rpfr:' + await b.text());
          const c = await fetch(url('other=1'));
          r.push('other:' + await c.text());
          const x = new XMLHttpRequest();
          x.open('GET', url('prune=1'));
          x.onload = () => r.push('xhr:' + x.responseText);
          x.send();
        })();
        </script>
        """)
        let r = try await Self.results(webView, until: 4)
        #expect(r == [
            #"fetch:200:{"adSlots":[2],"keep":3}"#,
            #"rpfr:{"adPlacements":[1],"no_ads":[2],"keep":3}"#,
            #"other:{"adPlacements":[1],"adSlots":[2],"keep":3}"#,
            #"xhr:{"adSlots":[2],"keep":3}"#,
        ])
    }

    /// 通信を止め、空の成功を返す（通信はしない）
    @Test func prevent_fetch_と_XHR() async throws {
        let webView = try await Self.page(["site.test##+js(no-fetch-if, ads.invalid)", "site.test##+js(no-xhr-if, ads.invalid)"], """
        <script>
        window.r = [];
        fetch('https://ads.invalid/check.js').then(async (x) => r.push('fetch:' + x.status + ':' + (await x.text()).length), () => r.push('fetch-error'));
        const x = new XMLHttpRequest();
        x.open('GET', 'https://ads.invalid/x');
        x.onload = () => r.push('xhr:' + x.status + ':' + x.readyState);
        x.onerror = () => r.push('xhr-error');
        x.send();
        </script>
        """)
        #expect(Set(try await Self.results(webView, until: 2)) == ["fetch:200:0", "xhr:200:4"])
    }

    @Test func タイマー() async throws {
        let webView = try await Self.page(["site.test##+js(nostif, adblock)", "site.test##+js(nosiif, /^function\\s*nag/)", "site.test##+js(nano-stb, countdown, 5000, 0.001)"], """
        <script>
        window.r = [];
        setTimeout(() => { /* adblock */ r.push('blocked-timeout'); }, 1);
        setTimeout(() => r.push('timeout'), 1);
        const id = setInterval(function nag() { r.push('nag'); }, 1);
        setTimeout(function countdown() { r.push('countdown'); }, 5000);
        </script>
        """)
        let r = try await Self.results(webView, until: 2)
        #expect(Set(r) == ["timeout", "countdown"])
    }

    @Test func prevent_addEventListener_と_noeval_if() async throws {
        let webView = try await Self.page(["site.test##+js(aeld, DOMContentLoaded, adblock)", "site.test##+js(noeval-if, adblock)"], """
        <script>
        window.r = [];
        document.addEventListener('DOMContentLoaded', function () { /* adblock */ r.push('blocked'); });
        document.addEventListener('DOMContentLoaded', function () { r.push('ok'); });
        eval("r.push('adblock eval')");
        eval("r.push('eval')");
        </script>
        """)
        #expect(try await Self.results(webView, until: 2) == ["eval", "ok"])
    }

    @Test func remove_attr_と_remove_class() async throws {
        let webView = try await Self.page(["site.test##+js(ra, onclick, a.ad)", "site.test##+js(rc, adblock-wall, body, stay)"], """
        <body class="adblock-wall keep"><a class="ad" onclick="go()">x</a><a class="other" onclick="go()">y</a></body>
        """)
        _ = try await waitUntil { try await runJS(webView, "return document.body.className") as? String == "keep" }
        let state = try await runJS(webView, "return [document.querySelector('a.ad').hasAttribute('onclick'), document.querySelector('a.other').hasAttribute('onclick'), document.body.className].join()") as? String
        #expect(state == "false,true,keep")
        // stay：あとから付いたものも外す
        _ = try await runJS(webView, "document.body.classList.add('adblock-wall')")
        #expect(try await waitUntil(timeout: .seconds(3)) { try await runJS(webView, "return document.body.className") as? String == "keep" })
    }

    @Test func cookieとストレージ() async throws {
        let webView = try await Self.page(["site.test##+js(set-cookie, consent, accept)", "site.test##+js(set-local-storage-item, adNotice, true)", "site.test##+js(set-cookie, bad, <script>)"], """
        <script>window.r = [document.cookie, String(localStorage.getItem('adNotice'))];</script>
        """)
        let r = try await Self.results(webView)
        #expect(r.first?.contains("consent=accept") == true)
        #expect(r.first?.contains("bad") == false)
        #expect(r.last == "true")
    }

    @Test func remove_node_text() async throws {
        let webView = try await Self.page(["site.test##+js(rmnt, script, adblock-check)", "site.test##+js(rpnt, script, NAG, OK)"], """
        <script>window.r = [];</script>
        <script>/* adblock-check */ r.push('blocked');</script>
        <script>r.push('NAG');</script>
        <script>r.push('kept');</script>
        """)
        #expect(try await Self.results(webView, until: 2) == ["OK", "kept"])
    }

    @Test func どのスクリプトも当たらないホストでは何も変えない() async throws {
        var index = ScriptletIndex()
        index.add(lines: ["other.test##+js(set, flag, true)"], trusted: true)
        let source = AdScriptlets.source(index: index, hosts: ["other.test"])
        let webView = try await Self.page([], "<script>window.flag = false; window.r = [String(flag)];</script>")
        #expect(try await Self.results(webView) == ["false"])
        #expect(source.contains("set-constant"))
    }
}

/// 見つかりにくさ：差し替えた関数が元の関数に見え、名前を残さず、属性を変えない。止めた読み込みは load に見える
@MainActor
struct ScriptletStealthTests {
    /// 差し替えのない、同じ WebKit のページで同じ式を評価する
    private func clean(_ body: String) async throws -> String? {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let waiter = LoadWaiter()
        webView.navigationDelegate = waiter
        webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://site.test/"))
        try await waiter.wait()
        return try await runJS(webView, body) as? String
    }

    static let probe = """
    const d = (o, k) => { const x = Object.getOwnPropertyDescriptor(o, k); return x ? [x.writable, x.enumerable, x.configurable, typeof x.get, typeof x.value].join(':') : 'none'; };
    const ts = Function.prototype.toString;
    return JSON.stringify({
      fetch: ts.call(fetch), fetchName: fetch.name, fetchLength: fetch.length,
      toStr: ts.call(ts), toStrViaToString: Function.prototype.toString.toString(),
      open: ts.call(XMLHttpRequest.prototype.open), send: XMLHttpRequest.prototype.send.toString(),
      status: ts.call(Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, 'status').get),
      parse: ts.call(JSON.parse), timeout: ts.call(setTimeout), listen: ts.call(EventTarget.prototype.addEventListener),
      descFetch: d(window, 'fetch'), descParse: d(JSON, 'parse'), descStatus: d(XMLHttpRequest.prototype, 'status'),
      descOpen: d(XMLHttpRequest.prototype, 'open'), descToString: d(Function.prototype, 'toString'), descTimeout: d(window, 'setTimeout'),
      keys: Object.getOwnPropertyNames(window).filter((k) => !['r'].includes(k)).sort().join(','),
      protoKeys: Object.getOwnPropertyNames(XMLHttpRequest.prototype).sort().join(','),
    });
    """

    @Test func 差し替えた関数は元の関数に見え_名前も属性も変わらない() async throws {
        let webView = try await ScriptletBehaviorTests.page([
            "site.test##+js(json-prune, adPlacements)", "site.test##+js(nostif, adb)", "site.test##+js(aeld, load, adb)",
            "site.test##+js(json-prune-fetch-response, ads, , propsToMatch, /x/)", "site.test##+js(no-xhr-if, ads)",
        ], "<p>x</p>")
        let patched = try #require(try await runJS(webView, Self.probe) as? String)
        let original = try #require(try await clean(Self.probe))
        let a = try JSONSerialization.jsonObject(with: Data(patched.utf8)) as? [String: AnyHashable]
        let b = try JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: AnyHashable]
        #expect(a == b)
        #expect((a?["fetch"] as? String)?.contains("function fetch() {\n    [native code]\n}") == true)
    }

    /// 別の枠の toString でも、元の関数に見える
    @Test func 別の枠から見ても元の関数に見える() async throws {
        let webView = try await ScriptletBehaviorTests.page(["site.test##+js(json-prune, x)"], "<iframe></iframe>")
        let text = try await runJS(webView, """
        const f = document.querySelector('iframe').contentWindow.Function.prototype.toString;
        return [f.call(fetch), f.call(JSON.parse)].join('|');
        """) as? String
        #expect(text?.components(separatedBy: "|").allSatisfy { $0.contains("[native code]") } == true)
    }

    /// 止めた広告のスクリプトは onerror ではなく onload になり、代わりの API が置かれる。広告のホストへの fetch・XHR は空の成功
    @Test func 止めたスクリプトは読み込めたように見え代わりのAPIが置かれる() async throws {
        let rules = #"""
        [\#(["doubleclick\\\\.net", "googlesyndication\\\\.com", "googleapis\\\\.com", "google-analytics\\\\.com", "googletagmanager\\\\.com", "ads\\\\.example\\\\.test"].map { #"{"trigger":{"url-filter":"^https?://([^/]+\\.)?\#($0)[/:]"},"action":{"type":"block"}}"# }.joined(separator: ","))]
        """#
        let webView = try await ScriptletBehaviorTests.page([], """
        <script>
        window.r = [];
        window.googletag = window.googletag || { cmd: [] };
        googletag.cmd.push(() => r.push('cmd'));
        window.dataLayer = [{ event: 'x', eventCallback: () => r.push('gtm-callback') }];
        </script>
        <script src="https://securepubads.g.doubleclick.net/tag/js/gpt.js" onload="r.push('gpt-load')" onerror="r.push('gpt-error')"></script>
        <script async src="https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js" onload="r.push('ads-load')" onerror="r.push('ads-error')"></script>
        <script src="https://www.googletagmanager.com/gtm.js?id=GTM-X" onload="r.push('gtm-load')"></script>
        <ins class="adsbygoogle"></ins>
        <img src="https://ads.example.test/banner/ad.gif" onload="r.push('img-load')" onerror="r.push('img-error')">
        <script>
        const s = document.createElement('script');
        s.src = 'https://imasdk.googleapis.com/js/sdkloader/ima3.js';
        s.onload = () => {
          r.push('ima-load');
          const loader = new google.ima.AdsLoader(new google.ima.AdDisplayContainer(document.body));
          loader.addEventListener(google.ima.AdErrorEvent.Type.AD_ERROR, (e) => r.push('ima-' + e.getError().getErrorCode()));
          loader.requestAds(new google.ima.AdsRequest());
        };
        s.onerror = () => r.push('ima-error');
        document.head.appendChild(s);
        fetch('https://www.google-analytics.com/g/collect').then((x) => r.push('fetch-' + x.status), () => r.push('fetch-error'));
        const x = new XMLHttpRequest();
        x.open('GET', 'https://securepubads.g.doubleclick.net/gampad/ads');
        x.onload = () => r.push('xhr-' + x.status);
        x.onerror = () => r.push('xhr-error');
        x.send();
        </script>
        """, rules: rules)
        let r = Set(try await Self.wait(webView, count: 11))
        #expect(r == ["cmd", "gpt-load", "ads-load", "gtm-load", "gtm-callback", "img-load", "ima-load", "ima-1009", "fetch-200", "xhr-200", "adsbygoogle-done"])
    }

    private static func wait(_ webView: WKWebView, count: Int) async throws -> [String] {
        var out: [String] = []
        _ = try await waitUntil(timeout: .seconds(6)) {
            out = (try await runJS(webView, """
            const extra = window.adsbygoogle && adsbygoogle.loaded && document.querySelector('ins.adsbygoogle').getAttribute('data-adsbygoogle-status') === 'done' && googletag.pubadsReady ? ['adsbygoogle-done'] : [];
            return JSON.stringify([...new Set(r)].concat(extra));
            """) as? String).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
            return out.count >= count
        }
        return out
    }
}
