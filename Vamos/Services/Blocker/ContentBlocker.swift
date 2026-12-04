import Foundation
import ObjectiveC
import WebKit
import os

/// 広告ブロック（F-18、9.10）。WebKit の規則（WKContentRuleList）で通信と要素を止め、ページの世界のスクリプト
/// （ScriptletLibrary）で、規則では消せない広告を消し、止めたことをページから見えにくくする。
/// 規則は一式ごとに 1 回だけコンパイルし、以後は WebKit の保存から読む。一式は同梱の版か、自動更新（BlockerUpdater）が作った版。
/// サイト単位で切るときは、そのタブの WKUserContentController からリストとスクリプトを外す。
/// （WebKit はリストごとに別々に規則を当てるので、`ignore-previous-rules` は同じリストの中でしか効かない。例外だけの小さなリストを後ろに足しても、ほかのリストの規則は消えない）
@MainActor
final class ContentBlocker {
    /// WebKit の保存（`WKContentRuleListStore.default()`）でのリストの名前の頭。Debug と Release は同じバンドル ID で
    /// 同じ保存を使うので、Debug は別の頭にして、互いのリストを消さない（13 章）
    #if DEBUG
    static let identifierPrefix = "vamos.debug."
    #else
    static let identifierPrefix = "vamos."
    #endif
    /// Debug の頭（Release の頭 `vamos.` は Debug の頭を含むので、Release の片付けでは除く）
    static let debugPrefix = "vamos.debug."

    /// この版のビルドが作ったリストか（片付けで消してよいのは、これだけ）
    static func isOwnIdentifier(_ id: String) -> Bool {
        guard id.hasPrefix(identifierPrefix) else { return false }
        return identifierPrefix == debugPrefix || !id.hasPrefix(debugPrefix)
    }

    /// 1 つのタブで覚えておくホストの数（その数だけのホストのスクリプトを、1 つのスクリプトにまとめて入れる）
    static let hostLimit = 6

    private(set) var ruleLists: [WKContentRuleList] = []
    private(set) var manifest: BlockerManifest?
    private(set) var scriptlets = ScriptletIndex()
    /// 一式を入れ替えるたびに増える。付けているタブは、次に触れたときに付け直す
    private(set) var generation = 0
    /// コンパイルが終わった・一式を入れ替えた（開いているタブにも当てる）
    var onReady: (() -> Void)?
    /// 広告ブロックを使うか（設定。9.10）。切ると、どのタブにも付けず、リストの自動更新も止める。
    /// ふだんとプライベートの実行環境で 1 つを共有するので、変わったら知らせ（`enabledChanged`）で両方に付け外しさせる
    var isEnabled = true {
        didSet {
            guard isEnabled != oldValue else { return }
            if !isEnabled { stopAutoUpdate() }
            NotificationCenter.default.post(name: Self.enabledChanged, object: self)
        }
    }
    static let enabledChanged = Notification.Name("VamosContentBlockerEnabledChanged")
    /// 自動更新。置き場所を渡さないとき（テスト）は使わない
    let updater: BlockerUpdater?
    private var store: WKContentRuleListStore?
    private var timer: Timer?

    /// 各 WKUserContentController に今付けているもの。ページが開く窓は開いた元と共有するので、タブではなくこちらで覚える。
    /// WKUserContentController に関連付けて持つ（WebView を閉じたら一緒に消える。弱いキーの NSMapTable は、キーが消えても値を
    /// すぐには手放さず、閉じたタブの分が溜まる）
    private final class Applied {
        /// この記録を書いた ContentBlocker（ほかの ContentBlocker の記録は使わない）
        let owner: UUID
        var enabled = false
        var generation = -1
        /// スクリプトを入れたホスト（新しい順）
        var hosts: [String] = []
        /// このタブに付けた規則（拡張機能の規則は WebKit が同じところに付けるので、すべては外さない）
        var lists: [WKContentRuleList] = []
        init(owner: UUID) { self.owner = owner }
    }
    private let id = UUID()
    private static var appliedKey: UInt8 = 0

    private func applied(_ controller: WKUserContentController) -> Applied? {
        let state = withUnsafePointer(to: &Self.appliedKey) { objc_getAssociatedObject(controller, $0) } as? Applied
        return state?.owner == id ? state : nil
    }

    private func appliedCreating(_ controller: WKUserContentController) -> Applied {
        if let state = applied(controller) { return state }
        // ほかの ContentBlocker が付けた規則は外してから引き継ぐ
        let previous = withUnsafePointer(to: &Self.appliedKey) { objc_getAssociatedObject(controller, $0) } as? Applied
        previous?.lists.forEach(controller.remove)
        let state = Applied(owner: id)
        withUnsafePointer(to: &Self.appliedKey) { objc_setAssociatedObject(controller, $0, state, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
        return state
    }
    private let logger = Logger(subsystem: "Vamos", category: "Blocker")

    init(directory: URL? = nil) {
        updater = directory.map { BlockerUpdater(directory: $0) }
    }

    static func identifier(generation: String, part: String) -> String {
        "\(identifierPrefix)\(generation).\(part)"
    }

    // MARK: - 読み込み

    /// 前の更新で作った一式か、同梱の一式を読む。WebKit の保存になければコンパイルし、使わない古い一式を消す
    func load(bundle: Bundle = .main, store: WKContentRuleListStore? = nil) async {
        guard let store = store ?? WKContentRuleListStore.default() else { return }
        self.store = store
        let bundled = Self.bundledSet(bundle: bundle)
        var chosen: (manifest: BlockerManifest, lists: [WKContentRuleList], scriptlets: ScriptletIndex)?
        // 更新した一式が、同梱の版より新しく、変換の決まりも同じで、WebKit の保存に揃っていれば使う
        if let current = updater?.currentSet(), current.manifest.converter == FilterConverter.version,
           (current.manifest.built ?? .distantPast) >= (bundled?.manifest.built ?? .distantPast) {
            var lists: [WKContentRuleList] = []
            for part in current.manifest.parts {
                guard let list = try? await store.contentRuleList(forIdentifier: Self.identifier(generation: current.manifest.generation, part: part)) else { break }
                lists.append(list)
            }
            if lists.count == current.manifest.parts.count {
                chosen = (current.manifest, lists, current.scriptlets)
            } else {
                // 保存から消えていた。次の確認で元のリストから作り直す
                updater?.invalidate()
            }
        }
        if chosen == nil, let bundled {
            var lists: [WKContentRuleList] = []
            for part in bundled.manifest.parts {
                let id = Self.identifier(generation: bundled.manifest.generation, part: part)
                if let existing = try? await store.contentRuleList(forIdentifier: id) {
                    lists.append(existing)
                    continue
                }
                guard let file = Self.overrideURL(name: part) ?? bundle.url(forResource: part, withExtension: "json"),
                      let json = try? String(contentsOf: file, encoding: .utf8) else {
                    logger.error("規則のファイルがない：\(part, privacy: .public)")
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
            chosen = (bundled.manifest, lists, bundled.scriptlets)
        }
        guard let chosen else {
            logger.error("広告ブロックのリストが見つからない")
            return
        }
        install(chosen.manifest, chosen.lists, chosen.scriptlets)
    }

    /// 同梱の一式（目録と索引）
    static func bundledSet(bundle: Bundle = .main) -> (manifest: BlockerManifest, scriptlets: ScriptletIndex)? {
        guard let url = overrideURL(name: "blocker-manifest") ?? bundle.url(forResource: "blocker-manifest", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifest = try? decoder.decode(BlockerManifest.self, from: data) else { return nil }
        let scriptlets = (overrideURL(name: BlockerManifest.scriptletFile) ?? bundle.url(forResource: BlockerManifest.scriptletFile, withExtension: "json"))
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(ScriptletIndex.self, from: $0) }
            .flatMap { $0.isValid ? $0 : nil } ?? ScriptletIndex()
        return (manifest, scriptlets)
    }

    /// 一式を入れ替え、使わなくなった一式を WebKit の保存から消す
    private func install(_ manifest: BlockerManifest, _ lists: [WKContentRuleList], _ index: ScriptletIndex) {
        self.manifest = manifest
        ruleLists = lists
        scriptlets = index
        generation += 1
        let keep = Set(manifest.parts.map { Self.identifier(generation: manifest.generation, part: $0) })
        if let store {
            Task {
                for id in await store.availableIdentifiers() ?? [] where Self.isOwnIdentifier(id) && !keep.contains(id) {
                    try? await store.removeContentRuleList(forIdentifier: id)
                }
            }
        }
        onReady?()
    }

    /// UI テストの起動（`-VamosUITest`）でだけ、コンテナの tmp/VamosBlockerOverride/ に置いた規則を使う（壊す規則を絞り込むため）
    private static func overrideURL(name: String) -> URL? {
        guard StateStore.isUITest else { return nil }
        let url = FileManager.default.temporaryDirectory.appending(path: "VamosBlockerOverride/\(name).json")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - 自動更新

    /// 起動の少しあとに 1 回、以後は数時間ごとに「1 日たったか」を確かめる（たっていなければ何もしない）
    func startAutoUpdate(delay: TimeInterval = 30) {
        guard isEnabled, updater != nil, timer == nil else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard self?.isEnabled == true else { return }
            await self?.updateLists(force: false)
        }
        let timer = Timer(timeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { if self?.isEnabled == true { await self?.updateLists(force: false) } } }
        }
        timer.tolerance = 60 * 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stopAutoUpdate() {
        timer?.invalidate()
        timer = nil
    }

    /// リストを取り直し、変わっていれば作り直して入れ替える。「今すぐ更新」は `force`
    @discardableResult
    func updateLists(force: Bool) async -> BlockerUpdater.Outcome {
        guard let updater, let store = store ?? WKContentRuleListStore.default() else { return .skipped }
        self.store = store
        // 同梱の版を使っているとき（更新した一式がまだない・壊れた）は、変わっていなくても作る
        let rebuild = manifest.map { !$0.generation.hasPrefix("u") } ?? true
        return await updater.update(force: force, rebuild: rebuild, store: store) { [weak self] manifest, lists, index in
            self?.install(manifest, lists, index)
        }
    }

    // MARK: - タブへの付け外し

    /// 付けるか外すか。`host` は一番上のページのホスト（そのホストのスクリプトも入れる）。
    /// 変わらないときは何もしない（ページを移るたびに WebKit へ送り直さない）
    func apply(to controller: WKUserContentController, enabled: Bool, host: String? = nil) {
        let want = enabled && !ruleLists.isEmpty
        let state = appliedCreating(controller)
        var hostsChanged = false
        if want, let host = host?.lowercased(), !host.isEmpty { hostsChanged = remember(host, in: state) }
        guard state.enabled != want || state.generation != generation || (want && hostsChanged) else { return }
        if state.enabled != want || state.generation != generation {
            state.lists.forEach(controller.remove)
            state.lists = want ? ruleLists : []
            state.lists.forEach(controller.add)
        }
        state.enabled = want
        state.generation = generation
        installScripts(controller, state)
    }

    /// iframe のページを開くとき。そのホストのスクリプトがまだ入っていなければ足す
    func prepareFrame(_ controller: WKUserContentController, host: String?) {
        guard let state = applied(controller), state.enabled, state.generation == generation,
              let host = host?.lowercased(), !host.isEmpty, remember(host, in: state) else { return }
        installScripts(controller, state)
    }

    /// ホストを覚える。そのホスト専用のスクリプトがあり、まだ入れていなければ真（入れ直す）
    private func remember(_ host: String, in state: Applied) -> Bool {
        if let index = state.hosts.firstIndex(of: host) {
            state.hosts.remove(at: index)
            state.hosts.insert(host, at: 0)
            return false
        }
        guard scriptlets.calls(for: host) != scriptlets.genericCalls() || AdScriptlets.needsFallback(host) else { return false }
        state.hosts.insert(host, at: 0)
        if state.hosts.count > Self.hostLimit { state.hosts.removeLast() }
        return true
    }

    /// 1 つずつは外せないので、ほかのスクリプトを付け直してから、こちらのスクリプトを足す
    private func installScripts(_ controller: WKUserContentController, _ state: Applied) {
        let others = controller.userScripts.filter { !AdScriptlets.isOurs($0) }
        controller.removeAllUserScripts()
        others.forEach(controller.addUserScript)
        if state.enabled { controller.addUserScript(AdScriptlets.userScript(index: scriptlets, hosts: state.hosts)) }
    }

    func isApplied(to controller: WKUserContentController) -> Bool {
        applied(controller)?.enabled ?? false
    }

    /// 入れているスクリプトのホスト（テスト用）
    func scriptHosts(of controller: WKUserContentController) -> [String] {
        applied(controller)?.hosts ?? []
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
