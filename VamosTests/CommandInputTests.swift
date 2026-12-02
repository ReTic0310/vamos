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

    @Test func 空なら何もしない() {
        #expect(url("   ") == nil)
    }
}
