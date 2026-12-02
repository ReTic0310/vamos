import Foundation

/// アプリの唯一の状態（6.1、6.3）。
/// 状態を変えるのはこのクラスのメソッドだけとし、UI は `state` を読むだけにする。
@MainActor
final class Browser {
    private(set) var state: BrowserState

    init(state: BrowserState) {
        self.state = state.repaired()
    }

    var activeSpace: Space {
        // repaired() により activeSpaceID は必ずどれかの Space を指す
        state.spaces.first { $0.id == state.activeSpaceID } ?? state.spaces[0]
    }
}
