import AppKit
import WebKit

/// 2 本指の横スワイプで戻る・進む（Arc と同じ）。WebKit の既定の動き（ページの写しが横に滑って入れ替わる）は使わず、
/// 端から丸い矢印を出し、十分に引いたら離したときに移る。ページの横スクロールやページ自身が受けたスワイプは邪魔しない：
/// 向きが決まった時点で、ポインタの下の要素がその向きにまだ横へ動けるか、ページが wheel を止めたかを隔離した世界に聞く
@MainActor
final class SwipeNavigator {
    enum Direction { case back, forward }

    private struct Gesture {
        var dx: CGFloat = 0
        var dy: CGFloat = 0
        var horizontal: Bool?
        /// ページに聞いた結果（返るまでは nil。nil の間は矢印を出さない）
        var pageTakes: (left: Bool, right: Bool)?
        var direction: Direction?
        var progress: CGFloat = 0
    }

    /// 矢印が満ちるまでの指の移動（pt）
    static let threshold: CGFloat = 130
    private var gesture: Gesture?
    private let indicator = SwipeIndicator()
    private weak var host: NSView?
    private weak var webView: WKWebView?

    init(host: NSView, webView: WKWebView) {
        self.host = host
        self.webView = webView
        indicator.isHidden = true
        host.addSubview(indicator, positioned: .above, relativeTo: webView)
    }

    func handle(_ event: NSEvent) {
        // 「ページ間をスワイプ」を切っている人には何もしない（システム設定に従う）。慣性のぶんは見ない
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled, event.momentumPhase.isEmpty else { return }
        switch event.phase {
        case .began:
            gesture = Gesture()
        case .changed:
            guard var current = gesture else { return }
            // 指の向き（ナチュラルスクロールの設定によらない）。右へ動かすと正
            current.dx += event.isDirectionInvertedFromDevice ? event.scrollingDeltaX : -event.scrollingDeltaX
            current.dy += abs(event.scrollingDeltaY)
            if current.horizontal == nil, abs(current.dx) + current.dy > 10 {
                current.horizontal = abs(current.dx) > current.dy * 1.5
                if current.horizontal == true { askPage(at: event) }
            }
            gesture = current
            update()
        case .ended, .cancelled:
            let finished = gesture
            gesture = nil
            if event.phase == .ended, let finished, finished.progress >= 1, let direction = finished.direction {
                indicator.flash()
                switch direction {
                case .back: webView?.goBack()
                case .forward: webView?.goForward()
                }
            } else {
                indicator.hide()
            }
        default:
            break
        }
    }

    private func update() {
        guard var current = gesture, current.horizontal == true, let pageTakes = current.pageTakes, let webView else {
            indicator.hide()
            return
        }
        // 指を右へ：戻る（ページは左へ動けるなら、そちらを優先）。左へ：進む
        let direction: Direction = current.dx > 0 ? .back : .forward
        let blocked = direction == .back ? pageTakes.left : pageTakes.right
        let possible = direction == .back ? webView.canGoBack : webView.canGoForward
        guard !blocked, possible else {
            current.direction = nil
            current.progress = 0
            gesture = current
            indicator.hide()
            return
        }
        current.direction = direction
        current.progress = min(1, abs(current.dx) / Self.threshold)
        gesture = current
        indicator.show(direction, progress: current.progress, in: host?.bounds ?? .zero)
    }

    private func askPage(at event: NSEvent) {
        guard let webView else { return }
        let point = webView.convert(event.locationInWindow, from: nil)
        let scale = max(0.1, webView.pageZoom * webView.magnification)
        let y = webView.isFlipped ? point.y : webView.bounds.height - point.y
        let script = Self.query(x: point.x / scale, y: y / scale)
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.gesture != nil else { return }
            let values = (try? result.get()) as? [Any] ?? []
            let left = values.first as? Bool ?? false
            let right = values.dropFirst().first as? Bool ?? false
            let prevented = values.dropFirst(2).first as? Bool ?? false
            // ページが横の wheel を止めている（地図や描画のアプリなど）なら、どちらへも出さない
            self.gesture?.pageTakes = (left || prevented, right || prevented)
            self.update()
        }
    }

    /// ポインタの下の要素とその祖先、文書全体が、左右へまだスクロールできるか。直前に横の wheel をページが止めたか
    nonisolated static func query(x: CGFloat, y: CGFloat) -> String {
        """
        (() => {
          let left = false, right = false;
          const check = (e) => {
            if (e.scrollWidth <= e.clientWidth + 1) return;
            if (e.scrollLeft > 0) left = true;
            if (e.scrollLeft + e.clientWidth < e.scrollWidth - 1) right = true;
          };
          for (let e = document.elementFromPoint(\(Int(x)), \(Int(y))); e; e = e.parentElement) {
            const overflow = getComputedStyle(e).overflowX;
            if (overflow === 'auto' || overflow === 'scroll') check(e);
          }
          if (document.scrollingElement) check(document.scrollingElement);
          const prevented = Date.now() - (window.__vamosWheelPreventedAt || 0) < 400;
          return [left, right, prevented];
        })()
        """
    }

    /// 隔離した世界で、ページが横向きの wheel を止めたかを記録する（ページの世界からは見えない）
    static var userScript: WKUserScript {
        WKUserScript(source: """
            window.addEventListener('wheel', (e) => {
              if (e.defaultPrevented && Math.abs(e.deltaX) > Math.abs(e.deltaY)) window.__vamosWheelPreventedAt = Date.now();
            }, { passive: true });
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
    }
}

/// 端から出る丸い矢印。引くほど内側へ出て濃くなり、満ちると Space の色で塗る
@MainActor
private final class SwipeIndicator: NSView {
    private static let size: CGFloat = 40
    private let arrow = NSImageView()
    private var direction: SwipeNavigator.Direction = .back

    override init(frame: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        wantsLayer = true
        layer?.cornerRadius = Self.size / 2
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.25
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        arrow.frame = bounds.insetBy(dx: 10, dy: 10)
        arrow.imageScaling = .scaleProportionallyUpOrDown
        addSubview(arrow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ direction: SwipeNavigator.Direction, progress: CGFloat, in bounds: NSRect) {
        let colors = Theme.colors
        if self.direction != direction || isHidden {
            self.direction = direction
            arrow.image = Theme.symbol(direction == .back ? "arrow.left" : "arrow.right", size: 17, weight: .semibold)
        }
        let full = progress >= 1
        layer?.backgroundColor = (full ? colors.accent : colors.solid).cgColor
        arrow.contentTintColor = full ? .white : colors.fg
        // 端の外（-size）から内側（16pt）まで
        let travel = Self.size + 16
        let offset = -Self.size + travel * min(1, progress * 1.1)
        let x = direction == .back ? offset : bounds.width - Self.size - offset
        frame = NSRect(x: x, y: (bounds.height - Self.size) / 2, width: Self.size, height: Self.size)
        alphaValue = min(1, 0.35 + progress)
        isHidden = false
        if full != (layer?.value(forKey: "vamosFull") as? Bool ?? false) {
            layer?.setValue(full, forKey: "vamosFull")
            // 満ちた瞬間に少しだけ弾ませる
            let pulse = CABasicAnimation(keyPath: "transform.scale")
            pulse.fromValue = full ? 0.88 : 1.06
            pulse.toValue = 1
            pulse.duration = 0.16
            layer?.add(pulse, forKey: "pulse")
        }
    }

    func hide() {
        guard !isHidden else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.alphaValue == 0 else { return }
                self.isHidden = true
                self.layer?.setValue(false, forKey: "vamosFull")
            }
        })
    }

    /// 移ったときは、満ちた丸を少し残してから消す
    func flash() {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.22
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.alphaValue == 0 else { return }
                self.isHidden = true
                self.layer?.setValue(false, forKey: "vamosFull")
            }
        })
    }
}
