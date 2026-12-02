import Foundation
import WebKit
import os

/// 広告ブロック（F-18、9.10）。同梱した規則をリストの版ごとに 1 回だけコンパイルし、以後は WebKit の保存から読む。
/// サイト単位で切るときは、そのタブの WKUserContentController からリストを外す。
/// （WebKit はリストごとに別々に規則を当てるので、`ignore-previous-rules` は同じリストの中でしか効かない。例外だけの小さなリストを後ろに足しても、ほかのリストの規則は消えない）
@MainActor
final class ContentBlocker {
    struct Manifest: Codable, Sendable {
        struct List: Codable, Sendable {
            var name: String
            var version: String
            var rules: Int
            var discarded: Int
        }
        var converter: Int
        var lists: [List]
    }

    static let identifierPrefix = "vamos."

    private(set) var ruleLists: [WKContentRuleList] = []
    private(set) var manifest: Manifest?
    /// コンパイルが終わった（開いているタブにも当てる）
    var onReady: (() -> Void)?
    /// 各 WKUserContentController に今リストを付けているか。ページが開く窓は開いた元と共有するので、タブではなくこちらで覚える
    private let applied = NSMapTable<WKUserContentController, NSNumber>.weakToStrongObjects()
    private let logger = Logger(subsystem: "Vamos", category: "Blocker")

    /// 同梱のリストを読む。なければコンパイルし、古い版を消す
    func load(bundle: Bundle = .main, store: WKContentRuleListStore? = nil) async {
        guard let store = store ?? WKContentRuleListStore.default(),
              let url = Self.overrideURL(name: "blocker-manifest") ?? bundle.url(forResource: "blocker-manifest", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else {
            logger.error("広告ブロックのリストが見つからない")
            return
        }
        self.manifest = manifest
        var lists: [WKContentRuleList] = []
        var wanted: Set<String> = []
        for list in manifest.lists {
            let id = Self.identifier(list, converter: manifest.converter)
            wanted.insert(id)
            if let existing = try? await store.contentRuleList(forIdentifier: id) {
                lists.append(existing)
                continue
            }
            guard let file = Self.overrideURL(name: list.name) ?? bundle.url(forResource: list.name, withExtension: "json"),
                  let json = try? String(contentsOf: file, encoding: .utf8) else {
                logger.error("規則のファイルがない：\(list.name, privacy: .public)")
                continue
            }
            let start = Date()
            do {
                if let compiled = try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json) {
                    lists.append(compiled)
                    logger.notice("コンパイルした：\(id, privacy: .public)（\(Date().timeIntervalSince(start), format: .fixed(precision: 1)) 秒）")
                }
            } catch {
                // 1 つでも受け付けない規則があるとリスト全体が失敗する。そのリストは使わずに続ける
                logger.error("コンパイルできない：\(id, privacy: .public) \(String(describing: error), privacy: .public)")
            }
        }
        for id in await store.availableIdentifiers() ?? [] where id.hasPrefix(Self.identifierPrefix) && !wanted.contains(id) {
            try? await store.removeContentRuleList(forIdentifier: id)
        }
        ruleLists = lists
        onReady?()
    }

    /// UI テストの起動（`-VamosUITest`）でだけ、コンテナの tmp/VamosBlockerOverride/ に置いた規則を使う（壊す規則を絞り込むため）
    private static func overrideURL(name: String) -> URL? {
        guard StateStore.isUITest else { return nil }
        let url = FileManager.default.temporaryDirectory.appending(path: "VamosBlockerOverride/\(name).json")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func identifier(_ list: Manifest.List, converter: Int) -> String {
        "\(identifierPrefix)\(list.name).\(list.version).c\(converter)"
    }

    /// 付けるか外すか。変わらないときは何もしない（ページを移るたびに WebKit へ送り直さない）
    func apply(to controller: WKUserContentController, enabled: Bool) {
        let want = enabled && !ruleLists.isEmpty
        guard applied.object(forKey: controller)?.boolValue != want else { return }
        if want {
            ruleLists.forEach(controller.add)
        } else {
            controller.removeAllContentRuleLists()
        }
        // 規則で消せない広告のスクリプトも一緒に付け外す。1 つずつは外せないので、ほかのスクリプトを付け直す
        let others = controller.userScripts.filter { !AdScriptlets.isOurs($0) }
        controller.removeAllUserScripts()
        others.forEach(controller.addUserScript)
        if want { AdScriptlets.userScripts.forEach(controller.addUserScript) }
        applied.setObject(NSNumber(value: want), forKey: controller)
    }

    func isApplied(to controller: WKUserContentController) -> Bool {
        applied.object(forKey: controller)?.boolValue ?? false
    }

    // MARK: - サイト単位の例外

    /// 例外に入れる形：小文字、先頭の www. を除く
    nonisolated static func exceptionHost(_ host: String?) -> String? {
        guard var host = host?.lowercased(), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// 例外のホストか、そのサブドメインか
    nonisolated static func isException(_ host: String?, in exceptions: [String]) -> Bool {
        guard let host = exceptionHost(host) else { return false }
        return exceptions.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
