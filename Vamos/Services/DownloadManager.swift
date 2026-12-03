import AppKit
import WebKit
import os

/// ダウンロード（F-16、9.11）。保存先は「ダウンロード」フォルダ。自動では開かない。
/// 一覧は今回の起動中のものだけで、保存しない
@MainActor
final class DownloadManager: NSObject {
    enum Status: Equatable {
        case running
        case finished
        case failed(String)
        case cancelled
    }

    final class Item {
        let id = UUID()
        let startedAt = Date()
        let download: WKDownload
        var filename: String
        var destination: URL?
        var status: Status = .running
        var completed: Int64 = 0
        var total: Int64 = -1
        /// プライベートウィンドウのもの（隔離の属性に、取得元の URL を書かない）
        var isPrivate = false
        /// 危ない種類のファイル（`isDangerous`）だったときに、保存の前に利用者に聞く（9.11）。nil は聞かない（もう聞いた）
        var confirmDangerous: ((String) async -> Bool)?
        fileprivate var observation: NSKeyValueObservation?

        init(download: WKDownload, filename: String) {
            self.download = download
            self.filename = filename
        }

        var fraction: Double? {
            guard total > 0 else { return nil }
            return min(1, Double(completed) / Double(total))
        }
    }

    private(set) var items: [Item] = []
    /// 一覧か進捗が変わった（UI を描き直す）
    var onChange: (() -> Void)?
    /// 始まった・終わったときに知らせる文言
    var onNotice: ((String) -> Void)?
    private let logger = Logger(subsystem: "Vamos", category: "Download")
    private var pendingRefresh = false
    /// 保存先のフォルダ。テストでは一時フォルダを渡す
    let directory: URL

    /// - Parameter sharing: 同じフォルダに保存するほかの一覧（プライベートウィンドウの一覧はふだんのものと保存先の押さえを共にし、
    ///   同じ名前の 2 つを同じ保存先にしない。9.17）
    init(directory: URL = .downloadsDirectory, sharing other: DownloadManager? = nil) {
        self.directory = directory
        self.reservations = other?.reservations ?? Reservations()
    }

    var running: [Item] { items.filter { $0.status == .running } }

    /// 進行中の全体の進み具合（大きさのわからないものは除く）
    var overallFraction: Double? {
        Self.overallFraction(running.map { (completed: $0.completed, total: $0.total) })
    }

    /// 大きさはサイトの応答（Content-Length）から来るので、Int64 で足すとあふれうる（落ちる）。Double で足す
    nonisolated static func overallFraction(_ parts: [(completed: Int64, total: Int64)]) -> Double? {
        let known = parts.filter { $0.total > 0 }
        guard !known.isEmpty else { return nil }
        let total = known.reduce(0.0) { $0 + Double($1.total) }
        let done = known.reduce(0.0) { $0 + Double(max(0, $1.completed)) }
        return total > 0 ? min(1, done / total) : nil
    }

    /// - Parameters:
    ///   - isPrivate: プライベートウィンドウのもの（隔離の属性に、取得元とページの URL を残さない。9.17）
    ///   - confirmDangerous: 危ない種類のファイルだったときに、保存の前に聞く（ファイル名を渡し、許可なら true）。
    ///     タブから始まったものには必ず渡す。nil はもう聞いたもの（預かったダウンロードの確認で、危ないことも示した）
    func add(_ download: WKDownload, isPrivate: Bool = false, confirmDangerous: ((String) async -> Bool)? = nil) {
        download.delegate = self
        let name = download.originalRequest?.url?.lastPathComponent ?? String(localized: "download.untitled", defaultValue: "ダウンロード", comment: "名前の分からないダウンロードのファイル名")
        let item = Item(download: download, filename: name.isEmpty ? String(localized: "download.untitled", defaultValue: "ダウンロード", comment: "名前の分からないダウンロードのファイル名") : name)
        item.isPrivate = isPrivate
        item.confirmDangerous = confirmDangerous
        let id = item.id
        item.observation = download.progress.observe(\.completedUnitCount, options: [.new]) { [weak self] progress, _ in
            let completed = progress.completedUnitCount
            let total = progress.totalUnitCount
            Task { @MainActor in
                guard let self, let item = self.items.first(where: { $0.id == id }) else { return }
                item.completed = completed
                if total > 0 { item.total = total }
                self.scheduleRefresh()
            }
        }
        items.insert(item, at: 0)
        onChange?()
    }

    func cancel(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }), item.status == .running else { return }
        item.download.cancel { _ in }
        item.status = .cancelled
        if let destination = item.destination { try? FileManager.default.removeItem(at: destination) }
        release(item)
        onChange?()
    }

    func reveal(_ id: UUID) {
        guard let destination = items.first(where: { $0.id == id })?.destination else { return }
        NSWorkspace.shared.activateFileViewerSelecting([destination.resolvingSymlinksInPath()])
    }

    /// 進行中のものをすべて止める（プライベートウィンドウを閉じた。Chrome のシークレットと同じく、途中のものは残さない。9.17）
    func cancelRunning() {
        running.map(\.id).forEach(cancel)
    }

    /// 一覧から開く：危ない種類（`isDangerous`）とアプリ（.app のフォルダ）は 1 回の操作で開かず、Finder で示す（9.11）
    func open(_ id: UUID) {
        guard let destination = items.first(where: { $0.id == id })?.destination,
              FileManager.default.fileExists(atPath: destination.path) else { return }
        if Self.opensOnlyInFinder(destination) {
            NSWorkspace.shared.activateFileViewerSelecting([destination.resolvingSymlinksInPath()])
        } else {
            NSWorkspace.shared.open(destination)
        }
    }

    /// 終わったものを一覧から外す
    func clearFinished() {
        items.removeAll { $0.status != .running }
        onChange?()
    }

    /// 進捗の描き直しは 0.2 秒に 1 回まで
    private func scheduleRefresh() {
        guard !pendingRefresh else { return }
        pendingRefresh = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.pendingRefresh = false
            self?.onChange?()
        }
    }

    /// 進行中のダウンロードの保存先。ファイルができる前に同じ名前の 2 つ目が来ても、同じ保存先にしない
    private final class Reservations {
        var urls: Set<URL> = []
    }

    private let reservations: Reservations

    /// サイトの提案から保存先を決め、終わるまで押さえておく
    func reserveDestination(for suggestedFilename: String) -> URL {
        let reserved = reservations.urls
        let destination = Self.uniqueURL(for: Self.sanitize(suggestedFilename), in: directory) { url in
            reserved.contains(url) || FileManager.default.fileExists(atPath: url.path)
        }
        reservations.urls.insert(destination)
        return destination
    }

    private func release(_ item: Item) {
        if let destination = item.destination { reservations.urls.remove(destination) }
    }

    private func item(for download: WKDownload) -> Item? {
        items.first { $0.download === download }
    }

    // MARK: ファイル名

    /// 開くとコマンド・スクリプト・アプリを動かせる種類（9.11）。表示中のタブでも、保存の前に必ず確かめる。
    /// .dmg・.zip はふつうのダウンロード（開いても中身は動かず、中のアプリは Gatekeeper が確かめる）
    nonisolated static let dangerousExtensions: Set<String> = [
        "command", "terminal", "tool", "fileloc", "webloc", "inetloc", "scpt", "applescript", "scptd", "workflow",
        "jar", "action", "definition", "prefpane", "osax", "mpkg", "pkg", "app",
        // 開くと設定（証明書・VPN・プロキシ）を入れる・ショートカットを取り込む・システムやアプリに読み込まれる部品
        // （.bundle・.plugin・.service は、git の束・systemd の設定などのふつうのファイルと名前が重なるので入れない）
        "mobileconfig", "shortcut", "wflow", "saver", "qlgenerator", "mdimporter", "kext",
        "systemextension", "appex", "xpc", "mailbundle", "dylib",
    ]

    /// 危ない種類のファイル名か（保存する名前で見る。大文字と小文字は区別しない）
    nonisolated static func isDangerous(_ filename: String) -> Bool {
        dangerousExtensions.contains((sanitize(filename) as NSString).pathExtension.lowercased())
    }

    /// 一覧から 1 回の操作で開かず、Finder で示すもの：危ない種類と、アプリ（.app のフォルダ）
    nonisolated static func opensOnlyInFinder(_ url: URL) -> Bool {
        if isDangerous(url.lastPathComponent) { return true }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
            && url.pathExtension.lowercased() == "app"
    }

    /// サイトの提案から、パスの区切りと制御文字を除く。空なら「ダウンロード」
    nonisolated static func sanitize(_ suggested: String) -> String {
        let cleaned = suggested.unicodeScalars.filter { scalar in
            !CharacterSet.controlCharacters.contains(scalar) && scalar != "/" && scalar != ":" && scalar != "\\"
        }
        var name = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > 200 { name = String(name.prefix(200)) }
        return name.isEmpty ? String(localized: "download.untitled", defaultValue: "ダウンロード", comment: "名前の分からないダウンロードのファイル名") : name
    }

    /// 同じ名前があれば「名前 (2).拡張子」のように連番を付ける
    nonisolated static func uniqueURL(for name: String, in directory: URL, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let first = directory.appending(path: name)
        guard exists(first) else { return first }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var n = 2
        while true {
            let candidate = directory.appending(path: ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            if !exists(candidate) { return candidate }
            n += 1
        }
    }
}

/// 裏のタブで利用者の操作なしに始まり、預かっているダウンロード（9.11）。WebKit には `.download` で答え、
/// 保存先を決めるところ（`decideDestinationUsing`）で止めて、タブに確認を出す。許可したら DownloadManager へ渡して保存先を決め、
/// 断った・ページを移った・タブを閉じたら保存先を返さずに止める（ファイルは作らない）
@MainActor
final class HeldDownload: NSObject, WKDownloadDelegate {
    let download: WKDownload
    let tabID: UUID
    /// 始めたページのオリジン（確認に出す）
    let site: String
    /// 表示中のタブで、1 回の操作で 2 件目以降のもの（「複数のファイル」と聞く。9.11）
    var isRepeated = false
    /// 利用者に聞く（提案されたファイル名）。許可したら true
    var confirm: ((HeldDownload, String) async -> Bool)?
    /// 許可した：DownloadManager に加え、それを返す（ここから先の知らせはそちらが受ける）
    var approved: ((WKDownload) -> DownloadManager?)?
    /// 預かりが終わった（許可・断り・失敗）
    var ended: ((HeldDownload) -> Void)?

    init(download: WKDownload, tabID: UUID, site: String) {
        self.download = download
        self.tabID = tabID
        self.site = site
    }

    /// ページを移った・タブを閉じた：保存せずに止める
    func discard() {
        confirm = nil
        ended = nil
        download.cancel { _ in }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let allowed = await confirm?(self, suggestedFilename) ?? false
        ended?(self)
        ended = nil
        guard allowed, let manager = approved?(download) else { return nil }
        return await manager.download(download, decideDestinationUsing: response, suggestedFilename: suggestedFilename)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        ended?(self)
        ended = nil
    }

    func downloadDidFinish(_ download: WKDownload) {
        ended?(self)
        ended = nil
    }
}

extension DownloadManager: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        // 危ない種類は、保存先を決める前に聞く（断ったらファイルを作らない）
        if let item = item(for: download), let confirm = item.confirmDangerous, Self.isDangerous(suggestedFilename) {
            item.confirmDangerous = nil
            item.filename = Self.sanitize(suggestedFilename)
            let allowed = await confirm(item.filename)
            // 聞いているあいだに一覧で止めた
            guard allowed, item.status == .running else {
                if item.status == .running { item.status = .cancelled }
                onChange?()
                return nil
            }
        }
        let destination = reserveDestination(for: suggestedFilename)
        if let item = item(for: download) {
            item.filename = destination.lastPathComponent
            item.destination = destination
            if response.expectedContentLength > 0 { item.total = response.expectedContentLength }
            onNotice?(String(localized: "ダウンロード中：\(item.filename)"))
            onChange?()
        }
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download) else { return }
        item.status = .finished
        release(item)
        if item.total > 0 { item.completed = item.total }
        if let destination = item.destination,
           let size = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? Int64 {
            item.completed = size
        }
        if let destination = item.destination { Self.ensureQuarantine(destination, source: download.originalRequest?.url, isPrivate: item.isPrivate) }
        onNotice?(String(localized: "ダウンロードしました：\(item.filename)"))
        onChange?()
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        guard let item = item(for: download), item.status == .running else { return }
        item.status = .failed(error.localizedDescription)
        release(item)
        logger.error("ダウンロードに失敗：\(error.localizedDescription, privacy: .private)")
        onNotice?(String(localized: "ダウンロードできませんでした：\(item.filename)"))
        onChange?()
    }

    /// 保存したファイルに隔離の属性が付いていなければ付ける（9.11）。
    /// プライベートウィンドウのものは、付いていても付け直し、取得元とページの URL を書かない（隔離のデータベースに見たサイトを残さない。9.17）
    static func ensureQuarantine(_ url: URL, source: URL?, isPrivate: Bool = false) {
        let current = try? url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties
        guard current == nil || isPrivate else { return }
        var values = URLResourceValues()
        values.quarantineProperties = quarantineProperties(source: source, isPrivate: isPrivate)
        var target = url
        try? target.setResourceValues(values)
    }

    /// 隔離の属性の中身。プライベートのものは取得元（DataURL）もページ（OriginURL）も書かない。隔離の印（種類）は残す
    static func quarantineProperties(source: URL?, isPrivate: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineAgentNameKey as String: "Vamos",
        ]
        if let source, !isPrivate { properties[kLSQuarantineDataURLKey as String] = source }
        return properties
    }
}
