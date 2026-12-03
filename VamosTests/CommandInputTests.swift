import Foundation
import Testing
@testable import Vamos

struct CommandInputTests {
    private func url(_ input: String, _ engine: SearchEngine = .google) -> String? {
        CommandInput.url(for: input, engine: engine)?.absoluteString
    }

    @Test func スキームがあればそのまま() {
        #expect(url("https://example.com/a?b=c") == "https://example.com/a?b=c")
        #expect(url("about:blank") == "about:blank")
    }

    @Test func ドットを含めばhttps() {
        #expect(url("example.com") == "https://example.com")
        #expect(url("example.co.jp/path") == "https://example.co.jp/path")
    }

    @Test func localhostはhttp() {
        #expect(url("localhost:3000") == "http://localhost:3000")
    }

    @Test func それ以外は検索() {
        #expect(url("vamos") == "https://www.google.com/search?q=vamos")
        #expect(url("example.com とは") == "https://www.google.com/search?q=example.com%20%E3%81%A8%E3%81%AF")
        #expect(url("a&b=c#d", .duckDuckGo) == "https://duckduckgo.com/?q=a%26b%3Dc%23d")
    }

    /// 読み込まないスキームは開かず、検索エンジンにも送らない（ローカルのパスが漏れない）
    @Test func 読み込まないスキームは何もしない() {
        for input in ["file:///Users/tao/Documents/給与明細.pdf", "file:///Users/tao/My Secret.pdf", "FILE:///etc/passwd",
                      "javascript:alert(1)", "javascript://%0Aalert(1)", "vbscript:msgbox(1)", "data:text/html,hi",
                      "blob:https://a.example/1", "view-source:https://a.example/", "about:config", "x-apple-ql-id://a"] {
            #expect(url(input) == nil, "\(input)")
            #expect(CommandInput.hasBlockedScheme(input), "\(input)")
            #expect(CommandBarModel.suggestURL(for: input, engine: .google) == nil, "\(input)")
        }
        // 当たらないもの
        #expect(url("about:blank") == "about:blank")
        #expect(url("localhost:3000") == "http://localhost:3000")
        #expect(url("mailto:a@example.com") == "mailto:a@example.com")
        #expect(url("example.com:8080/x") == "https://example.com:8080/x")
        #expect(url("note: buy milk") == "https://www.google.com/search?q=note:%20buy%20milk")
        #expect(!CommandInput.hasBlockedScheme("https://example.com/file:x"))
    }

    @Test func 空なら何もしない() {
        #expect(url("   ") == nil)
    }
}
