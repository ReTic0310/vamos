import AppKit
import ImageIO
import UniformTypeIdentifiers
import WebKit
import os

/// ファビコン（7.2、12 章）。読み込み完了時に、ページの `link[rel~="icon"]` を隔離された世界から問い合わせ、
/// なければ `/favicon.ico` を、Cookie を付けずに取得する。表示サイズに縮小して `icons/<ホスト名>.png` に置く。
/// 置き場はプロファイルで分けない（同じサイトのアイコンは同じ）。そのかわり、見たサイトの名前を残さないよう、次のときに消す（7.4）：
/// - 履歴を消したとき・プロファイルを消したとき：残るどのタブ・ピン留め・お気に入り・アーカイブ・（ほかのプロファイルの）履歴も使わないホストのもの
/// - 起動時：`unusedAge`（60 日）より長く取り直していない（＝そのサイトを開いていない）もののうち、サイドバーに出ていないもの
@MainActor
final class FaviconStore {
    /// 取り直すまでの間隔
    private static let maxAge: TimeInterval = 7 * 24 * 3600
    /// 使わなくなったとみなすまでの日数（ファイルの更新日時。開くたびに 7 日ごとに取り直すので、開いているサイトは新しい）
    nonisolated static let unusedAge: TimeInterval = 60 * 24 * 3600
    /// ファイルのないホストを覚える上限（多くのサイトを出しても増え続けない）
    nonisolated static let missingLimit = 2000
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
        // 全体の時間の上限（無通信の 8 秒だけでは、少しずつ流れ続ける応答を切れない）
        configuration.timeoutIntervalForResource = Self.fetchTimeLimit
        session = URLSession(configuration: configuration)
    }

    func image(for url: URL?) -> NSImage? {
        guard let host = url?.host(percentEncoded: true)?.lowercased() else { return nil }
        if let image = cache.object(forKey: host as NSString) { return image }
        guard !missing.contains(host) else { return nil }
        diskReads += 1
        guard let image = NSImage(contentsOf: fileURL(host)) else {
            if missing.count >= Self.missingLimit { missing.removeAll(keepingCapacity: true) }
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
        return result.filter { $0.count == 3 }
            .sorted { Self.score(sizes: $0[1], rel: $0[2]) < Self.score(sizes: $1[1], rel: $1[2]) }
            .compactMap { URL(string: $0[0]) }
    }

    /// `sizes` の 1 つ目の幅として読む上限。ページが書く値なので、これより大きな数・負の数・数でないものは信じない
    nonisolated static let maxDeclaredSize = 4096

    /// `sizes`（`"32x32 64x64"`・`"any"` など）の 1 つ目の幅。ページが書いた文字なので、数でないものは nil、
    /// 範囲の外（`-9223372036854775808` など）は 0…`maxDeclaredSize` に収める（引き算であふれないように）
    nonisolated static func declaredSize(_ sizes: String) -> Int? {
        guard let token = sizes.split(whereSeparator: \.isWhitespace).first?.lowercased().split(separator: "x").first else { return nil }
        let negative = token.first == "-"
        let digits = negative ? token.dropFirst() : token
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        if negative { return 0 }
        // 桁が多すぎて Int にならないものは、上限とみなす
        return min(Int(digits) ?? maxDeclaredSize, maxDeclaredSize)
    }

    /// 大きさの合うものほど小さい。書いてなければ apple-touch-icon は 180、ほかは 16 とみなす
    nonisolated static func score(sizes: String, rel: String) -> Int {
        let size = declaredSize(sizes) ?? (rel.contains("apple") ? 180 : 16)
        return abs(size - pixelSize)
    }

    /// 取って、表示の大きさの PNG にする。画像を開くのはメインの外（大きな画像でメインを止めない）
    private func download(_ url: URL) async -> Data? {
        guard let data = await Self.fetch(url, session: session) else { return nil }
        return await Task.detached(priority: .utility) { Self.render(data) }.value
    }

    /// 1 つのアイコンの大きさの上限
    nonisolated static let maxIconBytes = 1_000_000
    /// 1 つのアイコンを取る時間の上限（データが少しずつ流れ続ける応答でも、ここで切る）
    nonisolated static let fetchTimeLimit: TimeInterval = 20

    /// 200 の応答の本文を、`maxIconBytes` を超えたところで読むのをやめながら取る（すべてを読んでから比べない）
    nonisolated private static func fetch(_ url: URL, session: URLSession) async -> Data? {
        guard let (bytes, response) = try? await session.bytes(from: url) else { return nil }
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= Int64(maxIconBytes) else { return nil }
        return try? await collect(bytes, limit: maxIconBytes)
    }

    /// 上限を超えた
    struct TooLarge: Error {}

    /// バイトの列を `limit` まで集める。超えたら、その場で読むのをやめて投げる
    nonisolated static func collect<S: AsyncSequence>(_ bytes: S, limit: Int) async throws -> Data where S.Element == UInt8 {
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw TooLarge() }
            data.append(byte)
        }
        return data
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
                logger.error("ファビコンを保存できない：\(String(describing: error), privacy: .private)")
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
        directory.appending(path: Self.fileName(host: host))
    }

    /// ホスト名のファイル名（ファイル名に使える文字だけにする）
    nonisolated static func fileName(host: String) -> String {
        "\(host.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }).png"
    }

    /// その URL のアイコンのファイル名。http・https でなければ nil
    nonisolated static func fileName(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty else { return nil }
        return fileName(host: host)
    }

    // MARK: - 片付け（7.4）

    /// `icons/` の中で、`keeping`（ファイル名）にないものを消す。`olderThan` を渡すと、更新日時がそれより前のものだけを消す。
    /// 消したファイル名を返す
    @discardableResult
    nonisolated static func removeIcons(in directory: URL, keeping: Set<String>, olderThan date: Date? = nil) -> [String] {
        let folder = directory.appending(path: "icons", directoryHint: .isDirectory)
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
        var removed: [String] = []
        for name in names where !keeping.contains(name) {
            let url = folder.appending(path: name)
            if let date {
                let modified = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date ?? .distantPast
                guard modified < date else { continue }
            }
            if (try? fm.removeItem(at: url)) != nil { removed.append(name) }
        }
        return removed
    }

    /// ディスクのアイコンを消したあと、メモリの写しも捨てる（次に描くときにディスクから読み直す）
    func forgetRemoved() {
        cache.removeAllObjects()
        missing.removeAll()
        onUpdate?()
    }

    /// 起動時：`unusedAge` より長く使っていない、`keeping`（サイドバーなどに出ているもの）にないアイコンを、裏のキューで消す
    func pruneUnused(keeping: Set<String>, now: Date = Date()) {
        guard persistent else { return }
        let root = directory.deletingLastPathComponent()
        let limit = now.addingTimeInterval(-Self.unusedAge)
        Task.detached(priority: .utility) {
            Self.removeIcons(in: root, keeping: keeping, olderThan: limit)
        }
    }
}
