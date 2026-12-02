import XCTest

// キー入力の回帰を防ぐ UI テスト（14 章、6.5）。
// アプリは -VamosUITest を付けて起動し、利用者の状態ではなく空の一時フォルダを使う
final class KeyboardUITests: XCTestCase {
    private var app: XCUIApplication!

    @MainActor
    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-VamosUITest"]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 10))
    }

    @MainActor
    override func tearDown() async throws {
        app.terminate()
    }

    @MainActor
    private var commandBar: XCUIElement { app.textFields["commandBar.field"] }

    /// ⌘T で about:blank のタブを開く
    @MainActor
    private func openBlankTab() {
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(commandBar.waitForExistence(timeout: 3))
        commandBar.typeText("about:blank\r")
        XCTAssertTrue(commandBar.waitForNonExistence(timeout: 3))
    }

    @MainActor
    private var tabRows: Int { app.outlines.firstMatch.cells.count }

    @MainActor
    func test_CmdWはタブだけを閉じてウィンドウとアプリは閉じない() {
        openBlankTab()
        openBlankTab()
        let before = tabRows
        app.typeKey("w", modifierFlags: .command)
        XCTAssertEqual(tabRows, before - 1)
        // タブがなくなっても、ウィンドウとアプリは残る
        app.typeKey("w", modifierFlags: .command)
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(app.windows.firstMatch.exists)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func test_コマンドバーを開いているときのCmdWはコマンドバーだけを閉じる() {
        openBlankTab()
        let before = tabRows
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(commandBar.waitForExistence(timeout: 3))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(commandBar.waitForNonExistence(timeout: 3))
        XCTAssertEqual(tabRows, before)
        XCTAssertTrue(app.windows.firstMatch.exists)
    }

    @MainActor
    func test_CmdTはページにフォーカスがあってもコマンドバーを開きすぐ入力できる() {
        openBlankTab()
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(commandBar.waitForExistence(timeout: 3))
        app.typeText("vamos")
        XCTAssertEqual(commandBar.value as? String, "vamos")
    }

    @MainActor
    func test_CmdCとCmdVはフォーカスのある欄に届く() {
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(commandBar.waitForExistence(timeout: 3))
        app.typeText("copy-me")
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("c", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertEqual(commandBar.value as? String ?? "", "")
        app.typeKey("v", modifierFlags: .command)
        XCTAssertEqual(commandBar.value as? String, "copy-me")
        app.typeKey("z", modifierFlags: .command)
        XCTAssertEqual(commandBar.value as? String ?? "", "")
    }

    @MainActor
    func test_CmdFでページ内検索の欄が開きEscで閉じる() {
        openBlankTab()
        app.typeKey("f", modifierFlags: .command)
        let find = app.textFields["findBar.field"]
        XCTAssertTrue(find.waitForExistence(timeout: 3))
        app.typeText("x")
        XCTAssertEqual(find.value as? String, "x")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(find.waitForNonExistence(timeout: 3))
    }
}
