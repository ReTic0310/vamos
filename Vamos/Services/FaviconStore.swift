import AppKit
import ImageIO
import UniformTypeIdentifiers
import WebKit
import os

/// ファビコン（7.2、12 章）。読み込み完了時に、ページの `link[rel~="icon"]` を隔離された世界から問い合わせ、
/// なければ `/favicon.ico` を、Cookie を付けずに取得する。表示サイズに縮小して `icons/<ホスト名>.png` に置く
@MainActor
final class FaviconStore {
    /// 取り直すまでの間隔
    private static let maxAge: TimeInterval = 7 * 24 * 3600
    nonisolated static let pixelSize = 64

    private let directory: URL
    /// ディスクに書くか。プライベートウィンドウ（9.17）ではメモリにだけ置く（ふだんのアイコンは読むだけ）
    let persistent: Bool
    /// 読んだアイコン（1 つ 16KB ほど）。履歴の一覧などで多くのサイトを出しても、増え続けないよう上限を置く
    private let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        return cache
    }()
    /// ファイルのないホスト。描き直しのたびにディスクを見に行かない（保存したら外す）
    private var missing: Set<String> = []
    /// ディスクから読もうとした回数（テスト用）
    private(set) var diskReads = 0
    private var inFlight: Set<String> = []
    private let session: URLSession
    private let logger = Logger(subsystem: "Vamos", category: "Favicon")
    /// 新しいアイコンが届いた（UI を描き直す）
    var onUpdate: (() -> Void)?

    init(directory: URL, persistent: Bool = true) {
        self.directory = directory.appending(path: "icons", directoryHint: .isDirectory)
        self.persistent = persistent
        if persistent { try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true) }
        // どのプロファイルのデータストアも使わず、Cookie を送らない・受け取らない
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 8
        session = URLSession(configuration: configuration)
    }

    func image(for url: URL?) -> NSImage? {
        guard let host = url?.host(percentEncoded: true)?.lowercased() else { return nil }
        if let image = cache.object(forKey: host as NSString) { return image }
        guard !missing.contains(host) else { return nil }
        diskReads += 1
        guard let image = NSImage(contentsOf: fileURL(host)) else {
            missing.insert(host)
            return nil
        }
        cache.setObject(image, forKey: host as NSString)
        return image
    }

    /// 一番上の枠の読み込みが終わったときに呼ぶ
    func pageDidFinish(_ webView: WKWebView) {
        guard let url = webView.url, let scheme = url.scheme, scheme == "https" || scheme == "http",
              let host = url.host(percentEncoded: true)?.lowercased(), !inFlight.contains(host) else { return }
        let file = fileURL(host)
        if !persistent, cache.object(forKey: host as NSString) != nil { return }
        if persistent, let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(date) < Self.maxAge { return }
        inFlight.insert(host)
        Task {
            defer { inFlight.remove(host) }
            let candidates = await iconLinks(in: webView)
            let fallback = URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL
            for candidate in candidates + [fallback].compactMap({ $0 }) where candidate.scheme == "https" || candidate.scheme == "http" {
                if let png = await download(candidate) {
                    save(png, host: host)
                    return
                }
            }
        }
    }

    /// まだ開いていないページ（取り込んだピン留めやお気に入り）のアイコンを、`/favicon.ico` から先に取っておく。
    /// 仮のものなので古い日付で置き、ページを開いたときに `link[rel~="icon"]` から取り直させる
    func prefetch(_ urls: [URL]) {
        guard persistent else { return }
        var hosts: [String: URL] = [:]
        for url in urls {
            guard let scheme = url.scheme, scheme == "https" || scheme == "http",
                  let host = url.host(percentEncoded: true)?.lowercased(), !inFlight.contains(host),
                  !FileManager.default.fileExists(atPath: fileURL(host).path),
                  let icon = URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL else { continue }
            hosts[host] = icon
        }
        for (host, icon) in hosts {
            inFlight.insert(host)
            Task {
                defer { inFlight.remove(host) }
                guard let png = await download(icon) else { return }
                save(png, host: host)
                try? FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: fileURL(host).path)
            }
        }
    }

    /// 大きさの合うものから順に。ページのスクリプトからは見えない世界で問い合わせる
    private func iconLinks(in webView: WKWebView) async -> [URL] {
        let script = """
        return [...document.querySelectorAll('link[rel~="icon" i], link[rel="apple-touch-icon" i]')]
          .map(l => [l.href, l.getAttribute('sizes') || '', (l.getAttribute('rel') || '').toLowerCase()]);
        """
        guard let result = try? await webView.callAsyncJavaScript(script, contentWorld: .defaultClient) as? [[String]] else { return [] }
        func score(_ entry: [String]) -> Int {
            let size = entry[1].split(separator: "x").first.flatMap { Int($0) } ?? (entry[2].contains("apple") ? 180 : 16)
            return abs(size - Self.pixelSize)
        }
        return result.filter { $0.count == 3 }.sorted { score($0) < score($1) }.compactMap { URL(string: $0[0]) }
    }

    /// 取って、表示の大きさの PNG にする。画像を開くのはメインの外（大きな画像でメインを止めない）
    private func download(_ url: URL) async -> Data? {
        guard let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 1_000_000 else { return nil }
        return await Task.detached(priority: .utility) { Self.render(data) }.value
    }

    /// 開く前に縦横の画素数を確かめる上限（小さなファイルで巨大な画像を広げさせない）
    nonisolated static let maxSourcePixels = 16_384
    /// 開くときの大きさの上限（縮小しながら開く）
    nonisolated static let maxDecodePixels = 512

    /// 画像のデータを `pixelSize` 四方の PNG にする。縦横の画素数を先に見て、大きすぎるものは開かない。
    /// ビットマップは縮小しながら開く（`maxDecodePixels` まで）。開けないものは SVG のときだけ描いてみる
    nonisolated static func render(_ data: Data) -> Data? {
        let size = pixelSize
        let image: CGImage
        if let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
           CGImageSourceGetCount(source) > 0 {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= maxSourcePixels, height <= maxSourcePixels,
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceShouldCacheImmediately: true,
                      kCGImageSourceThumbnailMaxPixelSize: maxDecodePixels,
                  ] as CFDictionary) else { return nil }
            image = thumbnail
        } else {
            // SVG のアイコン（形を描くだけなので、画素数で膨らまない）
            guard data.prefix(4096).range(of: Data("<svg".utf8)) != nil, let svg = NSImage(data: data), svg.isValid,
                  let drawn = svg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            image = drawn
        }
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let scaled = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaled, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    private func save(_ png: Data, host: String) {
        guard let rep = NSBitmapImageRep(data: png) else { return }
        if persistent {
            do {
                try png.write(to: fileURL(host), options: .atomic)
            } catch {
                logger.error("ファビコンを保存できない：\(String(describing: error), privacy: .public)")
                return
            }
        }
        let small = NSImage(size: NSSize(width: 32, height: 32))
        small.addRepresentation(rep)
        cache.setObject(small, forKey: host as NSString)
        missing.remove(host)
        onUpdate?()
    }

    private func fileURL(_ host: String) -> URL {
        // ホスト名はファイル名に使える文字だけにする
        let safe = host.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
        return directory.appending(path: "\(safe).png")
    }
}
