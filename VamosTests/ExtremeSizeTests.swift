import Foundation
import Testing
@testable import Vamos

extension HeavyDataTests {
    /// 極端な大きさ（13 章、11.1）：1 万のタブ、2,000 のフォルダ（深い入れ子を含む）、100 の Space、64 KB の URL と題名、
    /// 絵文字・右から左の文字・NUL を含む名前。落ちず、保存が正しく、読み書きの時間を記録する
    @MainActor
    final class ExtremeSizeTests {
        let directory: URL

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "VamosExtreme-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        deinit { removeTree(directory) }

        static let oddNames = ["👨‍👩‍👧‍👦🏳️‍🌈", "مرحبا بالعالم", "a\u{0}b\u{0}", "\u{202E}gnp.exe", "\u{FEFF}\u{200B}", "𠮷野家", "\n\t\r", "\\\"/"]

        private func huge() -> BrowserState {
            var state = BrowserState.initial()
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let long = String(repeating: "長", count: 64 << 10 / 3)
            let longURL = URL(string: "https://example.com/?" + String(repeating: "q", count: 64 << 10))!
            var n = 0
            func tab(saved: Bool) -> Tab {
                n += 1
                let name = Self.oddNames[n % Self.oddNames.count]
                let url = n % 1000 == 0 ? longURL : URL(string: "https://site\(n).example/\(n)")!
                return Tab(id: UUID(), url: url, title: n % 1000 == 1 ? long : "\(name) \(n)", customTitle: n % 7 == 0 ? name : nil,
                           savedURL: saved ? url : nil, lastActiveAt: date)
            }
            state.spaces = (0..<100).map { s in
                Space(id: UUID(), name: Self.oddNames[s % Self.oddNames.count] + "\(s)", color: SpaceColor.swatches[s % 8], profileID: state.profiles[0].id,
                      pinned: [], tabs: [], selectedTabID: nil, split: nil)
            }
            state.activeSpaceID = state.spaces[0].id
            for s in 0..<100 {
                state.spaces[s].tabs = (0..<80).map { _ in tab(saved: false) }
                // 20 個ずつ並んだフォルダ（計 2,000）
                state.spaces[s].pinned = (0..<20).map { _ in .folder(Folder(id: UUID(), name: Self.oddNames[n % 8], isOpen: n % 2 == 0, children: [.tab(tab(saved: true))])) }
            }
            // 2,000 段の入れ子（読み込みで上限までほどく）
            var node = Node.tab(tab(saved: true))
            for _ in 0..<2000 { node = .folder(Folder(id: UUID(), name: "深", isOpen: true, children: [node])) }
            state.spaces[1].pinned.append(node)
            state.profiles[0].favorites = (0..<50).map { _ in tab(saved: true) }
            return state
        }

        private func time(_ body: () throws -> Void) rethrows -> Double {
            let start = ContinuousClock.now
            try body()
            let d = ContinuousClock.now - start
            return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        }

        @Test(.timeLimit(.minutes(2))) func 極端な大きさでも落ちず_保存して読み直すと一致する() async throws {
            var state = BrowserState.initial()
            let build = time { state = Browser(state: huge()).state }
            #expect(state.spaces[1].pinned.folderDepth == Folder.maxDepth)
            let tabs = state.fuzzAllTabs.count
            #expect(tabs > 10_000)

            await Task.yield()
            let store = StateStore(directory: directory)
            var data = Data()
            let encode = try time { data = try StateCoding.encoder().encode(state) }
            let save = time { store.saveNow(state) }
            var loaded = StateStore.LoadResult(state: .initial(), notice: nil)
            let load = time { loaded = StateStore(directory: directory).load() }
            #expect(loaded.notice == nil)
            #expect(loaded.state == state)
            // 名前の NUL や絵文字もそのまま
            #expect(loaded.state.spaces.map(\.name) == state.spaces.map(\.name))

            await Task.yield()
            // 大きな状態の上の操作
            let browser = Browser(state: loaded.state)
            let ops = time {
                for _ in 0..<50 {
                    let id = browser.activeSpace.tabs[0].id
                    browser.selectTab(id)
                    browser.togglePin(id)
                }
                browser.closeTab(browser.activeSpace.tabs[0].id)
            }
            var lines = ["— 極端な大きさ —",
                         "タブ \(tabs)、フォルダ \(state.fuzzAllFolders.count)、Space \(state.spaces.count)、state.json \(data.count / 1024) KB",
                         String(format: "読み込み時の修復 %.0f ms、エンコード %.0f ms、保存（確かめ・写し・控えを含む）%.0f ms、読み込み %.0f ms、操作 51 回 %.0f ms",
                                build, encode, save, load, ops)]
            // 同じ時間の 2 回目の保存（世代の控えは作らない）
            let second = time { store.saveNow(browser.state) }
            lines.append(String(format: "2 回目の保存 %.0f ms", second))
            // ふつうの大きさ（タブ 40 ほど）の保存：ディスクまで届ける分の時間
            let normal = CorruptionMatrixTests.richState()
            let small = StateStore(directory: directory.appending(path: "small"))
            small.saveNow(normal)
            let times = (0..<10).map { i -> Double in
                var s = normal
                s.spaces[0].name = "\(i)"
                return time { small.saveNow(s) }
            }
            lines.append(String(format: "ふつうの大きさ（%d KB）の保存 中央値 %.1f ms", (try StateCoding.encoder().encode(normal)).count / 1024, times.sorted()[5]))
            ModelFuzzTests.report(lines.joined(separator: "\n"))
        }
    }
}
