import AppKit
import Testing
@testable import Vamos

/// URL バーの見せ方（10.2、N-04）
@MainActor
struct URLTextTests {
    private func text(_ string: String) -> String {
        URLText.attributed(URL(string: string), size: 12).string
    }

    @Test func httpsを省きパスを残す() {
        #expect(text("https://www.example.co.jp/news/") == "www.example.co.jp/news/")
        #expect(text("https://example.com/") == "example.com")
        #expect(text("https://example.com/search?q=a") == "example.com/search?q=a")
    }

    /// http は警告の印（添付の 1 文字）のあとにスキームを残す
    @Test func httpは残す() {
        #expect(text("http://example.com/a").hasSuffix(" http://example.com/a"))
    }

    /// ポートが違えば別のオリジンなので省かない
    @Test func ポートを出す() {
        #expect(text("http://localhost:8765/links.html").hasSuffix("http://localhost:8765/links.html"))
        #expect(text("https://example.com:8443/") == "example.com:8443")
        #expect(text("http://[::1]:8080/").hasSuffix("http://[::1]:8080"))
    }

    @Test func ホストのないもの() {
        #expect(text("about:blank") == "about:blank")
        #expect(URLText.attributed(nil, size: 12).string == "検索するか URL を入力")
    }
}
