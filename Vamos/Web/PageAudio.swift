import AppKit
import ObjectiveC
import WebKit

/// タブの音（鳴っているか・消してあるか）。Arc と同じく、鳴っているタブに印を出し、押すとそのタブの音だけを消す。
///
/// WebKit の公開 API には「音が鳴っているか」とページの消音がない（`requestMediaPlaybackState` は再生中かどうかだけで、
/// 無音の自動再生も「再生中」になる。`pauseAllMediaPlayback` は止めるだけ）。そこで Safari が使う非公開の
/// `_isPlayingAudio`・`_mediaMutedState`・`_setPageMuted:` を使う。
/// macOS の更新で無くなったり形が変わったりしても落ちないよう、名前と型（Objective-C の型の符号）を起動時に照合し、
/// 合わなければ `isAvailable` を偽にして、印もボタンも出さない（ほかの動作には影響しない）。
@MainActor
enum PageAudio {
    enum State: Equatable, Sendable {
        case silent, playing, muted
    }

    private static let playingSelector = NSSelectorFromString("_isPlayingAudio")
    private static let mutedStateSelector = NSSelectorFromString("_mediaMutedState")
    private static let setMutedSelector = NSSelectorFromString("_setPageMuted:")
    /// KVO で変化を知らせるキー（値は読まない。読むのは型を照合した呼び出しだけ）
    static let observedKey = "_isPlayingAudio"
    /// `_WKMediaAudioMuted`（音声の消音のビット）。ほかのビット（カメラ・マイクの消音）は触らない
    private static let audioMutedBit: UInt64 = 1 << 0

    /// 3 つとも、期待した型で存在する
    static let isAvailable: Bool = {
        func matches(_ selector: Selector, _ returns: String, _ arguments: [String]) -> Bool {
            guard let method = class_getInstanceMethod(WKWebView.self, selector) else { return false }
            let returnType = method_copyReturnType(method)
            defer { free(returnType) }
            guard String(cString: returnType) == returns, method_getNumberOfArguments(method) == UInt32(2 + arguments.count) else { return false }
            for (index, expected) in arguments.enumerated() {
                let type = method_copyArgumentType(method, UInt32(2 + index))
                defer { free(type) }
                guard let type, String(cString: type) == expected else { return false }
            }
            return true
        }
        // B = BOOL、Q = unsigned long long、v = void
        return matches(playingSelector, "B", []) && matches(mutedStateSelector, "Q", []) && matches(setMutedSelector, "v", ["Q"])
    }()

    private typealias BoolGetter = @convention(c) (AnyObject, Selector) -> Bool
    private typealias UInt64Getter = @convention(c) (AnyObject, Selector) -> UInt64
    private typealias UInt64Setter = @convention(c) (AnyObject, Selector, UInt64) -> Void

    static func state(of webView: WKWebView) -> State {
        guard isAvailable else { return .silent }
        let mutedState = unsafeBitCast(webView.method(for: mutedStateSelector), to: UInt64Getter.self)(webView, mutedStateSelector)
        // 消したタブは、鳴っていなくても印を残す（戻せるように）
        if mutedState & audioMutedBit != 0 { return .muted }
        let playing = unsafeBitCast(webView.method(for: playingSelector), to: BoolGetter.self)(webView, playingSelector)
        return playing ? .playing : .silent
    }

    static func setMuted(_ muted: Bool, _ webView: WKWebView) {
        guard isAvailable else { return }
        let current = unsafeBitCast(webView.method(for: mutedStateSelector), to: UInt64Getter.self)(webView, mutedStateSelector)
        let next = muted ? current | audioMutedBit : current & ~audioMutedBit
        unsafeBitCast(webView.method(for: setMutedSelector), to: UInt64Setter.self)(webView, setMutedSelector, next)
    }
}

/// 文字列のキーで KVO を受ける。値は渡さず、変わったことだけを知らせる（非公開のキーで値を読むと、無くなったときに例外になるため）。
/// 捨てるときに観察を外す。観察する相手は強く持ち、先に解放されないようにする
@MainActor
final class KeyObserver: NSObject {
    private let object: NSObject
    private let key: String
    private let onChange: () -> Void

    init(_ object: NSObject, key: String, onChange: @escaping () -> Void) {
        self.object = object
        self.key = key
        self.onChange = onChange
        super.init()
        object.addObserver(self, forKeyPath: key, options: [], context: nil)
    }

    isolated deinit {
        object.removeObserver(self, forKeyPath: key)
    }

    nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        // WebKit はメインスレッドで知らせるが、そうでなくても落ちないよう必ずメインへ回す
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onChange() }
        }
    }
}
