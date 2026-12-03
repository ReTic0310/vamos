import AppKit
import NaturalLanguage
import Translation
import WebKit
import os

/// 翻訳（F-21、9.14）。ページの文を端末内で日本語に訳し、もう一度選ぶと原文に戻す。
/// 使うのは公開の Translation・NaturalLanguage だけ。訳せないとき（言語が未導入、対応外、フレームワークの失敗）は
/// 案内を出して何もしない。ほかの動作には影響しない
@MainActor
final class PageTranslator: NSObject, WKScriptMessageHandler {
    /// 訳している最中のタブ（ページが変わったら外す）
    private struct Job {
        var session: SessionBox
        var source: Locale.Language
        /// 訳している途中に増えた文があれば、終わってからもう一度集める
        var running = false
        var again = false
    }

    /// 訳す先は、画面の言語（日本語か英語）
    static var target: Locale.Language { Locale.Language(identifier: L10n.language) }
    private var jobs: [UUID: Job] = [:]
    var webViewForTab: ((UUID) -> WKWebView?)?
    var promptHost: ((UUID) -> TabView?)?
    /// 短い知らせ（翻訳を始めた、日本語のページ など）
    var onNotice: ((String) -> Void)?
    /// 訳しているかが変わった（メニューの名前を合わせる）
    var onChange: ((UUID) -> Void)?
    private let logger = Logger(subsystem: "Vamos", category: "Translation")

    func isTranslated(_ tabID: UUID) -> Bool { jobs[tabID] != nil }

    /// ページが宣言した言語（`<html lang>`）。日本語以外なら URL バーに翻訳のボタンを出す
    private var declared: [UUID: String] = [:]
    /// 一番上の枠でページが変わるたびに増える番号（読み終わりの問い合わせの答えが、次のページに移ったあとや、
    /// タブを閉じたあとに届いても、古いページの言語を覚えない）
    private var pageSerial: [UUID: Int] = [:]

    /// 翻訳を勧める（日本語以外と宣言したページ。訳している間は「原文に戻す」として出す）
    func suggests(_ tabID: UUID) -> Bool {
        if jobs[tabID] != nil { return true }
        guard let lang = declared[tabID]?.lowercased(), !lang.isEmpty else { return false }
        return !lang.hasPrefix(L10n.language)
    }

    /// 読み込みが終わったら、宣言した言語を読む（隔離した世界で読むだけ。判定そのものは訳すときに NLLanguageRecognizer で行う）
    func pageFinished(_ tabID: UUID, webView: WKWebView) {
        let serial = pageSerial[tabID, default: 0]
        webView.evaluateJavaScript("document.documentElement.lang || ''", in: nil, in: .defaultClient) { [weak self, weak webView] result in
            guard let self, let webView, self.webViewForTab?(tabID) === webView, self.pageSerial[tabID, default: 0] == serial else { return }
            let lang = (try? result.get()) as? String ?? ""
            if self.declared[tabID] != lang {
                self.declared[tabID] = lang
                self.onChange?(tabID)
            }
        }
    }

    /// 訳す・原文に戻す
    func toggle(_ tabID: UUID) async {
        guard let webView = webViewForTab?(tabID) else { return }
        let activeInPage = (try? await call(webView, "return !!(window.__vamosTranslate && window.__vamosTranslate.isActive())") as? Bool) == true
        if jobs[tabID] != nil || activeInPage {
            jobs[tabID] = nil
            _ = try? await call(webView, "window.__vamosTranslate && window.__vamosTranslate.restore(); return true")
            onChange?(tabID)
            onNotice?(String(localized: "原文に戻しました"))
            return
        }
        do {
            _ = try await call(webView, TranslationScript.install)
            let sample = try await call(webView, "return window.__vamosTranslate.sample()") as? String ?? ""
            guard let detected = Self.detect(sample) else {
                onNotice?(String(localized: "ページの言語を判定できませんでした"))
                return
            }
            guard !detected.rawValue.hasPrefix(L10n.language) else {
                onNotice?(String(localized: "このページは日本語です"))
                return
            }
            let source = Locale.Language(identifier: detected.rawValue)
            let name = Self.languageName(source)
            switch await LanguageAvailability().status(from: source, to: Self.target) {
            case .unsupported:
                onNotice?(String(localized: "\(name)からの翻訳には対応していません"))
                return
            case .supported:
                // 端末にまだない。入れてよいか聞き、macOS の取り込みの確認を出す
                guard await offerDownload(tabID, source: source, name: name),
                      await LanguageAvailability().status(from: source, to: Self.target) == .installed else { return }
            case .installed:
                break
            @unknown default:
                break
            }
            jobs[tabID] = Job(session: SessionBox(TranslationSession(installedSource: source, target: Self.target)), source: source)
            _ = try await call(webView, "window.__vamosTranslate.start(); return true")
            onChange?(tabID)
            onNotice?(String(localized: "\(name)から日本語に翻訳しています"))
            await run(tabID)
        } catch {
            fail(tabID, error)
        }
    }

    /// 集めて訳して書き戻す。途中で増えた文があれば、なくなるまで繰り返す
    private func run(_ tabID: UUID) async {
        guard var job = jobs[tabID] else { return }
        if job.running { jobs[tabID]?.again = true; return }
        job.running = true
        job.again = false
        jobs[tabID] = job
        defer { if jobs[tabID] != nil { jobs[tabID]?.running = false } }
        while jobs[tabID] != nil, let webView = webViewForTab?(tabID) {
            do {
                let raw = try await call(webView, "return window.__vamosTranslate ? window.__vamosTranslate.collect(limit) : []", ["limit": TranslationScript.batchLimit])
                let items = Self.items(raw)
                if items.isEmpty {
                    guard jobs[tabID]?.again == true else { return }
                    jobs[tabID]?.again = false
                    continue
                }
                guard let session = jobs[tabID]?.session else { return }
                let pairs: [[Any]] = try await Self.translate(items, with: session).map { [$0.index, $0.text] }
                // 訳している間に原文へ戻されたら書き戻さない
                guard jobs[tabID] != nil else { return }
                _ = try await call(webView, "window.__vamosTranslate && window.__vamosTranslate.apply(pairs); return true", ["pairs": pairs])
            } catch {
                fail(tabID, error)
                return
            }
        }
    }

    private func fail(_ tabID: UUID, _ error: Error) {
        let wasRunning = jobs.removeValue(forKey: tabID) != nil
        if let webView = webViewForTab?(tabID) {
            webView.evaluateJavaScript("window.__vamosTranslate && window.__vamosTranslate.restore()", in: nil, in: TranslationScript.world) { _ in }
        }
        if wasRunning { onChange?(tabID) }
        if TranslationError.notInstalled ~= error {
            Task { await explainNotInstalled(tabID, name: nil) }
            return
        }
        logger.error("翻訳できない：\(String(describing: error), privacy: .private)")
        onNotice?(String(localized: "翻訳できませんでした"))
    }

    /// 言語のデータを入れるか聞く。入れたら true
    private func offerDownload(_ tabID: UUID, source: Locale.Language, name: String) async -> Bool {
        guard let view = promptHost?(tabID), let window = view.window else {
            onNotice?(String(localized: "翻訳の言語が入っていません"))
            return false
        }
        let answer = await view.ask(.init(
            origin: "Vamos",
            message: String(localized: "\(name)から日本語への翻訳のデータが、この Mac にまだありません。\n入れると、以後はページの文を外へ送らず、この Mac の中だけで翻訳します。"),
            buttons: [String(localized: "やめる"), String(localized: "入れる")],
            cancelIndex: 0,
            keepsAcrossNavigation: true
        ))
        guard answer.button == 1 else { return false }
        if await TranslationDownload.prepare(source: source, target: Self.target, in: window) { return true }
        await explainNotInstalled(tabID, name: name)
        return false
    }

    /// 言語の訳のデータが端末にない。入れる場所を示す（端末内だけで訳すので、ここで勝手に取りには行かない）
    private func explainNotInstalled(_ tabID: UUID, name: String?) async {
        guard let view = promptHost?(tabID) else {
            onNotice?(String(localized: "翻訳の言語が入っていません"))
            return
        }
        let language = name.map { String(localized: "\($0)と日本語") } ?? String(localized: "この言語")
        let answer = await view.ask(.init(
            origin: "Vamos",
            message: String(localized: "\(language)の翻訳のデータが、この Mac に入っていません。\n「システム設定」の「一般 → 言語と地域 → 翻訳言語」で入れると、端末の中だけで翻訳できます。"),
            buttons: [String(localized: "閉じる"), String(localized: "設定を開く")],
            cancelIndex: 0,
            keepsAcrossNavigation: true
        ))
        if answer.button == 1, let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: ページの変化

    /// 一番上の枠で別のページになった（隔離した世界の状態も消えている）
    func pageChanged(_ tabID: UUID) {
        pageSerial[tabID, default: 0] &+= 1
        let hadHint = declared.removeValue(forKey: tabID) != nil
        guard jobs.removeValue(forKey: tabID) != nil || hadHint else { return }
        onChange?(tabID)
    }

    func tabClosed(_ tabID: UUID) {
        jobs[tabID] = nil
        declared[tabID] = nil
        pageSerial[tabID] = nil
    }

    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard message.frameInfo.isMainFrame, let tabID = (message.webView as? VamosWebView)?.tabID else { return }
            switch message.body as? String {
            case "more":
                guard jobs[tabID] != nil else { return }
                Task { await run(tabID) }
            case "restored":
                // キャッシュから訳したまま戻ったページ。訳を続けられないので原文に戻す（もう一度選べば訳し直す）
                if jobs[tabID] == nil {
                    message.webView?.evaluateJavaScript("window.__vamosTranslate && window.__vamosTranslate.restore()", in: nil, in: TranslationScript.world) { _ in }
                }
            default:
                break
            }
        }
    }

    // MARK: 部品

    /// TranslationSession は Sendable でない。1 つのタブで同時に訳すのは 1 回だけ（`Job.running`）なので、箱に入れて渡す
    final class SessionBox: @unchecked Sendable {
        let session: TranslationSession
        init(_ session: TranslationSession) { self.session = session }
    }

    nonisolated private static func translate(_ items: [(index: Int, text: String)], with box: SessionBox) async throws -> [(index: Int, text: String)] {
        let requests = items.map { TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.index)) }
        return try await box.session.translations(from: requests).compactMap { response in
            response.clientIdentifier.flatMap(Int.init).map { ($0, response.targetText) }
        }
    }

    private func call(_ webView: WKWebView, _ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: TranslationScript.world)
    }

    /// 本文の先頭から言語を判定する。字が少なすぎるときは判定しない
    nonisolated static func detect(_ sample: String) -> NLLanguage? {
        let text = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 3 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage, language != .undetermined else { return nil }
        return language
    }

    nonisolated static func languageName(_ language: Locale.Language) -> String {
        L10n.locale.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }

    /// ページから受け取った [[番号, 文], …]
    nonisolated static func items(_ raw: Any?) -> [(index: Int, text: String)] {
        (raw as? [Any] ?? []).compactMap { item in
            guard let pair = item as? [Any], pair.count == 2, let text = pair[1] as? String, !text.isEmpty else { return nil }
            let index = (pair[0] as? Int) ?? (pair[0] as? NSNumber)?.intValue
            return index.map { ($0, text) }
        }
    }
}
