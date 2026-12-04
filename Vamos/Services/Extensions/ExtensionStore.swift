import Foundation
import os

/// 入れた拡張機能の記録（`extensions.json`）とファイル（`Extensions/<ID>/`）。拡張機能の設計書 5 章・7 章・10.2。
/// WebKit には触れない（読み込みと権限は ExtensionService）。テストできるよう、画面からも切り離す
struct ExtensionRecord: Codable, Equatable, Sendable, Identifiable {
    struct Source: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case chrome, folder }
        var kind: Kind
        /// Chrome の拡張機能の ID と、取り込んだ Chrome のプロファイルのフォルダ名
        var chromeID: String? = nil
        var chromeProfile: String? = nil
        /// フォルダから入れたときの元のフォルダ（セキュリティスコープつきのブックマーク。読み込み直しに使う）
        var bookmark: Data? = nil
        /// 元のフォルダの表示用のパス
        var path: String? = nil
    }

    enum Scope: String, Codable, Sendable {
        /// すべてのプロファイル（あとで作るものにも入る）
        case all
        /// `profiles` にあるものだけ
        case selected
    }

    enum SiteAccess: String, Codable, Sendable {
        /// 求めたサイトすべて（既定。Chrome と同じ）
        case requested
        /// 押したときだけ（そのタブのそのページの間だけ）
        case onClick
    }

    struct ProfileSettings: Codable, Equatable, Sendable {
        var enabled = true
        var siteAccess: SiteAccess = .requested
        var pinned = false
        var addedAt: Date
    }

    var id: UUID
    var name: String
    var version: String
    var source: Source
    var installedAt: Date
    /// 入れるときに利用者が見て許した権限とサイト（拡張機能ごとに 1 つ）
    var grantedPermissions: [String]
    var grantedHosts: [String]
    var scope: Scope
    /// プロファイルの ID（文字列） → そのプロファイルでの設定
    var profiles: [String: ProfileSettings]

    func settings(for profileID: UUID) -> ProfileSettings? { profiles[profileID.uuidString] }
    func isInstalled(in profileID: UUID) -> Bool { settings(for: profileID) != nil }
    func isEnabled(in profileID: UUID) -> Bool { settings(for: profileID)?.enabled == true }
}

@MainActor
final class ExtensionStore {
    enum Failure: Error, Equatable {
        case noManifest
        case manifestTooLarge
        case tooLarge
        case tooManyFiles
        case tooDeep
        case link(String)
        case special(String)
        case copyFailed
        case limit
    }

    nonisolated static let maxManifestBytes = 1 << 20
    nonisolated static let maxTotalBytes: Int64 = 200 << 20
    nonisolated static let maxFiles = 20_000
    nonisolated static let maxDepth = 32
    static let maxRecords = 200

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    let file: URL
    let directory: URL
    private(set) var records: [ExtensionRecord] = []
    /// 読めなかった記録を脇へ移した（設定に知らせる）
    private(set) var notice: String?
    var now: () -> Date = Date.init
    private let logger = Logger(subsystem: "Vamos", category: "Extensions")

    init(stateDirectory: URL) {
        file = stateDirectory.appending(path: "extensions.json")
        directory = stateDirectory.appending(path: "Extensions", directoryHint: .isDirectory)
        load()
    }

    // MARK: - 記録

    private struct FileBody: Codable {
        var version: Int
        var extensions: [ExtensionRecord]
    }

    private func load() {
        let fm = FileManager.default
        // 入れる途中で落ちた写しを消す（7.1 の 6）
        for name in (try? fm.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? [] where name.hasPrefix(".staging-") {
            try? fm.removeItem(at: directory.appending(path: name))
        }
        guard DurableFile.exists(file) else { return }
        do {
            let body = try Self.decoder.decode(FileBody.self, from: Data(contentsOf: file))
            // ファイルのないもの・同じ ID の重なりは捨てる
            var seen = Set<UUID>()
            records = body.extensions.filter { record in
                seen.insert(record.id).inserted && fm.fileExists(atPath: folder(of: record.id).appending(path: "manifest.json").path(percentEncoded: false))
            }
        } catch {
            logger.error("extensions.json を読めない：\(String(describing: error), privacy: .public)")
            if DurableFile.moveAside(file) != nil {
                notice = String(localized: "拡張機能の記録を読めなかったため、拡張機能を外した状態で始めました。ファイルは残してあります。")
            }
        }
    }

    func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DurableFile.write(Self.encoder.encode(FileBody(version: 1, extensions: records)), to: file)
        } catch {
            logger.error("extensions.json を書けない：\(String(describing: error), privacy: .public)")
        }
    }

    func record(_ id: UUID) -> ExtensionRecord? { records.first { $0.id == id } }

    func folder(of id: UUID) -> URL { directory.appending(path: id.uuidString, directoryHint: .isDirectory) }

    /// 記録を書き換えて保存する
    func update(_ id: UUID, _ body: (inout ExtensionRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        body(&records[index])
        save()
    }

    /// プロファイルの一覧に合わせる：消したプロファイルの項目を捨て、「すべてのプロファイル」のものを新しいプロファイルに足す。
    /// どのプロファイルにも残らなくなったものは、記録とファイルを消す。変えたら真
    @discardableResult
    func reconcile(profiles: [UUID]) -> Bool {
        let keys = Set(profiles.map(\.uuidString))
        var changed = false
        for index in records.indices {
            let before = records[index].profiles
            records[index].profiles = before.filter { keys.contains($0.key) }
            if records[index].scope == .all {
                for key in keys where records[index].profiles[key] == nil {
                    records[index].profiles[key] = .init(addedAt: now())
                }
            }
            if records[index].profiles != before { changed = true }
        }
        let empty = records.filter(\.profiles.isEmpty).map(\.id)
        for id in empty { removeFiles(id) }
        records.removeAll { empty.contains($0.id) }
        if changed || !empty.isEmpty { save() }
        return changed || !empty.isEmpty
    }

    /// 使うプロファイルを決め直す（3.4）。外れたプロファイルの ID を返す（データを消すのは呼んだ側）
    @discardableResult
    func setProfiles(_ id: UUID, scope: ExtensionRecord.Scope, selected: [UUID], allProfiles: [UUID]) -> [UUID] {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return [] }
        let wanted = Set((scope == .all ? allProfiles : selected.filter(allProfiles.contains)).map(\.uuidString))
        let removed = records[index].profiles.keys.filter { !wanted.contains($0) }.compactMap(UUID.init(uuidString:))
        records[index].scope = scope
        records[index].profiles = records[index].profiles.filter { wanted.contains($0.key) }
        for key in wanted where records[index].profiles[key] == nil {
            records[index].profiles[key] = .init(addedAt: now())
        }
        if records[index].profiles.isEmpty {
            removeFiles(id)
            records.remove(at: index)
        }
        save()
        return removed
    }

    /// そのプロファイルから外す。どのプロファイルにも残らなければ、記録とファイルも消す
    func remove(_ id: UUID, from profileID: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].profiles[profileID.uuidString] = nil
        // 「すべてのプロファイル」から 1 つ外したら、選んだプロファイルだけに変わる
        if records[index].scope == .all { records[index].scope = .selected }
        if records[index].profiles.isEmpty {
            removeFiles(id)
            records.remove(at: index)
        }
        save()
    }

    private func removeFiles(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(of: id))
    }

    // MARK: - 入れる（7.1）

    /// 元のフォルダを確かめて、一時フォルダへ写す。写した先を返す
    nonisolated static func stage(_ source: URL, into directory: URL) throws -> URL {
        try validate(source)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try fm.copyItem(at: source, to: staging)
        } catch {
            try? fm.removeItem(at: staging)
            throw Failure.copyFailed
        }
        // 写している間に元が変わっても、写したものをもう一度確かめる
        do { try validate(staging) } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        return staging
    }

    /// 10.2：manifest.json があり 1 MB 以下、全体で 200 MB・20,000 ファイル・32 段まで、リンクや特殊なファイルを含まない
    nonisolated static func validate(_ folder: URL) throws {
        let fm = FileManager.default
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        let manifest = root.appending(path: "manifest.json")
        guard let attributes = try? fm.attributesOfItem(atPath: manifest.path(percentEncoded: false)),
              attributes[.type] as? FileAttributeType == .typeRegular else { throw Failure.noManifest }
        guard (attributes[.size] as? NSNumber)?.intValue ?? .max <= maxManifestBytes else { throw Failure.manifestTooLarge }
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isAliasFileKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: []) else { throw Failure.noManifest }
        var total: Int64 = 0
        var count = 0
        let rootDepth = root.pathComponents.count
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: Set(keys))
            let name = String(url.path(percentEncoded: false).dropFirst(root.path(percentEncoded: false).count))
            if values.isSymbolicLink == true || values.isAliasFile == true { throw Failure.link(name) }
            if values.isDirectory != true && values.isRegularFile != true { throw Failure.special(name) }
            count += 1
            if count > maxFiles { throw Failure.tooManyFiles }
            if url.pathComponents.count - rootDepth > maxDepth { throw Failure.tooDeep }
            total += Int64(values.fileSize ?? 0)
            if total > maxTotalBytes { throw Failure.tooLarge }
        }
    }

    /// 写したものを `Extensions/<ID>/` に置いて記録に足す（同じ ID があれば中身を置き換える。7.4）
    func commit(staging: URL, record: ExtensionRecord) throws {
        let fm = FileManager.default
        let target = folder(of: record.id)
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            _ = try fm.replaceItemAt(target, withItemAt: staging)
            records[index] = record
        } else {
            guard records.count < Self.maxRecords else {
                try? fm.removeItem(at: staging)
                throw Failure.limit
            }
            try? fm.removeItem(at: target)
            try fm.moveItem(at: staging, to: target)
            records.append(record)
        }
        save()
    }

    /// 入れるのをやめた写しを消す
    nonisolated static func discard(staging: URL) {
        try? FileManager.default.removeItem(at: staging)
    }

    /// Chrome から取り込んだものを、同じ Chrome の ID で探す（2 度入れない）
    func record(chromeID: String) -> ExtensionRecord? {
        records.first { $0.source.kind == .chrome && $0.source.chromeID == chromeID }
    }

    nonisolated static func message(_ failure: Failure) -> String {
        switch failure {
        case .noManifest: String(localized: "manifest.json がありません。拡張機能のフォルダ（manifest.json のあるフォルダ）を選んでください。")
        case .manifestTooLarge: String(localized: "manifest.json が大きすぎます（1 MB まで）。")
        case .tooLarge: String(localized: "拡張機能が大きすぎます（200 MB まで）。")
        case .tooManyFiles: String(localized: "ファイルが多すぎます（20,000 個まで）。")
        case .tooDeep: String(localized: "フォルダの入れ子が深すぎます（32 段まで）。")
        case .link(let name): String(localized: "シンボリックリンクかエイリアスを含んでいます（\(name)）。安全のため入れません。")
        case .special(let name): String(localized: "ふつうのファイルでないものを含んでいます（\(name)）。安全のため入れません。")
        case .copyFailed: String(localized: "拡張機能のファイルを写せませんでした。")
        case .limit: String(localized: "入れられる拡張機能は 200 個までです。")
        }
    }
}
