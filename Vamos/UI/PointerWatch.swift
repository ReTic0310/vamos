import AppKit

/// ホバー中に、実際のポインタの位置を一定の間隔で確かめ直す見張り（HoverView、信号機のボタン）。
/// ポインタも入力も止まったままなら、見張りを休ませてタイマーを止める（一日中開いていても CPU を起こさない）。
/// 休んでいる間は、アプリへの入力（キー、クリック、スクロール、ポインタの出入り）かアプリが裏へ回ったことで、すぐに再開する。
/// 画面が変わるのは入力のあとなので、確かめる時機は変わらない
@MainActor
final class PointerWatch {
    /// ポインタも入力も止まったまま、この回数だけ続けて確かめたら休む（0.3 秒ごとなら約 2 秒）
    static let quietLimit = 6
    /// 動いているタイマーの数（テストで、何も見張っていないときに止まっていることを確かめる）
    private(set) static var runningTimers = 0

    private let interval: TimeInterval
    private let check: () -> Void
    private var timer: Timer?
    private var monitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var lastMouse: NSPoint?
    private var quietTicks = 0
    private var sawInput = false
    /// ポインタの位置（テストで差し替える）
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }

    var isWatching: Bool { monitor != nil || timer != nil }
    var isParked: Bool { isWatching && timer == nil }

    init(interval: TimeInterval, check: @escaping () -> Void) {
        self.interval = interval
        self.check = check
    }

    isolated deinit { stop() }

    /// 見張りを始める（すでに見張っていれば、休みから起こす）
    func start() {
        if monitor == nil {
            // 入力の知らせを受けるだけ。出来事はそのまま流す
            let mask: NSEvent.EventTypeMask = [.keyDown, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                               .otherMouseDown, .otherMouseUp, .scrollWheel, .mouseMoved, .mouseEntered, .mouseExited,
                                               .leftMouseDragged, .magnify, .swipe]
            monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                MainActor.assumeIsolated { self?.inputArrived() }
                return event
            }
            resignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.check() }
            }
        }
        resume()
    }

    /// 見張りをやめる
    func stop() {
        if timer != nil { Self.runningTimers -= 1 }
        timer?.invalidate()
        timer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
    }

    /// 入力があった：休んでいれば起こす
    func inputArrived() {
        sawInput = true
        if isParked { resume() }
    }

    private func resume() {
        quietTicks = 0
        lastMouse = nil
        guard timer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = interval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        Self.runningTimers += 1
    }

    /// 1 回確かめる。止まったままが続いたら休む
    func tick() {
        check()
        // 確かめた結果、見張りが要らなくなった（ホバーが外れた）
        guard timer != nil else { return }
        let mouse = mouseLocation()
        if mouse == lastMouse && !sawInput {
            quietTicks += 1
        } else {
            quietTicks = 0
        }
        lastMouse = mouse
        sawInput = false
        if quietTicks >= Self.quietLimit { park() }
    }

    private func park() {
        guard let timer else { return }
        timer.invalidate()
        self.timer = nil
        Self.runningTimers -= 1
    }
}
