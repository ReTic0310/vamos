import AppKit
import WebKit

/// はじめの案内（初めて起動したとき。メニューの「はじめの案内を表示」からも出せる）。Roa の案内と同じ体験：
/// 選んだ色のメッシュグラデーションの中を、ラバランプのように色のかたまりがゆっくり上下する。
/// 幕開け → 色 → Arc から引っ越し（→ 何を取り込むか選ぶ）→ 既定のブラウザ → 覚えておく 3 つ → 準備完了。
/// 背景のぼかし・溶け合い・すりガラスは CSS がいちばん素直に書けるので、窓いっぱいに重ねた WKWebView に描く。
/// 通信はせず、データも残さない（非永続のデータストア）。ページからの知らせは `vamos` の窓口で受ける
@MainActor
final class WelcomeView: NSView, WKScriptMessageHandler, WKNavigationDelegate {
    /// 色を選び直して先へ進んだとき（最初の色、ほかの色）
    var onColor: (([String]) -> Void)?
    /// 「Arc から取り込む…」：Arc を読んで `showArcPreview` か `showArcError` を呼ぶ
    var onImportArc: (() -> Void)?
    /// 選ぶ画面の「取り込む」：取り込んで `showArcDone` を呼ぶ
    var onArcImport: ((ArcImportFlow.Choice) -> Void)?
    /// 終わったとき（「Vamos をはじめる」）
    var onFinish: (() -> Void)?
    /// 一つ目の画面を描き終えたとき（描けなかったときも、少し待って呼ぶ）。一度だけ
    var onReady: (() -> Void)?
    /// 描き終えたら、溶け込ませずにそのまま出す（初めての起動で、窓ごと出すとき）
    var appearsAtOnce = false
    private var isReady = false

    private var webView: WKWebView!

    init(currentColor: String, isDefaultBrowser: Bool) {
        super.init(frame: .zero)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let controller = WKUserContentController()
        // 一つ目の画面を描く前に、今の様子を渡しておく
        let boot = "window.VAMOS = { color: \(Self.jsString(currentColor)), isDefault: \(isDefaultBrowser) };"
        controller.addUserScript(WKUserScript(source: boot, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        controller.add(WeakHandler(self), name: "vamos")
        config.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.underPageBackgroundColor = NSColor(srgbRed: 0.56, green: 0.53, blue: 0.91, alpha: 1)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.allowsMagnification = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        self.webView = webView
        // 上の縁は窓を動かせるようにしておく（案内のあいだも窓を掴んで動かせる）
        let grip = DragStrip()
        grip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grip)
        NSLayoutConstraint.activate([
            grip.leadingAnchor.constraint(equalTo: leadingAnchor),
            grip.trailingAnchor.constraint(equalTo: trailingAnchor),
            grip.topAnchor.constraint(equalTo: topAnchor),
            grip.heightAnchor.constraint(equalToConstant: 14),
        ])
        // 読み終わるまでは透明にしておき、白く光らないようにする
        alphaValue = 0
        webView.loadHTMLString(Self.localizedHTML, baseURL: nil)
        // 描けたという知らせが来なくても、いつまでも隠したままにはしない
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fallbackDelay) { [weak self] in self?.ready(fromPage: false) }
    }

    /// 描き終えた知らせを待つ長さ（試験では延ばす）
    static var fallbackDelay: TimeInterval = 2
    /// 試験用：ページの知らせで見せたか（待ちきりではなく）
    private(set) var readyFromPage = false

    /// 一つ目の画面を描き終えた：見せる
    private func ready(fromPage: Bool) {
        guard !isReady else { return }
        isReady = true
        readyFromPage = fromPage
        focus()
        if appearsAtOnce || Theme.reduceMotion {
            alphaValue = 1
        } else {
            Theme.animate(0.35) { self.animator().alphaValue = 1 }
        }
        let handler = onReady
        onReady = nil
        handler?()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    func focus() { window?.makeFirstResponder(webView) }

    /// 既定のブラウザになったかを画面へ伝える
    func setDefaultBrowser(_ isDefault: Bool) {
        webView.evaluateJavaScript("window.vamosDefault && window.vamosDefault(\(isDefault))")
    }

    /// 読んだ Arc の中身を、選ぶ画面に出す。名前はページ側で文字として入れる（HTML にしない）
    func showArcPreview(_ plan: ArcImportFlow.Plan, choice: ArcImportFlow.Choice, browser: Browser) {
        let result = plan.result
        let spaces: [[String: Any]] = result.spaces.indices.map { i in
            let space = result.spaces[i]
            let imported = browser.alreadyImported(space)
            let pinned = ArcImport.countTabs(space.pinned)
            let detail = space.profile.map { String(localized: "ピン留め \(pinned) 件・\(result.displayName($0))") }
                ?? String(localized: "ピン留め \(pinned) 件")
            return ["i": i, "name": space.name.isEmpty ? "Space" : space.name, "color": space.color,
                    "detail": imported ? String(localized: "取り込み済み") : detail, "imported": imported, "on": choice.spaces.contains(i)]
        }
        func option(_ key: String, _ title: String, _ detail: String, enabled: Bool, on: Bool) -> [String: Any] {
            ["key": key, "title": title, "detail": detail, "enabled": enabled, "on": on && enabled]
        }
        let options = [
            option("today", String(localized: "今日のタブ"), String(localized: "\(result.todayCount) 件"), enabled: result.todayCount > 0, on: choice.today),
            option("favorites", String(localized: "お気に入り"), String(localized: "\(result.favoriteCount) 件"), enabled: result.favoriteCount > 0, on: choice.favorites),
            option("history", String(localized: "履歴"), plan.hasHistory ? String(localized: "\(plan.historyCount) 件") : String(localized: "読めません"),
                   enabled: plan.hasHistory && plan.historyCount > 0, on: choice.history),
        ]
        let data: [String: Any] = ["spaces": spaces, "options": options]
        webView.callAsyncJavaScript("window.vamosArcPreview && window.vamosArcPreview(data)", arguments: ["data": data], in: nil, in: .page)
    }

    /// 読めなかった（`message` が nil ならキャンセル：何も言わずにボタンを戻す）
    func showArcError(_ message: String?) {
        webView.callAsyncJavaScript("window.vamosArcError && window.vamosArcError(message)", arguments: ["message": message ?? NSNull()], in: nil, in: .page)
    }

    /// 取り込み終わった：次の画面へ進める
    func showArcDone() {
        webView.callAsyncJavaScript("window.vamosArcDone && window.vamosArcDone()", arguments: [:], in: nil, in: .page)
    }

    /// 消えていく（終わったとき）
    func dismiss(completion: @escaping @MainActor () -> Void) {
        guard !Theme.reduceMotion else { removeFromSuperview(); completion(); return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                self?.removeFromSuperview()
                completion()
            }
        }
    }

    /// ページの中から外へは出さない（リンクは置いていないが、念のため）
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        navigationAction.navigationType == .other ? .allow : .cancel
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "color":
            let colors = (body["colors"] as? [String] ?? []).filter { $0.hasPrefix("#") && $0.count == 7 }
            if !colors.isEmpty { onColor?(colors) }
        case "importArc": onImportArc?()
        case "arcImport":
            let spaces = Set((body["spaces"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue })
            onArcImport?(ArcImportFlow.Choice(spaces: spaces, today: body["today"] as? Bool ?? false,
                                              favorites: body["favorites"] as? Bool ?? false, history: body["history"] as? Bool ?? false))
        case "makeDefault":
            DefaultBrowser.make { [weak self] isDefault in self?.setDefaultBrowser(isDefault) }
        case "finish": onFinish?()
        case "ready": ready(fromPage: true)
        default: break
        }
    }

    private static func jsString(_ s: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [s])
        let array = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
        return String(array.dropFirst().dropLast())
    }
}

/// 窓を掴んで動かす細い帯
@MainActor
private final class DragStrip: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

/// WKUserContentController は窓口を強く持つので、弱く持ち直して循環を切る
@MainActor
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?
    init(_ target: any WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

// MARK: - 画面（Roa の welcome.html・welcome.css・welcome.js を Vamos 向けに寄せたもの）

extension WelcomeView {
    /// 画面の文言。ページには言語を書かず、ここで `{{名前}}` を置き換える
    static var strings: [String: String] {
        [
            "lang": L10n.language,
            "back": String(localized: "戻る"),
            "next": String(localized: "次へ"),
            "intro.title": String(localized: "Let's go Vamos!!"),
            "intro.lead": String(localized: "最高のブラウジング体験を今ここから始めましょう。"),
            "intro.start": String(localized: "はじめる"),
            "color.title": String(localized: "好きな色を選んでください"),
            "color.lead": String(localized: "最初の Space の色になります。あとから Space を右クリックして変えられます。"),
            "arc.title": String(localized: "Arc から引っ越しますか？"),
            "arc.lead": String(localized: "Arc で使っていたものを、そのまま Vamos に持ってこられます"),
            "arc.item1": String(localized: "Space とその色"),
            "arc.item2": String(localized: "ピン留めとフォルダ"),
            "arc.item3": String(localized: "お気に入りとプロファイル"),
            "arc.import": String(localized: "Arc から取り込む…"),
            "arc.loading": String(localized: "Arc を読んでいます…"),
            "arc.imported": String(localized: "Arc から取り込みました"),
            "pick.title": String(localized: "何を取り込みますか？"),
            "pick.lead": String(localized: "選んだものだけを、今の Vamos に足します。あとからメニューの「Arc から取り込む…」でも取り込めます。"),
            "pick.spaces": String(localized: "Space（ピン留めとフォルダもいっしょに）"),
            "pick.all": String(localized: "すべて選ぶ"),
            "pick.none": String(localized: "すべて外す"),
            "pick.more": String(localized: "いっしょに取り込むもの"),
            "pick.import": String(localized: "取り込む"),
            "pick.note": String(localized: "ログインの状態は移せないので、各サイトにはログインし直してください。"),
            "browser.title": String(localized: "いつものブラウザにしますか？"),
            "browser.lead": String(localized: "ほかのアプリでリンクを開いたとき、Vamos で開くようにします。macOS が確かめの画面を出します。"),
            "browser.make": String(localized: "既定のブラウザにする"),
            "browser.done": String(localized: "Vamos が既定のブラウザです"),
            "tips.title": String(localized: "覚えておくのは、3 つだけ"),
            "tips.t": String(localized: "⌘T で、検索もタブもコマンドも、ひとつの場所から"),
            "tips.s": String(localized: "⌘S で、サイドバーを隠せます。隠したら、画面の左端にポインタを寄せると出てきます"),
            "tips.y": String(localized: "⌘Y で、履歴・ダウンロード・アーカイブをまとめたライブラリを開きます"),
            "done.title": String(localized: "準備ができました"),
            "done.lead": String(localized: "ようこそ、Vamos へ"),
            "done.start": String(localized: "Vamos をはじめる"),
        ]
    }

    /// 文言を入れたページ（HTML として逃がしてから入れる）
    static var localizedHTML: String {
        var page = html
        for (key, value) in strings {
            let escaped = value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            page = page.replacingOccurrences(of: "{{\(key)}}", with: escaped)
        }
        return page
    }

    static let html = #"""
<!doctype html>
<html lang="{{lang}}">
<head>
<meta charset="utf-8">
<style>
:root {
  color-scheme: dark;
  --c1: #5aa0f7; --c2: #a970f0; --c3: #f1709a; --c4: #f6ad6f; --bg: #8f88e8;
  --ease: cubic-bezier(0.2, 0.8, 0.2, 1);
  --spring: cubic-bezier(0.34, 1.56, 0.64, 1);
  --fade: 1.4s;
}
html, body { height: 100%; margin: 0; }
body {
  overflow: hidden; background: var(--bg); color: #fff; transition: background-color var(--fade) var(--ease);
  font: 15px/1.6 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Hiragino Sans", sans-serif;
  -webkit-font-smoothing: antialiased; -webkit-user-select: none; user-select: none; cursor: default;
}
button { font: inherit; cursor: default; }

/* ---- 背景：周りに漂う大きな色と、上下するラバ（近づくと溶け合う） ---- */
.mesh { position: fixed; inset: -25%; filter: blur(90px); }
.mesh i { position: absolute; width: 60%; height: 60%; border-radius: 50%; opacity: 0.75; transition: background-color var(--fade) var(--ease); }
.mesh i:nth-child(1) { background-color: var(--c1); left: 0; top: 0; animation: float1 26s ease-in-out infinite alternate; }
.mesh i:nth-child(2) { background-color: var(--c2); right: 0; top: 10%; animation: float2 31s ease-in-out infinite alternate; }
.mesh i:nth-child(3) { background-color: var(--c3); left: 20%; bottom: 0; animation: float1 35s ease-in-out infinite alternate-reverse; }
.mesh i:nth-child(4) { background-color: var(--c4); right: 5%; bottom: 5%; width: 45%; height: 45%; animation: float2 29s ease-in-out infinite alternate-reverse; }
@keyframes float1 { to { transform: translate(18%, 12%) scale(1.15); } }
@keyframes float2 { to { transform: translate(-16%, 18%) scale(0.9); } }
.goo-defs { position: absolute; width: 0; height: 0; }
.lava { position: fixed; inset: 0; filter: blur(22px) saturate(1.15); opacity: 0.85; }
.blobs { position: absolute; inset: 0; filter: url(#goo); }
.blobs i { position: absolute; bottom: -18vh; border-radius: 50%; transition: background-color var(--fade) var(--ease); animation: rise ease-in-out infinite alternate; }
.blobs i:nth-child(1) { left: 6%; width: 22vh; height: 22vh; background-color: var(--c1); animation-duration: 17s; }
.blobs i:nth-child(2) { left: 24%; width: 30vh; height: 30vh; background-color: var(--c2); animation-duration: 23s; animation-delay: -6s; }
.blobs i:nth-child(3) { left: 46%; width: 18vh; height: 18vh; background-color: var(--c3); animation-duration: 19s; animation-delay: -12s; }
.blobs i:nth-child(4) { left: 62%; width: 26vh; height: 26vh; background-color: var(--c1); animation-duration: 25s; animation-delay: -3s; }
.blobs i:nth-child(5) { left: 80%; width: 20vh; height: 20vh; background-color: var(--c2); animation-duration: 21s; animation-delay: -15s; }
.blobs i:nth-child(6) { left: 36%; width: 14vh; height: 14vh; background-color: var(--c4); animation-duration: 15s; animation-delay: -9s; }
.blobs i:nth-child(7) { left: 70%; width: 12vh; height: 12vh; background-color: var(--c4); animation-duration: 13s; animation-delay: -4s; }
.blobs::after { content: ""; position: absolute; left: -10%; right: -10%; bottom: -14vh; height: 22vh; border-radius: 50%; background: linear-gradient(90deg, var(--c4), var(--c3) 40%, var(--c2) 70%, var(--c1)); }
@keyframes rise {
  0% { transform: translate(0, 0) scale(1, 1); }
  45% { transform: translate(3vw, -62vh) scale(0.92, 1.08); }
  100% { transform: translate(-2vw, -108vh) scale(1.05, 0.95); }
}
.grain {
  position: fixed; inset: 0; pointer-events: none; opacity: 0.12; mix-blend-mode: overlay;
  background: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='180' height='180'%3E%3Cfilter id='n'%3E%3CfeTurbulence type='fractalNoise' baseFrequency='.85' numOctaves='2' stitchTiles='stitch'/%3E%3C/filter%3E%3Crect width='100%25' height='100%25' filter='url(%23n)'/%3E%3C/svg%3E");
}
body::after { content: ""; position: fixed; inset: 0; pointer-events: none; background: radial-gradient(ellipse 60% 55% at 50% 50%, rgba(20, 10, 50, 0.16), transparent 75%); }

/* ---- 画面 ---- */
.step { position: fixed; inset: 0; z-index: 1; display: flex; flex-direction: column; align-items: center; justify-content: center; padding: 40px 32px 80px; box-sizing: border-box; text-align: center; }
.step[hidden] { display: none; }
.step.enter > * { animation: appear 0.8s var(--ease) both; }
.step.enter > :nth-child(2) { animation-delay: 0.07s; }
.step.enter > :nth-child(3) { animation-delay: 0.14s; }
.step.enter > :nth-child(4) { animation-delay: 0.21s; }
.step.leave { animation: leave 0.3s var(--ease) both; }
@keyframes appear { from { opacity: 0; transform: translateY(14px); filter: blur(6px); } to { opacity: 1; transform: none; filter: none; } }
@keyframes leave { to { opacity: 0; transform: translateY(-10px); filter: blur(6px); } }
h1, h2 { margin: 0; font-weight: 700; letter-spacing: -0.01em; text-shadow: 0 2px 24px rgba(30, 10, 70, 0.25); word-break: auto-phrase; text-wrap: balance; }
h2 { font-size: 32px; line-height: 1.3; }
.lead { margin: 12px 0 0; max-width: 640px; color: rgba(255, 255, 255, 0.9); text-shadow: 0 1px 14px rgba(30, 10, 70, 0.25); font-size: 15px; word-break: auto-phrase; text-wrap: balance; }
.go {
  margin-top: 36px; height: 46px; padding: 0 30px; border: 0; border-radius: 23px;
  background: #fff; color: #17131f; font-weight: 600; font-size: 15px;
  box-shadow: 0 10px 30px rgba(0, 0, 0, 0.18); transition: transform 0.25s var(--spring), box-shadow 0.25s;
}
.go:hover { transform: translateY(-1px) scale(1.03); box-shadow: 0 14px 36px rgba(0, 0, 0, 0.24); }
.go:active { transform: scale(0.97); }
.ghost { height: 46px; padding: 0 22px; border: 0; border-radius: 23px; color: #fff; font-weight: 500; }
.glass {
  position: relative; isolation: isolate; color: #fff; text-shadow: 0 1px 2px rgba(30, 10, 70, 0.14);
  background: rgba(255, 255, 255, 0.14);
  -webkit-backdrop-filter: blur(16px) saturate(1.1); backdrop-filter: blur(16px) saturate(1.1);
  box-shadow: inset 0 0 0 1px rgba(255, 255, 255, 0.26), inset 0 1px 0 rgba(255, 255, 255, 0.18), 0 4px 16px rgba(20, 10, 50, 0.08);
  transition: background-color 0.25s ease, box-shadow 0.25s ease, transform 0.25s var(--ease);
}
.glass::before {
  content: ""; position: absolute; inset: 0; z-index: -1; border-radius: inherit; pointer-events: none; opacity: 0.07; mix-blend-mode: overlay;
  background: url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='120' height='120'%3E%3Cfilter id='n'%3E%3CfeTurbulence type='fractalNoise' baseFrequency='.9' numOctaves='2' stitchTiles='stitch'/%3E%3C/filter%3E%3Crect width='100%25' height='100%25' filter='url(%23n)'/%3E%3C/svg%3E");
}
button.glass:hover { background: rgba(255, 255, 255, 0.2); box-shadow: inset 0 0 0 1px rgba(255, 255, 255, 0.34), inset 0 1px 0 rgba(255, 255, 255, 0.22), 0 6px 18px rgba(20, 10, 50, 0.1); }
button.glass:active { transform: scale(0.97); background: rgba(255, 255, 255, 0.24); }
.go.glass { background: rgba(255, 255, 255, 0.2); }
.go.glass:hover { background: rgba(255, 255, 255, 0.26); }
.tip.glass { background: rgba(255, 255, 255, 0.1); }
.row { display: flex; align-items: center; gap: 10px; margin-top: 30px; }
.row .go { margin-top: 0; }
:focus-visible { outline: 2px solid #fff; outline-offset: 3px; }
/* 戻る：左上 */
.back { position: fixed; top: 20px; left: 18px; z-index: 2; height: 34px; padding: 0 16px; border: 0; border-radius: 17px; font-size: 13px; font-weight: 500; transition: opacity 0.4s; }
.dots { position: fixed; bottom: 28px; left: 50%; z-index: 2; transform: translateX(-50%); display: flex; gap: 7px; transition: opacity 0.4s; }
.dots i { width: 6px; height: 6px; border-radius: 3px; background: rgba(255, 255, 255, 0.35); transition: width 0.4s var(--spring), background 0.4s; }
.dots i.on { width: 20px; background: #fff; }
body[data-step="intro"] .back, body[data-step="done"] .back, body[data-step="intro"] .dots, body[data-step="done"] .dots { opacity: 0; pointer-events: none; }

/* ---- 幕開け：背景がにじみ出てから、言葉が現れる ---- */
.mesh, .lava { opacity: 0; transition: opacity 2.2s var(--ease), background-color var(--fade); }
body.opened .mesh { opacity: 1; }
body.opened .lava { opacity: 0.85; }
.headline { font-size: 44px; line-height: 1.25; max-width: 900px; }
section[data-step="intro"] > * { opacity: 0; }
section[data-step="intro"].enter > * { animation: none; }
body.opened section[data-step="intro"] > * { animation: appear 1.1s var(--ease) forwards; }
body.opened section[data-step="intro"] .headline { animation-delay: 0.6s; }
body.opened section[data-step="intro"] .lead { animation-delay: 1.1s; }
body.opened section[data-step="intro"] .go { animation-delay: 1.6s; }
/* 一度先へ進んだあと（戻ってきたとき）の最初の画面は、ほかの画面と同じようにすぐ現れる */
body.introduced section[data-step="intro"] > * { opacity: 1; animation: none; }
body.introduced section[data-step="intro"].enter > * { animation: appear 0.8s var(--ease) both; }
body.introduced section[data-step="intro"].enter > :nth-child(2) { animation-delay: 0.07s; }
body.introduced section[data-step="intro"].enter > :nth-child(3) { animation-delay: 0.14s; }
section[data-step="intro"] .lead { margin-top: 18px; font-size: 16px; max-width: 640px; }
.lead span { display: block; }

/* ---- 色：選ぶと、背景ごとその色に変わる ---- */
.swatches { display: flex; flex-wrap: wrap; justify-content: center; gap: 14px; margin-top: 32px; max-width: 520px; }
.swatch { width: 34px; height: 34px; padding: 0; border: 0; border-radius: 50%; background: var(--c); box-shadow: 0 0 0 1px rgba(255, 255, 255, 0.4) inset, 0 4px 12px rgba(0, 0, 0, 0.2); transition: transform 0.25s var(--spring), box-shadow 0.25s; }
.swatch:hover { transform: scale(1.12); }
.swatch[aria-checked="true"] { box-shadow: 0 0 0 3px rgba(0, 0, 0, 0.15), 0 0 0 5px #fff; transform: scale(1.06); }

/* ---- 引っ越しと既定のブラウザ：すりガラスの板に、何が起きるかを絵で見せる ---- */
.panel { display: flex; align-items: center; gap: 18px; margin-top: 30px; padding: 18px 22px; border-radius: 22px; text-align: left; background: rgba(255, 255, 255, 0.1); }
.panel .ico { flex: none; width: 54px; height: 54px; border-radius: 14px; display: grid; place-items: center; font-size: 26px; background: rgba(255, 255, 255, 0.16); box-shadow: inset 0 0 0 1px rgba(255, 255, 255, 0.24); }
.panel ul { margin: 0; padding: 0; list-style: none; font-size: 13.5px; line-height: 1.7; color: rgba(255, 255, 255, 0.92); }
.panel li::before { content: "✓"; margin-right: 8px; font-weight: 700; }
.state { display: none; margin-top: 18px; height: 22px; font-size: 13.5px; font-weight: 600; }
.state.on { display: block; }

/* ---- 何を取り込むか選ぶ ---- */
.pick { margin-top: 26px; width: min(560px, 88vw); padding: 16px 18px; border-radius: 22px; text-align: left; background: rgba(255, 255, 255, 0.1); }
.pick-head { display: flex; justify-content: space-between; align-items: baseline; margin: 2px 2px 8px; font-size: 12px; font-weight: 600; letter-spacing: 0.02em; color: rgba(255, 255, 255, 0.8); }
.pick-head + .spaces-list + .pick-head { margin-top: 14px; }
.spaces-list { display: flex; flex-direction: column; gap: 4px; max-height: 30vh; overflow-y: auto; }
.options-list { display: flex; flex-wrap: wrap; gap: 8px; }
.item { display: flex; align-items: center; gap: 10px; padding: 7px 10px; border-radius: 12px; font-size: 14px; background: rgba(255, 255, 255, 0.06); }
.item:hover { background: rgba(255, 255, 255, 0.12); }
.item.off { opacity: 0.5; }
.item input { width: 16px; height: 16px; margin: 0; accent-color: #fff; }
.item .dot { flex: none; width: 12px; height: 12px; border-radius: 50%; box-shadow: 0 0 0 1px rgba(255, 255, 255, 0.5) inset; }
.item .name { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.item small { color: rgba(255, 255, 255, 0.72); font-size: 12px; white-space: nowrap; }
.options-list .item { flex: 1 1 140px; }
.link { border: 0; padding: 0; background: none; color: #fff; font-size: 12px; font-weight: 600; text-decoration: underline; text-underline-offset: 3px; }
.note { margin: 14px 0 0; font-size: 12px; color: rgba(255, 255, 255, 0.75); }
.go:disabled { opacity: 0.5; transform: none; }
.import:disabled { opacity: 0.7; }
.arc-state { font-weight: 500; }

/* ---- 使い方：すりガラスの 3 枚 ---- */
.tips { display: flex; gap: 14px; margin-top: 32px; }
.tip {
  width: 190px; display: flex; flex-direction: column; align-items: center; gap: 14px; padding: 22px 16px 20px; box-sizing: border-box;
  font-size: 13.5px; border-radius: 22px; line-height: 1.55; word-break: auto-phrase; text-wrap: balance;
}
.tip kbd { min-width: 30px; padding: 7px 10px; border-radius: 8px; font: 600 14px/1 -apple-system, sans-serif; color: #17131f; background: #fff; box-shadow: 0 2px 0 rgba(0, 0, 0, 0.15); }

/* ---- 準備完了 ---- */
section[data-step="done"] h2 { font-size: 40px; }
@media (max-width: 760px) { .tips { flex-direction: column; } .headline { font-size: 34px; } }
@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after { animation-duration: 0.01ms !important; animation-delay: 0ms !important; animation-iteration-count: 1 !important; transition: none !important; }
}
</style>
</head>
<body data-step="intro">
  <div class="mesh" aria-hidden="true"><i></i><i></i><i></i><i></i></div>
  <svg class="goo-defs" aria-hidden="true">
    <filter id="goo"><feGaussianBlur in="SourceGraphic" stdDeviation="22"/><feColorMatrix values="1 0 0 0 0  0 1 0 0 0  0 0 1 0 0  0 0 0 24 -10"/></filter></svg>
  <div class="lava" aria-hidden="true"><div class="blobs"><i></i><i></i><i></i><i></i><i></i><i></i><i></i></div></div>
  <div class="grain" aria-hidden="true"></div>

  <button class="back glass" type="button"><span aria-hidden="true">←</span> {{back}}</button>

  <section class="step" data-step="intro">
    <h1 class="headline">{{intro.title}}</h1>
    <p class="lead">{{intro.lead}}</p>
    <button class="go" type="button" data-next>{{intro.start}}</button>
  </section>

  <section class="step" data-step="color" hidden>
    <h2>{{color.title}}</h2>
    <p class="lead">{{color.lead}}</p>
    <div class="swatches" role="radiogroup"></div>
    <button class="go glass" type="button" data-next>{{next}}</button>
  </section>

  <section class="step" data-step="arc" hidden>
    <h2>{{arc.title}}</h2>
    <p class="lead">{{arc.lead}}</p>
    <div class="panel glass">
      <div class="ico" aria-hidden="true">📦</div>
      <ul><li>{{arc.item1}}</li><li>{{arc.item2}}</li><li>{{arc.item3}}</li></ul>
    </div>
    <div class="row">
      <button class="ghost glass import" type="button" data-label="{{arc.import}}" data-loading="{{arc.loading}}" data-done="{{arc.imported}}">{{arc.import}}</button>
      <button class="go glass" type="button" data-next>{{next}}</button>
    </div>
    <div class="state arc-state" role="status"></div>
  </section>

  <section class="step" data-step="arcpick" hidden>
    <h2>{{pick.title}}</h2>
    <p class="lead">{{pick.lead}}</p>
    <div class="pick glass">
      <div class="pick-head"><span>{{pick.spaces}}</span>
        <button class="link pick-all" type="button" data-all="{{pick.all}}" data-none="{{pick.none}}">{{pick.none}}</button></div>
      <div class="spaces-list" role="group"></div>
      <div class="pick-head"><span>{{pick.more}}</span></div>
      <div class="options-list" role="group"></div>
    </div>
    <div class="row">
      <button class="go do-import" type="button">{{pick.import}}</button>
    </div>
    <p class="note">{{pick.note}}</p>
  </section>


  <section class="step" data-step="browser" hidden>
    <h2>{{browser.title}}</h2>
    <p class="lead">{{browser.lead}}</p>
    <div class="row">
      <button class="ghost glass make-default" type="button">{{browser.make}}</button>
      <button class="go glass" type="button" data-next>{{next}}</button>
    </div>
    <div class="state">✓ {{browser.done}}</div>
  </section>

  <section class="step" data-step="tips" hidden>
    <h2>{{tips.title}}</h2>
    <div class="tips">
      <div class="tip glass"><kbd>⌘T</kbd><span>{{tips.t}}</span></div>
      <div class="tip glass"><kbd>⌘S</kbd><span>{{tips.s}}</span></div>
      <div class="tip glass"><kbd>⌘Y</kbd><span>{{tips.y}}</span></div>
    </div>
    <button class="go glass" type="button" data-next>{{next}}</button>
  </section>

  <section class="step" data-step="done" hidden>
    <h2>{{done.title}}</h2>
    <p class="lead">{{done.lead}}</p>
    <button class="go" type="button" data-finish>{{done.start}}</button>
  </section>

  <nav class="dots" aria-hidden="true"></nav>
<script>
(() => {
  const $ = (s) => document.querySelector(s);
  const $$ = (s) => [...document.querySelectorAll(s)];
  const post = (m) => window.webkit?.messageHandlers?.vamos?.postMessage(m);
  const boot = window.VAMOS || { color: '', isDefault: false };
  const STEPS = ['intro', 'color', 'arc', 'arcpick', 'browser', 'tips', 'done'];
  // 選ぶ画面は Arc の画面の続き（点は増やさない。「次へ」では通らない）
  const SUB = { arcpick: 'arc' };
  const DOTS = STEPS.filter((s) => s !== 'intro' && s !== 'done' && !SUB[s]);
  const at = (name) => STEPS.indexOf(name);

  // ---- 色（HSL と #RRGGBB の行き来） ----
  const hexToHsl = (hex) => {
    const n = parseInt(hex.slice(1), 16);
    const r = (n >> 16 & 255) / 255, g = (n >> 8 & 255) / 255, b = (n & 255) / 255;
    const max = Math.max(r, g, b), min = Math.min(r, g, b), l = (max + min) / 2;
    if (max === min) return { h: 0, s: 0, l };
    const d = max - min, s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
    let h = max === r ? (g - b) / d + (g < b ? 6 : 0) : max === g ? (b - r) / d + 2 : (r - g) / d + 4;
    return { h: h * 60, s, l };
  };
  const hslToHex = ({ h, s, l }) => {
    s = Math.min(1, Math.max(0, s)); l = Math.min(1, Math.max(0, l));
    const k = (n) => (n + ((h % 360) + 360) % 360 / 30) % 12, a = s * Math.min(l, 1 - l);
    const f = (n) => Math.round(255 * (l - a * Math.max(-1, Math.min(k(n) - 3, Math.min(9 - k(n), 1)))));
    return '#' + [f(0), f(8), f(4)].map((x) => x.toString(16).padStart(2, '0')).join('');
  };
  // いちばん左は Vamos の色（水色・ラベンダー・ピンク・桃色）
  const MIX = ['#5aa0f7', '#a970f0', '#f1709a', '#f6ad6f'];
  const SWATCHES = ['mix', '#e8664a', '#e3a43a', '#7fa34a', '#2f9f94', '#3f8ee0', '#5a5fd0', '#c45bb8', '#e0608f', '#3d4450'];
  const lighter = (c) => { const { h, s, l } = hexToHsl(c); return hslToHex({ h: h + 8, s: s * 0.85, l: Math.min(0.86, l + 0.2) }); };
  function paint(c) {
    const set = (k, v) => document.documentElement.style.setProperty(k, v);
    if (!c || c === 'mix') { MIX.forEach((x, i) => set(`--c${i + 1}`, x)); set('--bg', '#8f88e8'); return; }
    const { h, s, l } = hexToHsl(c);
    const sat = Math.min(0.85, Math.max(0.4, s));
    set('--c1', hslToHex({ h, s: sat, l: Math.max(0.58, l) }));
    set('--c2', hslToHex({ h: h + 30, s: sat, l: 0.7 }));
    set('--c3', hslToHex({ h: h - 30, s: sat, l: 0.64 }));
    set('--c4', hslToHex({ h: h + 65, s: sat * 0.9, l: 0.74 }));
    set('--bg', hslToHex({ h, s: sat * 0.55, l: 0.52 }));
  }
  paint(null);

  // ---- 画面の切り替え ----
  let step = 0;
  $('.dots').innerHTML = DOTS.map(() => '<i></i>').join('');
  // 切り替えは最後の操作だけを生かす。古い予約は番号が変わっていたら何もしない（連打しても画面が消えない）
  let turn = 0;
  let pending = null;
  function show(i) {
    i = Math.max(0, Math.min(STEPS.length - 1, i));
    const target = $(`.step[data-step="${STEPS[i]}"]`);
    const mine = ++turn;
    clearTimeout(pending);
    if (i > 0) document.body.classList.add('introduced');
    step = i;
    document.body.dataset.step = STEPS[i];
    const dot = DOTS.indexOf(SUB[STEPS[i]] || STEPS[i]);
    $$('.dots i').forEach((d, k) => d.classList.toggle('on', k === dot));
    // 見えているほかの画面を薄れさせる。薄れているあいだは押せない
    const visible = $$('.step').filter((s) => !s.hidden && s !== target);
    visible.forEach((s) => { s.classList.remove('enter'); s.classList.add('leave'); s.inert = true; });
    const enter = () => {
      if (mine !== turn) return;
      // target 以外はすべて隠し、target だけを出す（途中の状態を残さない）
      $$('.step').forEach((s) => {
        if (s === target) return;
        s.hidden = true;
        s.classList.remove('enter', 'leave');
      });
      target.classList.remove('leave', 'enter');
      target.inert = false;
      target.hidden = false;
      void target.offsetWidth;
      target.classList.add('enter');
    };
    if (visible.length) pending = setTimeout(enter, 260); else enter();
  }
  function next() {
    if (STEPS[step] === 'color' && chosen) post({ type: 'color', colors: chosen === 'mix' ? MIX.slice(0, 3) : [chosen, lighter(chosen)] });
    if (STEPS[step] === 'arc' || SUB[STEPS[step]]) return show(at('browser'));
    if (step < STEPS.length - 1) show(step + 1);
  }
  $$('[data-next]').forEach((b) => b.addEventListener('click', next));
  $('.back').addEventListener('click', () => {
    if (SUB[STEPS[step]]) return show(at(SUB[STEPS[step]]));
    if (STEPS[step] === 'browser') return show(at('arc'));
    if (step > 0) show(step - 1);
  });
  $('[data-finish]').addEventListener('click', () => post({ type: 'finish' }));
  document.addEventListener('keydown', (e) => {
    if (e.key !== 'Enter' || e.isComposing || e.target.closest('button')) return;
    e.preventDefault();
    if (STEPS[step] === 'done') post({ type: 'finish' });
    else if (STEPS[step] === 'arcpick') $('.do-import').click();
    else next();
  });

  // ---- 色：選び直したときだけ Space の色を変える（案内をもう一度見ただけで、今の色を変えない） ----
  let chosen = null;
  $('.swatches').innerHTML = SWATCHES.map((c) => `<button class="swatch" type="button" role="radio" data-c="${c}" style="--c:${c === 'mix' ? `linear-gradient(135deg, ${MIX.join(', ')})` : c}"></button>`).join('');
  function choose(c, user) {
    if (user) { chosen = c; paint(c); }
    $$('.swatch').forEach((b) => b.setAttribute('aria-checked', String(b.dataset.c === c)));
  }
  choose(SWATCHES.includes((boot.color || '').toLowerCase()) ? boot.color.toLowerCase() : (boot.color === MIX[0] ? 'mix' : null), false);
  $('.swatches').addEventListener('click', (e) => { const b = e.target.closest('.swatch'); if (b) choose(b.dataset.c, true); });

  // ---- 引っ越しと既定のブラウザ ----
  const importButton = $('.import');
  const arcState = $('.arc-state');
  importButton.addEventListener('click', () => {
    importButton.disabled = true;
    importButton.textContent = importButton.dataset.loading;
    arcState.classList.remove('on');
    post({ type: 'importArc' });
  });
  const resetImport = () => { importButton.disabled = false; importButton.textContent = importButton.dataset.label; };
  window.vamosArcError = (message) => {
    resetImport();
    arcState.textContent = message || '';
    arcState.classList.toggle('on', !!message);
  };
  // 選ぶ画面を作る。名前は textContent で入れる（Arc の Space の名前を HTML として読まない）
  const row = (checked, disabled, parts) => {
    const label = document.createElement('label');
    label.className = 'item' + (disabled ? ' off' : '');
    const box = Object.assign(document.createElement('input'), { type: 'checkbox', checked, disabled });
    label.append(box, ...parts);
    return { label, box };
  };
  const text = (cls, t) => Object.assign(document.createElement(cls === 'small' ? 'small' : 'span'), { className: cls === 'small' ? '' : cls, textContent: t });
  let spaceBoxes = [], optionBoxes = {};
  const updatePick = () => {
    const any = spaceBoxes.some(([, b]) => b.checked) || Object.values(optionBoxes).some((b) => b.checked && b.dataset.key !== 'today');
    $('.do-import').disabled = !any;
    const all = $('.pick-all');
    const enabled = spaceBoxes.filter(([, b]) => !b.disabled);
    all.hidden = enabled.length === 0;
    all.textContent = enabled.every(([, b]) => b.checked) ? all.dataset.none : all.dataset.all;
  };
  window.vamosArcPreview = (data) => {
    resetImport();
    const list = $('.spaces-list');
    list.replaceChildren();
    spaceBoxes = data.spaces.map((s) => {
      const dot = document.createElement('i');
      dot.className = 'dot';
      dot.style.background = /^#[0-9a-f]{6}$/i.test(s.color) ? s.color : '#c9c9cc';
      const { label, box } = row(s.on, s.imported, [dot, text('name', s.name), text('small', s.detail)]);
      box.addEventListener('change', updatePick);
      list.append(label);
      return [s.i, box];
    });
    const options = $('.options-list');
    options.replaceChildren();
    optionBoxes = {};
    for (const o of data.options) {
      const { label, box } = row(o.on, !o.enabled, [text('name', o.title), text('small', o.detail)]);
      box.dataset.key = o.key;
      box.addEventListener('change', updatePick);
      optionBoxes[o.key] = box;
      options.append(label);
    }
    updatePick();
    show(at('arcpick'));
  };
  $('.pick-all').addEventListener('click', () => {
    const enabled = spaceBoxes.filter(([, b]) => !b.disabled);
    const on = !enabled.every(([, b]) => b.checked);
    enabled.forEach(([, b]) => { b.checked = on; });
    updatePick();
  });
  $('.do-import').addEventListener('click', () => {
    if ($('.do-import').disabled) return;
    $('.do-import').disabled = true;
    post({ type: 'arcImport', spaces: spaceBoxes.filter(([, b]) => b.checked && !b.disabled).map(([i]) => i),
           today: !!optionBoxes.today?.checked, favorites: !!optionBoxes.favorites?.checked, history: !!optionBoxes.history?.checked });
  });
  // 取り込んだら次の画面へ（結果は案内のあとのサイドバーで見られる）。Arc の画面に戻ったときは済んだ印を出す
  window.vamosArcDone = () => {
    arcState.textContent = '✓ ' + importButton.dataset.done;
    arcState.classList.add('on');
    show(at('browser'));
  };
  window.vamosDefault = (on) => {
    $('.state').classList.toggle('on', on);
    $('.make-default').hidden = on;
  };
  window.vamosDefault(!!boot.isDefault);
  $('.make-default').addEventListener('click', () => post({ type: 'makeDefault' }));

  // 幕開け。説明は 1 文ずつ行を分ける（文の途中で折り返さないように）
  for (const lead of $$('.lead')) {
    const parts = lead.textContent.split(/(?<=[。．.!！?？])\s*/).filter(Boolean);
    lead.replaceChildren(...parts.map((t) => Object.assign(document.createElement('span'), { textContent: t })));
  }
  // 一つ目の画面を描き終えたら知らせる（窓はそれまで出さない）。背景がにじみ出るのはそのあと
  requestAnimationFrame(() => requestAnimationFrame(() => {
    post({ type: 'ready' });
    setTimeout(() => document.body.classList.add('opened'), 150);
  }));
})();
</script>
</body>
</html>
"""#
}
