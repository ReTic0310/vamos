import Foundation
import Testing
import WebKit
@testable import Vamos

/// 広告ブロック（F-18、9.10）
struct FilterConverterTests {
    private func one(_ line: String) -> ContentRule? {
        let output = FilterConverter.convert(line)
        #expect(output.rules.count <= 1)
        return output.rules.first
    }

    @Test func ホストの規則はそのホストとサブドメインだけに当たる() throws {
        let rule = try #require(one("||ads.example.com^"))
        #expect(rule.action.type == "block")
        #expect(rule.trigger.urlFilter == "^[^:]+://+([^:/]+\\.)?ads\\.example\\.com[/:]")
        let regex = try Regex(rule.trigger.urlFilter)
        #expect("https://ads.example.com/x.js".contains(regex))
        #expect("https://cdn.ads.example.com/x.js".contains(regex))
        #expect("https://ads.example.com:8443/".contains(regex))
        #expect(!"https://ads.example.community/".contains(regex))
        #expect(!"https://badads.example.com/".contains(regex))
    }

    @Test func パスの規則と区切りの記号() throws {
        let rule = try #require(one("/js/flyad.js"))
        #expect(rule.trigger.urlFilter == "/js/flyad\\.js")
        let tail = try #require(one("/banner.gif^"))
        let regex = try Regex(tail.trigger.urlFilter)
        #expect("https://a.com/banner.gif".contains(regex))
        #expect("https://a.com/banner.gif?x=1".contains(regex))
        #expect(!"https://a.com/banner.gifs".contains(regex))
        #expect(try #require(one("|https://ads.")).trigger.urlFilter == "^https://ads\\.")
        #expect(try #require(one("*/ad/*.png|")).trigger.urlFilter == "/ad/.*\\.png$")
    }

    @Test func 指定を引き継ぐ() throws {
        let rule = try #require(one("||tracker.example^$script,third-party,domain=a.com|b.com"))
        #expect(rule.trigger.resourceType == ["script"])
        #expect(rule.trigger.loadType == ["third-party"])
        #expect(rule.trigger.ifDomain == ["*a.com", "*b.com"])
        let unless = try #require(one("/ad.js$domain=~a.com"))
        #expect(unless.trigger.unlessDomain == ["*a.com"])
        let excluded = try #require(one("/ad/*$~script"))
        #expect(excluded.trigger.resourceType?.contains("script") == false)
        #expect(excluded.trigger.resourceType?.contains("image") == true)
    }

    /// `$ping` を全部の通信（raw）にしてしまい、よそへの fetch がすべて止まっていた
    @Test func 種類はWebKitの細かい種類に() throws {
        #expect(try #require(one("/beacon$ping")).trigger.resourceType == ["ping"])
        #expect(try #require(one("/api/*$xmlhttprequest")).trigger.resourceType == ["fetch"])
        #expect(try #require(one("/ws/*$websocket")).trigger.resourceType == ["websocket"])
        #expect(FilterConverter.convert("/x$~script").rules.first?.trigger.resourceType?.contains("raw") == false)
        // 何にでも当たる規則：ping だけなら許す。fetch などは、サイトで絞っていなければ捨てる
        #expect(try #require(one("*$ping,third-party")).trigger.resourceType == ["ping"])
        #expect(FilterConverter.convert("*$xmlhttprequest,third-party").rules.isEmpty)
        #expect(try #require(one("$third-party,xmlhttprequest,domain=example.org")).trigger.ifDomain == ["*example.org"])
    }

    @Test func 埋め込みのページは子の枠の規則に() {
        let rules = FilterConverter.convert("||ads.example^$subdocument,script").rules
        #expect(rules.count == 2)
        #expect(rules.contains { $0.trigger.resourceType == ["document"] && $0.trigger.loadContext == ["child-frame"] })
        #expect(rules.contains { $0.trigger.resourceType == ["script"] && $0.trigger.loadContext == nil })
    }

    @Test func 扱えない規則は捨てる() {
        let lines = [
            "/^https?:\\/\\/ads\\./",            // 正規表現
            "||example.com^$csp=script-src 'none'", // 未対応の指定
            "@@||example.com^$redirect=noop.js", // 例外の redirect
            "example.com#?#.ad:-abp-has(.x)",    // 拡張のセレクタ
            "##.ad:has-text(広告)",
            "a.com,~b.a.com##.ad",               // 含むと除くが混ざる
            "google.*##.ad",                     // TLD のワイルドカード
            "||例え.jp^",                         // ASCII でない
            "*",                                 // 何にでも当たる
            "||ads.example^$document",           // ページそのものを止める
        ]
        let output = FilterConverter.convert(lines.joined(separator: "\n"))
        #expect(output.rules.isEmpty)
        #expect(output.discarded == lines.count)
    }

    @Test func 隠す規則() throws {
        let generic = try #require(one("##.ADBox"))
        #expect(generic.action == .init(type: "css-display-none", selector: ".ADBox"))
        #expect(generic.trigger.urlFilter == ".*")
        #expect(generic.trigger.ifDomain == nil)
        let site = try #require(one("example.com,example.net##div[id^=\"ad-\"]"))
        #expect(site.trigger.ifDomain == ["*example.com", "*example.net"])
        #expect(site.action.selector == "div[id^=\"ad-\"]")
    }

    @Test func 例外は最後に置く() {
        let output = FilterConverter.convert("""
        ! Version: 202612021829
        @@||cdn.example.com/ads/ok.js
        ||cdn.example.com/ads/
        ##.ad
        @@||example.org^$document
        """)
        #expect(output.listVersion == "202612021829")
        // 隠す規則のリストと止める規則のリストに分かれ、ページ全体の例外はどちらの最後にも付く
        #expect(output.rules.map(\.action.type) == ["css-display-none", "ignore-previous-rules", "block", "ignore-previous-rules", "ignore-previous-rules"])
        #expect(output.rules[1].trigger.ifDomain == ["*example.org"])
        #expect(output.rules.last?.trigger.ifDomain == ["*example.org"])
    }

    /// `$generichide` は汎用の隠す規則の直後に置き、それだけを打ち消す（YouTube のロゴが一部隠れていた）
    @Test func 汎用の隠す規則を切る例外() {
        let output = FilterConverter.convert("""
        ||ads.example^
        youtube.com##.ad-slot
        ##.logo-part
        @@||www.youtube.com^$generichide
        @@||example.net^$elemhide
        @@||cdn.example/ok.js
        """)
        let kinds = output.rules.map { rule -> String in
            switch rule.action.type {
            case "css-display-none": rule.trigger.ifDomain == nil ? "汎用" : "サイト"
            case "block": "止める"
            default: rule.trigger.urlFilter.contains("youtube") ? "汎用の例外" : rule.trigger.urlFilter.contains("example\\.net") ? "隠す例外" : "通信の例外"
            }
        }
        #expect(kinds == ["汎用", "汎用の例外", "サイト", "隠す例外", "止める", "通信の例外"])
        #expect(output.discarded == 0)
        // ほかの指定と混ざったものは扱わない
        #expect(FilterConverter.convert("@@||a.com^$generichide,script").rules.isEmpty)
    }

    @Test func 上限を超えたら分け例外はどれにも付ける() {
        var collector = FilterConverter.Collector()
        collector.add(lines: (0..<5).map { Substring("/a\($0)") } + ["@@/ok", "@@||site.example^$document", "##.ad"])
        let parts = collector.finish(limit: 4)
        // 隠す規則のリスト 1 つと、止める規則のリスト 3 つ（2 件ずつ ＋ 通信の例外 ＋ ページの例外）
        #expect(parts.count == 4)
        for part in parts {
            #expect(part.count <= 4)
            // ページ全体の例外は、どのリストの最後にも付く
            #expect(part.last?.trigger.ifDomain == ["*site.example"])
        }
        #expect(parts[0].first?.action.type == "css-display-none")
        #expect(parts.joined().filter { $0.action.type == "block" }.count == 5)
        #expect(parts.dropFirst().allSatisfy { $0.dropLast().last?.trigger.urlFilter == "/ok" })
    }
}

/// リストをまたぐ例外と、uBlock Origin の書き方
struct FilterCollectorTests {
    private func rules(_ lists: [[Substring]]) -> [ContentRule] {
        var collector = FilterConverter.Collector()
        for lines in lists { collector.collectBadFilters(lines) }
        for lines in lists { collector.add(lines: lines) }
        return Array(collector.finish().joined())
    }

    /// `#@#` は、汎用の規則にはそのサイトを除く指定を足し、サイトの規則からはそのサイトを除く。別のリストの例外も効く
    @Test func 隠す規則の例外はリストをまたいで効く() {
        let all = rules([["##.banner", "example.com,other.com##.side", "##.gone", "shop.example.com##.side"],
                         ["example.com#@#.banner", "example.com#@#.side", "#@#.gone", "example.com##+js(set, a, 1)"]])
        let banner = all.first { $0.action.selector == ".banner" }
        #expect(banner?.trigger.unlessDomain == ["*example.com"])
        #expect(banner?.trigger.ifDomain == nil)
        let side = all.filter { $0.action.selector == ".side" }
        #expect(side.map(\.trigger.ifDomain) == [["*other.com"]])
        #expect(!all.contains { $0.action.selector == ".gone" })
    }

    /// 広告ブロックの検出の囮は、汎用の隠す規則では隠さない（サイトを決めた規則は残す）
    @Test func 囮の名前は汎用の隠す規則から除く() {
        let all = rules([["##.adsbox", "##.pub_300x250", "##.real-ad", "example.com##.adsbox"]])
        #expect(all.compactMap(\.action.selector) == [".real-ad", ".adsbox"])
        #expect(all.last?.trigger.ifDomain == ["*example.com"])
    }

    @Test func badfilterで打ち消す() {
        let all = rules([["||ads.example^$script", "||keep.example^"], ["||ads.example^$script,badfilter"]])
        #expect(all.map(\.trigger.urlFilter) == [try! #require(FilterConverter.urlFilter("||keep.example^"))])
    }

    /// `$redirect=` は止める規則として扱う（失敗はページのスクリプトが成功に見せる）
    @Test func redirectは止める規則() {
        let all = rules([["||securepubads.g.doubleclick.net/tag/js/gpt.js$script,redirect=googletagservices_gpt.js", "||x.example^$redirect-rule=noopjs"]])
        #expect(all.count == 1)
        #expect(all.first?.action.type == "block")
        #expect(all.first?.trigger.resourceType == ["script"])
    }
}

@MainActor
struct ContentBlockerTests {
    @Test func 例外はホストとサブドメインに効く() {
        let exceptions = ["example.com"]
        #expect(ContentBlocker.isException("example.com", in: exceptions))
        #expect(ContentBlocker.isException("www.example.com", in: exceptions))
        #expect(ContentBlocker.isException("news.example.com", in: exceptions))
        #expect(!ContentBlocker.isException("badexample.com", in: exceptions))
        #expect(!ContentBlocker.isException(nil, in: exceptions))
        #expect(ContentBlocker.exceptionHost("WWW.Example.COM") == "example.com")
    }

    @Test func 切る入れるを切り替える() {
        let browser = Browser(state: .initial())
        var events: [Browser.Event] = []
        browser.onEvent = { events.append($0) }
        #expect(browser.toggleBlockerException(host: "www.example.com") == true)
        #expect(browser.state.blockerExceptions == ["example.com"])
        // サブドメインで入れ直しても、元の例外が外れる
        #expect(browser.toggleBlockerException(host: "news.example.com") == false)
        #expect(browser.state.blockerExceptions.isEmpty)
        browser.toggleBlockerException(host: "a.com")
        browser.removeBlockerException("a.com")
        #expect(browser.state.blockerExceptions.isEmpty)
        #expect(events.filter { $0 == .blockerExceptionsChanged }.count == 4)
    }

    /// 同梱した一式を WebKit が受け付け（1 つでも受け付けない規則があるとリスト全体が使えない）、
    /// 規則とスクリプトをタブに付け外しでき、ほかのスクリプトは残る
    @Test func 同梱した一式をコンパイルし付け外しできる() async throws {
        // アプリの規則の保存場所（WKContentRuleListStore.default()）には触れない
        let directory = FileManager.default.temporaryDirectory.appending(path: "VamosRuleTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store: WKContentRuleListStore = WKContentRuleListStore(url: directory)
        let blocker = ContentBlocker()
        var ready = false
        blocker.onReady = { ready = true }
        await blocker.load(store: store)
        let manifest = try #require(blocker.manifest)
        #expect(ready)
        #expect(blocker.ruleLists.count == manifest.parts.count)
        #expect(manifest.converter == FilterConverter.version)
        #expect(manifest.lists.map(\.name) == FilterSource.all.map(\.name))
        // YouTube の広告の情報を除くスクリプトが uBlock のリストから入っている
        let youtube = blocker.scriptlets.calls(for: "www.youtube.com").map { blocker.scriptlets.calls[$0][0] }
        #expect(youtube.contains("json-prune-fetch-response"))
        #expect(youtube.contains("set-constant"))
        // 2 回目は保存から読む（コンパイルし直さない）
        let ids = Set(await store.availableIdentifiers() ?? [])
        #expect(ids == Set(manifest.parts.map { ContentBlocker.identifier(generation: manifest.generation, part: $0) }))

        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: "/* other */", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        blocker.apply(to: controller, enabled: true, host: "www.youtube.com")
        #expect(controller.userScripts.filter(AdScriptlets.isOurs).count == 1)
        #expect(controller.userScripts.contains { $0.source == "/* other */" })
        #expect(blocker.scriptHosts(of: controller) == ["www.youtube.com"])
        #expect(controller.userScripts.first(where: AdScriptlets.isOurs)?.source.contains("json-prune-fetch-response") == true)
        // 専用のスクリプトのないホストは覚えない（入れ直さない）
        blocker.prepareFrame(controller, host: "no-scriptlets.example")
        #expect(blocker.scriptHosts(of: controller) == ["www.youtube.com"])
        // サイト単位で切ると、規則もスクリプトも外れる
        blocker.apply(to: controller, enabled: false, host: "www.youtube.com")
        #expect(!controller.userScripts.contains(where: AdScriptlets.isOurs))
        #expect(controller.userScripts.contains { $0.source == "/* other */" })
        #expect(!blocker.isApplied(to: controller))
    }
}
