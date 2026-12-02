import XCTest

// キー入力の回帰を防ぐ UI テスト（14 章）。機能の実装に合わせて足していく。
final class KeyboardUITests: XCTestCase {
    @MainActor
    func test_CmdWはウィンドウを閉じない() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.windows.firstMatch.exists)
        XCTAssertEqual(app.state, .runningForeground)
    }
}
