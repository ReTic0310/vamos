import Foundation
import Testing
@testable import Vamos

struct PublicSuffixListTests {
    let psl = PublicSuffixList.shared

    @Test func 登録可能なドメインを切り出す() {
        #expect(psl.registrableDomain(of: "www.example.com") == "example.com")
        #expect(psl.registrableDomain(of: "a.b.example.co.jp") == "example.co.jp")
        #expect(psl.registrableDomain(of: "user.github.io") == "user.github.io")
        #expect(psl.registrableDomain(of: "example.com") == "example.com")
        #expect(psl.registrableDomain(of: "localhost") == nil)
    }

    @Test func 公開サフィックスそのものとIPアドレスはnil() {
        #expect(psl.registrableDomain(of: "co.jp") == nil)
        #expect(psl.registrableDomain(of: "github.io") == nil)
        #expect(psl.registrableDomain(of: "192.168.0.1") == nil)
        #expect(psl.isPublicSuffix("co.jp"))
        #expect(!psl.isPublicSuffix("example.co.jp"))
    }

    @Test func ワイルドカードと例外() {
        // *.ck と !www.ck
        #expect(psl.registrableDomain(of: "a.b.ck") == "a.b.ck")
        #expect(psl.registrableDomain(of: "www.ck") == "www.ck")
    }

    @Test func 国際化ドメイン名はPunycodeで扱う() {
        #expect(Punycode.encode("日本語") == "wgv71a119e")
        #expect(Punycode.encode("bücher") == "bcher-kva")
        // 公司.cn は公開サフィックス
        #expect(psl.isPublicSuffix("xn--55qx5d.cn"))
        #expect(psl.registrableDomain(of: "www.example.xn--55qx5d.cn") == "example.xn--55qx5d.cn")
    }
}
