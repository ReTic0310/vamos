import AppKit

/// メインメニュー。ショートカットの定義はここ 1 か所だけに置く（6.5、8.2）。
/// イベントの監視（addLocalMonitorForEvents）は使わない。
///
/// 動作はレスポンダチェーンに送るセレクタで指定する。受け取る相手がまだいない項目は、
/// AppKit が自動で無効にする。機能を実装したら、その相手に同名の `@objc` メソッドを置く。
@MainActor
enum MainMenu {
    static func make() -> NSMenu {
        let main = NSMenu()
        main.addItem(submenu(appMenu()))
        main.addItem(submenu(fileMenu()))
        main.addItem(submenu(editMenu()))
        main.addItem(submenu(viewMenu()))
        main.addItem(submenu(goMenu()))
        let window = windowMenu()
        main.addItem(submenu(window))
        NSApp.windowsMenu = window
        return main
    }

    /// 分割の ⌃⇧= と ⌃⇧−。macOS はメニューのショートカットを US 配列のキーの位置へ読み替えるので、
    /// JIS 配列では = が ⇧ と − のキーになり、メニューでは受けられない。キーの位置と文字の両方で見る（ウィンドウが先に問い合わせる）
    static func splitShortcut(_ event: NSEvent) -> Selector? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard mods == [.control, .shift] else { return nil }
        let character = event.charactersIgnoringModifiers ?? ""
        switch event.keyCode {
        case 24: return Selector(("toggleSplit:"))                                   // US の =、JIS の ^
        case 27: return character == "=" ? Selector(("toggleSplit:")) : Selector(("unsplit:")) // JIS の −（⇧ で =）、US の −
        default: return nil
        }
    }

    // MARK: - 各メニュー

    private static func appMenu() -> NSMenu {
        let menu = NSMenu(title: "Vamos")
        menu.addItem(standard("Vamos について", #selector(NSApplication.orderFrontStandardAboutPanel(_:))))
        menu.addItem(.separator())
        menu.addItem(item("設定…", "showSettings:", ","))
        menu.addItem(item("はじめの案内を表示", "showWelcome:"))
        menu.addItem(.separator())
        let services = NSMenu(title: "サービス")
        menu.addItem(submenu(services))
        NSApp.servicesMenu = services
        menu.addItem(.separator())
        menu.addItem(standard("Vamos を隠す", #selector(NSApplication.hide(_:)), "h"))
        menu.addItem(standard("ほかを隠す", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]))
        menu.addItem(standard("すべてを表示", #selector(NSApplication.unhideAllApplications(_:))))
        menu.addItem(.separator())
        menu.addItem(standard("Vamos を終了", #selector(NSApplication.terminate(_:)), "q"))
        return menu
    }

    private static func fileMenu() -> NSMenu {
        let menu = NSMenu(title: "ファイル")
        menu.addItem(item("新しいタブ", "newTab:", "t"))                                    // F-04
        menu.addItem(item("新しいウィンドウ", "newWindow:", "n"))                             // 9.16
        menu.addItem(item("新しいプライベートウィンドウ", "newPrivateWindow:", "n", [.command, .shift])) // 9.17
        menu.addItem(item("URL を編集", "editURL:", "l"))                                   // F-04
        menu.addItem(.separator())
        menu.addItem(item("タブを閉じる", "closeTab:", "w"))                                 // F-02
        menu.addItem(standard("ウィンドウを閉じる", #selector(NSWindow.performClose(_:)), "w", [.command, .shift])) // 9.16
        menu.addItem(item("閉じたタブを復元", "reopenClosedTab:", "t", [.command, .shift]))     // F-12
        menu.addItem(item("ピン留めを切り替え", "togglePin:", "d"))                           // F-02
        menu.addItem(item("新しいフォルダ", "newFolder:"))
        menu.addItem(.separator())
        menu.addItem(item("新しい Space…", "newSpace:"))                                    // F-03
        menu.addItem(item("テーマカラーを編集…", "editSpace:"))
        menu.addItem(.separator())
        menu.addItem(item("Chrome で開く", "openInChrome:", "o", [.command, .option]))       // F-09
        menu.addItem(item("Arc から取り込む…", "importFromArc:"))                            // F-06
        menu.addItem(.separator())
        menu.addItem(item("印刷…", "printPage:", "p"))                                      // F-01
        return menu
    }

    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: "編集")
        // ⌘Z・⌘C・⌘V・⌘X・⌘A は標準の項目とし、フォーカスのある欄（ページ内を含む）へ届ける
        menu.addItem(standard("取り消す", Selector(("undo:")), "z"))
        menu.addItem(standard("やり直す", Selector(("redo:")), "z", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(standard("カット", #selector(NSText.cut(_:)), "x"))
        menu.addItem(standard("コピー", #selector(NSText.copy(_:)), "c"))
        menu.addItem(standard("ペースト", #selector(NSText.paste(_:)), "v"))
        menu.addItem(standard("すべてを選択", #selector(NSText.selectAll(_:)), "a"))
        menu.addItem(.separator())
        menu.addItem(item("URL をコピー", "copyURL:", "c", [.command, .shift]))              // F-01
        menu.addItem(item("パスワードを自動入力", "autofillPassword:", "p", [.command, .shift])) // F-08（Apple パスワードのパネル）
        menu.addItem(item("パスワードを管理…", "showPasswords:"))                              // F-08（Vamos の保管庫）
        menu.addItem(.separator())
        let find = NSMenu(title: "検索")
        find.addItem(item("ページ内を検索…", "findInPage:", "f"))                           // F-17
        find.addItem(item("次を検索", "findNext:", "g"))
        find.addItem(item("前を検索", "findPrevious:", "g", [.command, .shift]))
        menu.addItem(submenu(find))
        return menu
    }

    private static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "表示")
        menu.addItem(item("サイドバーの固定を切り替え", "toggleSidebarPinned:", "s"))          // F-02
        menu.addItem(item("URL バーを常に表示", "toggleURLBarMode:", "s", [.command, .shift]))  // 10.2
        menu.addItem(.separator())
        menu.addItem(item("アーカイブを表示", "showArchive:"))                                  // ライブラリ
        menu.addItem(item("履歴を表示", "showHistory:", "y"))
        menu.addItem(item("ダウンロードを表示", "showDownloads:", "l", [.command, .option]))
        menu.addItem(.separator())
        menu.addItem(item("再読み込み", "reloadPage:", "r"))                                 // F-01
        menu.addItem(item("読み込みを中止", "stopLoading:", "."))
        menu.addItem(item("拡大", "zoomIn:", "+"))
        menu.addItem(item("縮小", "zoomOut:", "-"))
        menu.addItem(item("実寸", "actualSize:", "0"))
        menu.addItem(.separator())
        menu.addItem(item("このサイトで広告ブロックを切る", "toggleContentBlocker:"))            // F-18
        menu.addItem(item("直前のタブと並べる", "toggleSplit:", "=", [.control, .shift]))         // F-20
        // ⌃⇧− はキーだけ効かせる（分割中は上の項目が「分割を解く」になるので、同じ名前を 2 つ並べない）
        let unsplit = item("分割を解く", "unsplit:", "-", [.control, .shift])
        unsplit.isHidden = true
        unsplit.allowsKeyEquivalentWhenHidden = true
        menu.addItem(unsplit)
        menu.addItem(item("このページを翻訳", "translatePage:"))                               // F-21
        menu.addItem(item("このタブの音を消す", "toggleMute:", "m", [.control]))                // 音（Arc と同じ印）
        menu.addItem(item("Web インスペクタを開く", "showWebInspector:", "i", [.command, .option])) // 設定で入れたときだけ出す
        menu.addItem(.separator())
        menu.addItem(standard("フルスクリーンにする", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]))
        return menu
    }

    private static func goMenu() -> NSMenu {
        let menu = NSMenu(title: "移動")
        menu.addItem(item("戻る", "goBack:", "["))                                          // F-01
        menu.addItem(item("進む", "goForward:", "]"))
        menu.addItem(.separator())
        // ⌃Tab・⌃⇧Tab は最近使った順の切り替え（9.18）。キーはウィンドウが先に受け取り、ここは表示とメニューから選んだとき用
        menu.addItem(item("直前のタブ", "selectRecentTab:", "\t", [.control]))              // F-02
        menu.addItem(item("次のタブ", "selectNextTab:", arrow(NSDownArrowFunctionKey), [.command, .option]))
        menu.addItem(item("前のタブ", "selectPreviousTab:", arrow(NSUpArrowFunctionKey), [.command, .option]))
        for n in 1...9 {
            let tab = item("\(n) 番目のタブ", "selectTabAtIndex:", "\(n)")
            tab.tag = n
            menu.addItem(tab)
        }
        menu.addItem(.separator())
        menu.addItem(item("次の Space", "selectNextSpace:", arrow(NSRightArrowFunctionKey), [.command, .option])) // F-03
        menu.addItem(item("前の Space", "selectPreviousSpace:", arrow(NSLeftArrowFunctionKey), [.command, .option]))
        for n in 1...9 {
            let space = item("\(n) 番目の Space", "selectSpaceAtIndex:", "\(n)", [.control])
            space.tag = n
            menu.addItem(space)
        }
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: "ウインドウ")
        // ⌘W はタブを閉じるに使うため、ウィンドウを閉じるのは ⌘⇧W（ファイルのメニュー）
        menu.addItem(standard("しまう", #selector(NSWindow.performMiniaturize(_:)), "m"))
        menu.addItem(standard("拡大／縮小", #selector(NSWindow.performZoom(_:))))
        menu.addItem(.separator())
        menu.addItem(standard("すべてを手前に移動", #selector(NSApplication.arrangeInFront(_:))))
        return menu
    }

    // MARK: - 部品

    private static func standard(_ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        return item
    }

    /// Vamos 自身の動作。まだ受け取る相手のいない動作も、名前だけで書けるようにする
    private static func item(_ title: String, _ action: String, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command]) -> NSMenuItem {
        standard(title, Selector(action), key, modifiers)
    }

    private static func submenu(_ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    private static func arrow(_ key: Int) -> String {
        String(Character(UnicodeScalar(UInt16(key))!))
    }
}
