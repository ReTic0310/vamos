import AppKit
import SwiftUI
import Translation

/// 翻訳の言語のデータを入れる（9.14）。公開 API で取り込みを頼めるのは SwiftUI の `translationTask` から得たセッションだけなので、
/// 1pt の見えない SwiftUI のビューをウィンドウに一時的に置き、`prepareTranslation()` で macOS の取り込みの確認を出す。
/// 入れるかどうかは macOS の画面で利用者が決める。うまくいかなければ false（設定の場所を案内する）
@MainActor
enum TranslationDownload {
    /// `translationTask` が始まるのを待つ上限。ウィンドウを閉じた・隠れたなどで始まらなければ、取り込みをあきらめる
    /// （始まったあとは、macOS の確認に利用者が答えるのを待つので、上限を置かない）
    static let startTimeout: Duration = .seconds(10)

    static func prepare(source: Locale.Language, target: Locale.Language, in window: NSWindow,
                        startTimeout: Duration = startTimeout) async -> Bool {
        guard let content = window.contentView else { return false }
        return await withCheckedContinuation { continuation in
            let gate = Gate(continuation)
            let view = NSHostingView(rootView: Helper(configuration: .init(source: source, target: target), gate: gate))
            view.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            view.alphaValue = 0
            gate.onFinish = { [weak view] in view?.removeFromSuperview() }
            content.addSubview(view)
            gate.armStartTimeout(startTimeout)
        }
    }

    /// 待っている呼び出しを、ちょうど 1 回だけ返す。`translationTask` が始まらないまま時間が過ぎた・ビューが消えたときも返す
    @MainActor
    final class Gate {
        private var continuation: CheckedContinuation<Bool, Never>?
        private(set) var started = false
        /// 返したあとの片付け（ビューを外す）
        var onFinish: (() -> Void)?

        init(_ continuation: CheckedContinuation<Bool, Never>) {
            self.continuation = continuation
        }

        var isFinished: Bool { continuation == nil }

        /// `translationTask` が始まった（ここからは利用者の答えを待つ）
        func markStarted() {
            started = true
        }

        /// 2 回目からは何もしない
        func finish(_ ok: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(returning: ok)
            onFinish?()
            onFinish = nil
        }

        /// `timeout` のうちに始まらなければ false で返す。待つあいだはこちらが持つ（ビューが先に消えても、必ず返す）
        func armStartTimeout(_ timeout: Duration) {
            Task { @MainActor in
                try? await Task.sleep(for: timeout)
                if !started { finish(false) }
            }
        }
    }

    private struct Helper: View {
        let configuration: TranslationSession.Configuration
        let gate: Gate

        var body: some View {
            Color.clear
                .translationTask(configuration) { session in
                    gate.markStarted()
                    gate.finish(await Self.prepare(PageTranslator.SessionBox(session)))
                }
                // ウィンドウを閉じるなどでビューが消えたら、待っている呼び出しを返す
                .onDisappear { gate.finish(false) }
        }

        /// セッションは Sendable でないので箱に入れて渡す（このセッションを使うのはここだけ）
        nonisolated private static func prepare(_ box: PageTranslator.SessionBox) async -> Bool {
            do {
                try await box.session.prepareTranslation()
                return true
            } catch {
                return false
            }
        }
    }
}
