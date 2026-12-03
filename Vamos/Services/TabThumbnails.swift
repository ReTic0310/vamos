import AppKit
import WebKit

/// ⌃Tab の一覧に出すページの縮小画像（9.18）。メモリにだけ置き、ディスクには書かない。
/// 最近撮った数枚だけを持つ（1 枚は幅 320pt ほど。`capacity` 枚を超えたら古いものから捨てる）
@MainActor
final class TabThumbnails {
    /// 撮る幅（pt）
    static let width: CGFloat = 320
    let capacity: Int
    private var images: [UUID: NSImage] = [:]
    /// 使った順（新しいものが末尾）
    private var order: [UUID] = []
    /// 新しく撮れた（一覧を出していれば絵を差し替える）。object はこのキャッシュ、userInfo の "id" がタブ
    static let didChange = Notification.Name("VamosTabThumbnailsDidChange")

    init(capacity: Int = 12) {
        self.capacity = max(1, capacity)
    }

    var count: Int { images.count }

    func image(for id: UUID) -> NSImage? { images[id] }

    func store(_ image: NSImage, for id: UUID) {
        images[id] = image
        order.removeAll { $0 == id }
        order.append(id)
        while order.count > capacity {
            images[order.removeFirst()] = nil
        }
        NotificationCenter.default.post(name: Self.didChange, object: self, userInfo: ["id": id])
    }

    func remove(_ ids: [UUID]) {
        for id in ids { images[id] = nil }
        let gone = Set(ids)
        order.removeAll { gone.contains($0) }
    }

    func removeAll() {
        images.removeAll()
        order.removeAll()
    }

    /// 今の表示を縮めて撮る。ウィンドウに載っていない WebView は撮らない（白い絵になる）
    func capture(_ id: UUID, from webView: WKWebView) {
        guard webView.window != nil, webView.bounds.width > 1, webView.bounds.height > 1 else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        configuration.snapshotWidth = NSNumber(value: Double(min(Self.width, webView.bounds.width)))
        webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            MainActor.assumeIsolated {
                guard let self, let image else { return }
                self.store(image, for: id)
            }
        }
    }
}
