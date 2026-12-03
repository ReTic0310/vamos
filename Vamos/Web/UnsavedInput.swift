import WebKit

/// 利用者が入力欄（input・textarea・編集できる要素）に打ち込んで、まだ送っていないページか（9.4）。
/// 自動アンロードで打った文字を失わないよう、その間はアンロードしない。
/// 専用の隔離した世界のスクリプトで、本物の入力（`isTrusted`）だけを見る。受け口もその世界にだけ置くので、ページの世界からは見えない。
/// ただし `document.execCommand('insertText')` はスクリプトだけで `isTrusted` の入力を起こせるので、印を立てるのは、
/// AppKit が受けた本物のキー・クリック（`VamosWebView.lastUserInput`）から数秒のうちに来た知らせだけにする（ページは立てられない）
@MainActor
enum UnsavedInput {
    static let handlerName = "vamosInput"
    static let world = WKContentWorld.world(name: "VamosInput")

    static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }

    /// 打ち込んだら true を 1 度だけ送る。フォームを送ったら false。一番上の枠では、文書を読み込むたびに false から始める
    /// （移動で前の入力はなくなる）。戻る・進むのキャッシュから戻ったページは、そのときの値を送り直す
    static let source = """
    (() => {
      if (window.__vamosInput) return;
      window.__vamosInput = true;
      let dirty = false;
      const post = (value) => {
        try { window.webkit.messageHandlers.\(handlerName).postMessage(value); } catch (e) {}
      };
      const editable = (node) => {
        if (!node || node.nodeType !== 1) return false;
        const name = node.localName;
        if (name === 'textarea') return true;
        if (name === 'input') {
          const type = (node.type || '').toLowerCase();
          return !['button', 'submit', 'reset', 'image', 'checkbox', 'radio', 'file', 'range', 'color', 'hidden'].includes(type);
        }
        return node.isContentEditable === true;
      };
      document.addEventListener('input', (e) => {
        if (!e.isTrusted) return;
        const target = e.composedPath ? e.composedPath()[0] : e.target;
        if (!editable(target)) return;
        dirty = true;
        post(true);
      }, true);
      document.addEventListener('submit', (e) => {
        if (!e.isTrusted) return;
        dirty = false;
        post(false);
      }, true);
      window.addEventListener('pageshow', (e) => { if (e.persisted && window === window.top) post(dirty); });
      if (window === window.top) post(false);
    })();
    """
}

/// スクリプトからの知らせを、その WebView の印にする。受け口は WebKit が強く持つので、状態は WebView の側に置く
@MainActor
final class UnsavedInputHandler: NSObject, WKScriptMessageHandler {
    static let shared = UnsavedInputHandler()

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView = message.webView as? VamosWebView, let dirty = message.body as? Bool else { return }
        // 枠の中で文書が入れ替わっても、一番上の枠の入力は消さない。消すのは一番上の枠の知らせ（移動・送信）だけ
        if dirty {
            // 本物の操作の直後でなければ、ページのスクリプトが起こした入力として無視する
            guard let last = webView.lastUserInput, Date().timeIntervalSince(last) <= VamosWebView.userInputWindow else { return }
            webView.hasUnsavedInput = true
        } else if message.frameInfo.isMainFrame {
            webView.hasUnsavedInput = false
        }
    }
}
