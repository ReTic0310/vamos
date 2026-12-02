import Foundation
import Testing
@testable import Vamos

/// リンクの行き先の札に出す文字（10.2）
struct LinkHoverTests {
    @Test func httpsは省きホストとそれ以外に分ける() {
        let parts = LinkHover.parts("https://developer.apple.com/documentation/webkit?x=1#y")
        #expect(parts?.head == "developer.apple.com")
        #expect(parts?.tail == "/documentation/webkit?x=1#y")
    }

    @Test func httpは安全でないと分かるよう残す() {
        let parts = LinkHover.parts("http://example.com:8080/a")
        #expect(parts?.head == "http://example.com:8080")
        #expect(parts?.tail == "/a")
    }

    @Test func ルートだけならホストだけ() {
        #expect(LinkHover.parts("https://example.com/")?.tail == "")
        #expect(LinkHover.parts("https://example.com")?.head == "example.com")
    }

    @Test func 日本語はデコードして読めるように() {
        let parts = LinkHover.parts("https://ja.wikipedia.org/wiki/%E6%AD%B4%E5%8F%B2")
        #expect(parts?.tail == "/wiki/歴史")
    }

    @Test func ホストのないものはそのまま() {
        #expect(LinkHover.parts("mailto:someone@example.com")?.head == "mailto:someone@example.com")
        #expect(LinkHover.parts("")  == nil)
        #expect(LinkHover.parts("  ") == nil)
    }
}

extension LinkHoverTests {
    @Test func ホストはPunycodeのまま変えない() {
        let parts = LinkHover.parts("https://xn--r8jz45g.jp/%E3%81%82")
        #expect(parts?.head == "xn--r8jz45g.jp")
        #expect(parts?.tail == "/あ")
    }
}

extension LinkHoverTests {
    @Test func ユーザー情報は出さない() {
        #expect(LinkHover.parts("https://google.com@evil.example/login")?.head == "evil.example")
        #expect(LinkHover.parts("http://user:pass@example.com/")?.head == "http://example.com")
    }
}
