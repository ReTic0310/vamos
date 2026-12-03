import Foundation
import Testing
@testable import Vamos

/// cb61c4d のレビューで見つかったコマンドバーの入力の解釈（9.3）と trusted- の範囲の再現。直したあとは退行のテストとして残す
@MainActor @Suite
struct ReviewCommitInputTests {
    @Test func 読み込まないスキームの判定() {
        // 当たってほしいもの
        for input in ["JavaScript:alert(1)", "  javascript:alert(1)", "\tFILE:///Users/a/My File.pdf", "view-source:https://a.example",
                      "about:config", "data:text/html,<b>x</b>", "webkit-fake-url://x", "x-apple-data-detectors:x"] {
            #expect(CommandInput.hasBlockedScheme(input), "\(input)")
            #expect(CommandInput.url(for: input, engine: .google) == nil, "\(input)")
        }
        // 当たってほしくないもの
        for input in ["about python", "data science", "file system", "localhost:3000", "user:pass@host.example", "about:blank", "mailto:a@b.example",
                      "%6Aavascript:alert(1)"] {
            #expect(!CommandInput.hasBlockedScheme(input), "\(input)")
        }
        // `%6Aavascript:` は検索に回る（開かない）
        let encoded = CommandInput.url(for: "%6Aavascript:alert(1)", engine: .google)
        #expect(encoded.map { URLSchemePolicy.kind(of: $0) } == .web)
    }

    /// 「語:」で始まる検索（空白を含む）は検索にする（L-a）。読み込まないスキームとして断るのは 1 語の入力と `スキーム://` の形と、
    /// `file:` で始まる入力（7c59096 のレビュー M2 で、`file:/Users/a/My File.pdf` を断るため、空白を含んでも断るようにした。
    /// 元はここに「file: too large」も検索できる例として入れていた）
    @Test func 語とコロンで始まる検索ができる() {
        for input in ["about: python", "data: 2024 report", "javascript:void(0) とは", "view-source: とは"] {
            let url = CommandInput.url(for: input, engine: .google)
            #expect(url?.host() == "www.google.com", "「\(input)」を検索できない")
            #expect(!CommandInput.isRefused(input), "\(input)")
        }
        // 1 語なら今までどおり断る
        for input in ["javascript:void(0)", "file:///Users/tao/a.pdf", "data:text/html,x", "about:config", "file:///Users/tao/My File.pdf",
                      "file: too large"] {
            #expect(CommandInput.url(for: input, engine: .google) == nil, "\(input)")
        }
    }

    /// スキームのないローカルのパスは、検索エンジンへ送らず、開きもしない（L-b）。`/r/apple subreddit` のような空白を含むものは検索。
    /// 7c59096 のレビュー（M2）で、最初の語が `/Users/`・`~/` などで始まるか `~` だけなら、空白を含んでも断るようにした
    /// （元は「~ とは」を検索できる例にしていた。最初の語が `~` なので、今は断る）
    @Test func スキームのないローカルのパスは検索エンジンへ送らない() {
        for input in ["/Users/tao/Documents/給与明細.pdf", "~/Desktop/secret.txt", "~", "  /etc/hosts  ", "/", "~ とは"] {
            let url = CommandInput.url(for: input, engine: .google)
            #expect(url == nil, "「\(input)」を \(url?.host() ?? "") へ送る")
            #expect(CommandInput.isRefused(input), "\(input)")
        }
        for input in ["/r/apple subreddit", "/ etc", "~user", "c++/cli"] {
            #expect(CommandInput.url(for: input, engine: .google)?.host() == "www.google.com", "「\(input)」を検索できない")
        }
    }

    @Test func trustedの範囲で絞っても広がらない() {
        var index = ScriptletIndex()
        index.add(lines: [
            "google.*,evil.example##+js(trusted-set, a, json:1)",
            "youtube.*##+js(trusted-set, b, json:2)",
            "sub.www.youtube.com,~x.sub.www.youtube.com##+js(trusted-set, c, json:3)",
            "www.youtube.com.evil.example##+js(trusted-set, d, json:4)",
        ], trusted: true, trustedScope: ["google.*", "www.youtube.com"])
        #expect(!index.calls(for: "www.google.com").isEmpty)
        #expect(!index.calls(for: "www.google.co.jp").isEmpty)
        #expect(index.calls(for: "evil.example").isEmpty)
        #expect(index.calls(for: "youtube.com").isEmpty)
        #expect(index.calls(for: "m.youtube.com").isEmpty)
        #expect(!index.calls(for: "sub.www.youtube.com").isEmpty)
        #expect(index.calls(for: "x.sub.www.youtube.com").isEmpty)
        #expect(index.calls(for: "www.youtube.com.evil.example").isEmpty)
        #expect(index.discarded == 2)
    }
}
