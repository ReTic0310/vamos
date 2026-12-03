import AppKit
import SwiftUI
import Translation

/// 翻訳の言語のデータを入れる（9.14）。公開 API で取り込みを頼めるのは SwiftUI の `translationTask` から得たセッションだけなので、
/// 1pt の見えない SwiftUI のビューをウィンドウに一時的に置き、`prepareTranslation()` で macOS の取り込みの確認を出す。
/// 入れるかどうかは macOS の画面で利用者が決める。うまくいかなければ false（設定の場所を案内する）
@MainActor
enum TranslationDownload {
    static func prepare(source: Locale.Language, target: Locale.Language, in window: NSWindow) async -> Bool {
        guard let content = window.contentView else { return false }
        return await withCheckedContinuation { continuation in
            var host: NSView?
            var resumed = false
            let finish: @MainActor (Bool) -> Void = { ok in
                guard !resumed else { return }
                resumed = true
                host?.removeFromSuperview()
                continuation.resume(returning: ok)
            }
            let view = NSHostingView(rootView: Helper(configuration: .init(source: source, target: target), finish: finish))
            view.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            view.alphaValue = 0
            host = view
            content.addSubview(view)
        }
    }

    private struct Helper: View {
        let configuration: TranslationSession.Configuration
        let finish: @MainActor (Bool) -> Void

        var body: some View {
            Color.clear.translationTask(configuration) { session in
                finish(await Self.prepare(PageTranslator.SessionBox(session)))
            }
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
