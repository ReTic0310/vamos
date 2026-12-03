import AppKit
import WebKit

/// リンクにポインタを載せたとき、行き先を Web 表示の左下に小さく出す（Arc・Safari と同じ。10.2）。
/// 公開 API に「ポインタの下のリンク」はないので、隔離した世界（`.defaultClient`）のスクリプトで調べて送る。
/// ページの世界からはこの受け口が見えないので、ページが偽の行き先を出させることはできない。
@MainActor
enum LinkHover {
    static let handlerName = "vamosHover"

    static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)
    }

    /// 同じリンクの上では送り直さない。リンクを外れたら空文字を送る
    static let source = """
    (() => {
      if (window.__vamosHover) return;
      window.__vamosHover = true;
      let last = null;
      const post = (href) => {
        if (href === last) return;
        last = href;
        try { window.webkit.messageHandlers.\(handlerName).postMessage(href); } catch (e) {}
      };
      const hrefOf = (node) => {
        for (let n = node; n; n = n.parentNode || n.host) {
          if (n.nodeType !== 1) continue;
          const name = n.localName;
          if (name !== 'a' && name !== 'area') continue;
          const raw = n.href;
          if (typeof raw === 'string') return raw;
          if (raw && typeof raw.baseVal === 'string' && raw.baseVal) {
            try { return new URL(raw.baseVal, document.baseURI).href; } catch (e) { return ''; }
          }
        }
        return '';
      };
      document.addEventListener('mouseover', (e) => {
        post(hrefOf(e.composedPath ? e.composedPath()[0] : e.target));
      }, true);
      document.addEventListener('mouseout', (e) => { if (!e.relatedTarget) post(''); }, true);
      window.addEventListener('blur', () => post(''));
      window.addEventListener('pagehide', () => post(''));
    })();
    """

    /// 出す文字：先頭（https を除いたホストまで）と残り。`https://` は省き、それ以外のスキームは残す（http は安全でないことが分かるように）。
    /// ホストに手を加えないのは URL バーと同じ（N-04）
    nonisolated static func parts(_ href: String) -> (head: String, tail: String)? {
        let text = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        var rest = text
        var prefix = ""
        if rest.lowercased().hasPrefix("https://") {
            rest = String(rest.dropFirst("https://".count))
        } else if let range = rest.range(of: "://") {
            prefix = String(rest[..<range.upperBound])
            rest = String(rest[range.upperBound...])
        } else {
            // mailto: や javascript: など、ホストのないもの
            return (text.removingPercentEncoding ?? text, "")
        }
        // ホストは手を加えない（国際化ドメイン名は Punycode のまま。10.2）。パス以降だけ読めるように戻す
        let hostEnd = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        let rawTail = String(rest[hostEnd...])
        var tail = rawTail.removingPercentEncoding ?? rawTail
        if tail == "/" { tail = "" }
        // ユーザー情報（`google.com@evil.com` の前半）は出さない。URL バーと同じ（N-04）
        var host = String(rest[..<hostEnd])
        if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
        return (prefix + host, tail)
    }
}

/// スクリプトからの知らせを受けて、そのタブの表示に渡す。受け口は WebKit が強く持つので、渡す先は弱く持つ
@MainActor
final class LinkHoverHandler: NSObject, WKScriptMessageHandler {
    private let onHover: (WKWebView, String) -> Void

    init(onHover: @escaping (WKWebView, String) -> Void) {
        self.onHover = onHover
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView = message.webView, let href = message.body as? String else { return }
        onHover(webView, String(href.prefix(4096)))
    }
}

/// 左下の小さな札。クリックは下のページに通す
@MainActor
final class LinkStatusView: CardView {
    private let label = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?
    private(set) var href: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        radius = 7
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.14)
        shadow.shadowBlurRadius = 6
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        self.shadow = shadow
        alphaValue = 0
        label.lineBreakMode = .byTruncatingMiddle
        label.maximumNumberOfLines = 1
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// `nil` か空なら少し待ってから消す（隣のリンクへ移るときにちらつかない）
    func show(_ href: String?) {
        hideWork?.cancel()
        guard let href, let parts = LinkHover.parts(href) else {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.href = nil
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.15
                    self.animator().alphaValue = 0
                }
            }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
            return
        }
        self.href = href
        renderCard()
        let colors = themeColors
        let headAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: colors.fg]
        // 札の文字の幅（タブの表示の 6 割から左右の余白を除く。まだ置かれていなければ既定の幅）
        let width = superview.map { $0.bounds.width * 0.6 - 16 } ?? Self.defaultTextWidth
        // パスが続くときは、末尾を省いた印（…）とラベルの余白の分を残す（ホストの最後の文字が印に替わらないように）
        let headWidth = parts.tail.isEmpty ? width - 6 : width - 24
        let text = NSMutableAttributedString(string: Self.elidedHead(parts.head, width: headWidth, attributes: headAttributes), attributes: headAttributes)
        text.append(NSAttributedString(string: parts.tail, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: colors.fg2,
        ]))
        // ホストは先に左から省いて幅に収めた（登録可能なドメインを必ず残す。URL バーと同じ。10.2、N-04）。残りの幅にパスを入るだけ出し、末尾を省く
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        label.attributedStringValue = text
        if alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.08
                animator().alphaValue = 1
            }
        }
    }

    /// タブに置かれる前の札の文字の幅
    static let defaultTextWidth: CGFloat = 400

    /// 先頭（スキームとホストとポート）を幅に収める。ホストは左から省き、登録可能なドメインを残す（URLText.elideHost）
    static func elidedHead(_ head: String, width: CGFloat, attributes: [NSAttributedString.Key: Any]) -> String {
        // `https://` は parts が省いている。ほかのスキームは「スキーム://」で始まる。mailto: などホストのないものは省かない
        guard NSAttributedString(string: head, attributes: attributes).size().width > width else { return head }
        var scheme = ""
        var host = head
        if let range = head.range(of: "://") {
            scheme = String(head[..<range.upperBound])
            host = String(head[range.upperBound...])
        } else if head.contains(":") && !head.contains(".") {
            return head
        }
        var port = ""
        if !host.hasPrefix("["), let colon = host.lastIndex(of: ":") {
            port = String(host[colon...])
            host = String(host[..<colon])
        }
        let fixed = NSAttributedString(string: scheme + port, attributes: attributes).size().width
        return scheme + URLText.elideHost(host, width: width - fixed, attributes: attributes) + port
    }

    /// すぐに消す（ページが変わった、タブを外したとき）
    func hideNow() {
        hideWork?.cancel()
        href = nil
        alphaValue = 0
    }
}
