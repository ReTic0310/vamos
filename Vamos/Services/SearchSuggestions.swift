import Foundation

/// 検索候補の取得（9.3、N-08）。Cookie を付けず、どのプロファイルのデータストアも使わない通信で取る。
/// 1.2 秒で打ち切り、失敗したら候補なし。送るのは入力中の文字だけ
@MainActor
final class SearchSuggestions {
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 1.2
        configuration.timeoutIntervalForResource = 1.2
        return URLSession(configuration: configuration)
    }()
    /// 古い入力に対する結果を捨てるための世代番号
    private var generation = 0
    private var task: Task<Void, Never>?

    /// 入力から 35ms 待ってから集め始める
    func fetch(_ input: String, engine: SearchEngine, completion: @escaping ([String]) -> Void) {
        generation += 1
        let current = generation
        task?.cancel()
        let input = input.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty, let url = CommandBarModel.suggestURL(for: input, engine: engine) else { return completion([]) }
        task = Task { [session] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled else { return }
            let data = try? await session.data(from: url).0
            guard !Task.isCancelled, current == self.generation else { return }
            completion(data.map(CommandBarModel.parseSuggestions) ?? [])
        }
    }

    func cancel() {
        generation += 1
        task?.cancel()
    }
}
