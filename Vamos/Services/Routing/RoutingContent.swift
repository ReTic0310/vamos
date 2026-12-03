import EventKit
import Foundation
import FoundationModels
import os

/// 外部リンクの振り分け（9.15）で、URL のほかに使う中身：動画の題名とチャンネル（oEmbed）、会議の予定（カレンダー）
@MainActor
final class RoutingContentFetcher {
    private let calendar: CalendarLookup
    /// カレンダーを使ってよいか（設定）
    var calendarEnabled: () -> Bool
    /// Cookie を送らない・残さない接続（ログインの情報をどこにも渡さない）
    private let session: URLSession
    private var cache: [String: RoutingFeatures.Content] = [:]
    private var order: [String] = []
    private let logger = Logger(subsystem: "Vamos", category: "SpaceRouter")

    init(calendar: CalendarLookup = CalendarLookup(), calendarEnabled: @escaping () -> Bool) {
        self.calendar = calendar
        self.calendarEnabled = calendarEnabled
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 1.2
        configuration.timeoutIntervalForResource = 1.5
        session = URLSession(configuration: configuration)
    }

    /// そのリンクの中身。分からなければ nil
    func content(for url: URL, at date: Date) async -> RoutingFeatures.Content? {
        if let code = RoutingFeatures.meetingCode(url) {
            guard calendarEnabled(), let event = await calendar.match(code: code, near: date) else { return nil }
            return RoutingFeatures.Content(title: event.title, event: event)
        }
        guard let endpoint = Self.oEmbedEndpoint(for: url) else { return nil }
        let key = url.absoluteString
        if let cached = cache[key] { return cached }
        do {
            let (data, response) = try await session.data(from: endpoint)
            guard (response as? HTTPURLResponse)?.statusCode == 200, data.count < 64 * 1024 else { return nil }
            guard let content = Self.parseOEmbed(data) else { return nil }
            remember(key, content)
            return content
        } catch {
            logger.debug("oEmbed を読めない：\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func remember(_ key: String, _ content: RoutingFeatures.Content) {
        if cache[key] == nil { order.append(key) }
        cache[key] = content
        if order.count > 200 { cache[order.removeFirst()] = nil }
    }

    /// 決まった oEmbed の窓口（YouTube と Vimeo）だけを使う
    nonisolated static func oEmbedEndpoint(for url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host()?.lowercased() else { return nil }
        let path = url.path
        let isYouTubeVideo: Bool
        switch host {
        case "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com":
            isYouTubeVideo = (path == "/watch" && URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "v" } == true)
                || path.hasPrefix("/shorts/") || path.hasPrefix("/live/")
        case "youtu.be":
            isYouTubeVideo = path.count > 1
        default:
            isYouTubeVideo = false
        }
        var components: URLComponents
        if isYouTubeVideo {
            components = URLComponents(string: "https://www.youtube.com/oembed")!
        } else if host == "vimeo.com" || host == "www.vimeo.com", path.dropFirst().allSatisfy(\.isNumber), path.count > 1 {
            components = URLComponents(string: "https://vimeo.com/api/oembed.json")!
        } else {
            return nil
        }
        components.queryItems = [URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "url", value: url.absoluteString)]
        return components.url
    }

    nonisolated static func parseOEmbed(_ data: Data) -> RoutingFeatures.Content? {
        struct OEmbed: Decodable {
            var title: String?
            var author_name: String?
            var author_url: String?
        }
        guard let value = try? JSONDecoder().decode(OEmbed.self, from: data), value.title != nil || value.author_name != nil else { return nil }
        return RoutingFeatures.Content(title: value.title.map { String($0.prefix(200)) },
                                       channel: RoutingFeatures.channelKey(authorURL: value.author_url, authorName: value.author_name),
                                       channelName: value.author_name.map { String($0.prefix(100)) })
    }
}

/// カレンダーの予定から、会議のリンクの予定を探す（読むだけ）。許可がなければ何もしない（ここから許可を求めるのは `requestAccess` だけ）。
/// 予定を探すのは裏のキューで行い、`timeout` を過ぎたら待たずに「なし」とする（カレンダーの同期が遅くても、リンクを開くメインを止めない）
@MainActor
final class CalendarLookup {
    private var store: EKEventStore?
    private let query = EventQuery()
    /// 予定を探すのを待つ上限
    static let timeout: Duration = .milliseconds(800)

    nonisolated static var isAuthorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    /// 設定で利用者が入れたときだけ呼ぶ（OS が許可を聞く）
    func requestAccess() async -> Bool {
        if Self.isAuthorized { return true }
        let store = self.store ?? EKEventStore()
        self.store = store
        return (try? await store.requestFullAccessToEvents()) ?? false
    }

    /// 会議のコードを、リンク・場所・メモに含む予定のうち、`date` にいちばん近いもの（前 12 時間から後 24 時間）
    func match(code: String, near date: Date, timeout: Duration = CalendarLookup.timeout) async -> RoutingFeatures.CalendarMatch? {
        guard Self.isAuthorized else { return nil }
        return await query.match(code: code, near: date, timeout: timeout)
    }
}

/// EventKit の問い合わせを、専用の直列キューだけで行う（EKEventStore はそのキューの中だけで触る）
private final class EventQuery: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Vamos.CalendarLookup", qos: .userInitiated)
    /// `queue` の中だけで使う
    private var store: EKEventStore?

    func match(code: String, near date: Date, timeout: Duration) async -> RoutingFeatures.CalendarMatch? {
        let answer = OSAllocatedUnfairLock<CheckedContinuation<RoutingFeatures.CalendarMatch?, Never>?>(initialState: nil)
        @Sendable func finish(_ value: RoutingFeatures.CalendarMatch?) {
            answer.withLock { continuation in
                continuation?.resume(returning: value)
                continuation = nil
            }
        }
        return await withCheckedContinuation { continuation in
            answer.withLock { $0 = continuation }
            queue.async { finish(self.search(code: code, near: date)) }
            Task {
                try? await Task.sleep(for: timeout)
                finish(nil)
            }
        }
    }

    private func search(code: String, near date: Date) -> RoutingFeatures.CalendarMatch? {
        let store = self.store ?? EKEventStore()
        self.store = store
        let predicate = store.predicateForEvents(withStart: date.addingTimeInterval(-12 * 3600), end: date.addingTimeInterval(24 * 3600), calendars: nil)
        let code = code.lowercased()
        let events = store.events(matching: predicate).filter { event in
            [event.url?.absoluteString, event.location, event.notes].contains { $0?.lowercased().contains(code) == true }
        }
        guard let event = events.min(by: { abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date)) }) else { return nil }
        return RoutingFeatures.CalendarMatch(title: event.title ?? "", notes: String((event.notes ?? "").prefix(500)),
                                             calendarID: event.calendar.calendarIdentifier, account: event.calendar.source?.title ?? "")
    }
}

// MARK: - Apple Intelligence

/// 学習器が決めかねたときに、中身（題名・チャンネル・予定）から Space を選んでもらう相手（テストでは差し替える）
@MainActor
protocol RoutingAdvisor: AnyObject {
    /// - Returns: `spaces` の番号。決められなければ nil
    func pick(_ item: RoutingAdvisorItem, spaces: [RoutingAdvisorSpace]) async -> Int?
}

struct RoutingAdvisorItem: Sendable, Equatable {
    var site: String
    var title: String?
    var channel: String?
    var eventTitle: String?
    var eventNotes: String?
    var sourceApp: String?
}

struct RoutingAdvisorSpace: Sendable, Equatable {
    var name: String
    var profile: String
    /// その Space で開いているもの（題名かサイト）。保存したものではなく、その場のサイドバーから作る
    var examples: [String]
}

/// この Mac の Apple Intelligence（オンデバイスのモデル。中身は外へ出ない）
@MainActor
final class AppleIntelligenceAdvisor: RoutingAdvisor {
    nonisolated static var isAvailable: Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    func pick(_ item: RoutingAdvisorItem, spaces: [RoutingAdvisorSpace]) async -> Int? {
        guard Self.isAvailable, spaces.count >= 2 else { return nil }
        // 名前が同じ Space があっても区別できるように番号を付ける
        let choices = spaces.enumerated().map { "\($0.offset + 1). \($0.element.name)" }
        do {
            // 先に短い理由を書かせてから選ばせる（いきなり選ばせると、中身によらず同じ番号に寄った。実測）
            let root = DynamicGenerationSchema(name: "Routing", properties: [
                .init(name: "reason", description: "リンクの内容が、どの Space のよく開いているものと似ているか（1 文）",
                      schema: DynamicGenerationSchema(type: String.self)),
                .init(name: "space", description: "開く Space", schema: DynamicGenerationSchema(name: "Space", anyOf: choices)),
            ])
            let schema = try GenerationSchema(root: root, dependencies: [])
            let session = LanguageModelSession(instructions: """
            あなたはブラウザの振り分け係です。ほかのアプリから開いたリンクを、どの Space で開くかを 1 つ選びます。\
            Space はそれぞれ別のアカウント・用途（趣味・仕事など）です。リンクの内容がいちばん合う Space を選んでください。
            """)
            let answer = try await session.respond(to: Self.prompt(item, spaces: spaces, choices: choices), schema: schema,
                                                   options: GenerationOptions(sampling: .greedy))
            let text = try answer.content.value(String.self, forProperty: "space")
            return choices.firstIndex(of: text)
        } catch {
            return nil
        }
    }

    nonisolated static func prompt(_ item: RoutingAdvisorItem, spaces: [RoutingAdvisorSpace], choices: [String]) -> String {
        var lines = ["Space の一覧："]
        for (choice, space) in zip(choices, spaces) {
            let examples = space.examples.prefix(10).joined(separator: "、")
            lines.append("- \(choice)（プロファイル：\(space.profile)）\(examples.isEmpty ? "" : "：よく開いているもの：\(examples)")")
        }
        lines.append("")
        lines.append("開くリンク：")
        lines.append("- サイト：\(item.site)")
        if let title = item.title, !title.isEmpty { lines.append("- 題名：\(title)") }
        if let channel = item.channel, !channel.isEmpty { lines.append("- チャンネル：\(channel)") }
        if let event = item.eventTitle, !event.isEmpty { lines.append("- 会議の予定：\(event)") }
        if let notes = item.eventNotes, !notes.isEmpty { lines.append("- 予定のメモ：\(notes.prefix(300))") }
        if let source = item.sourceApp, !source.isEmpty { lines.append("- 送り元のアプリ：\(source)") }
        return lines.joined(separator: "\n")
    }
}
