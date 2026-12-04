# Vamos のアーキテクチャ

2026-12-04 時点（main 3b8b3f9）のコードから起こした構成の記録。要件定義書（`docs/Vamos 要件定義書.md`）が「こうする」を書くのに対し、
この文書は「今こうなっている」を書く。主張にはすべて `ファイル:行` を添える。行番号は 3b8b3f9 のもの。
要件定義書と食い違うところは 6 章にまとめ、直す案は `docs/AUDIT-2026-12-04.md` に置く。

---

## 1. 全体像

```mermaid
flowchart TB
  subgraph App["App 層（起動・ウィンドウ・外から来るもの）"]
    AD[AppDelegate<br>App/AppDelegate.swift]
    AS[AppSession<br>App/AppSession.swift]
    WM[WindowManager<br>App/WindowManager.swift]
    PS[PrivateSession ×n<br>App/PrivateSession.swift]
    ELR[ExternalLinkRouting<br>App/ExternalLinkRouting.swift]
  end
  subgraph UI["UI 層（AppKit。設定だけ SwiftUI）"]
    MWC[MainWindowController ×n<br>UI/MainWindowController.swift]
    SET[SettingsWindowController / SettingsModel<br>UI/Settings/]
  end
  subgraph State["状態の層（WebKit に依存しない）"]
    B[Browser<br>State/Browser.swift]
    BS[(BrowserState 値型の木<br>State/BrowserState.swift)]
    WB[WindowBrowser ×n<br>State/WindowBrowser.swift]
    TD[TabDisplay<br>State/TabDisplay.swift]
  end
  subgraph Svc["サービス層"]
    TR[TabRuntime<br>Services/TabRuntime.swift]
    SS[StateStore]
    HS[HistoryStore]
    SR[SpaceRouter]
    FS[FaviconStore]
    PK[PasskeyService / PasskeyStore]
    PW[PasswordService / PasswordStore / PasswordSealer]
    NS[NotificationService]
    CB[ContentBlocker / BlockerUpdater]
    DM[DownloadManager]
    PT[PageTranslator]
    TT[TabThumbnails]
  end
  subgraph Web["Web 層"]
    TV[TabView ×タブ]
    VW[VamosWebView ×タブ]
  end
  AD --> AS
  AD --> WM
  AS --> B
  AS --> TR
  AS --> SS
  AS --> HS
  AS --> ELR
  ELR --> SR
  WM --> MWC
  WM --> PS
  PS --> B2[Browser（保存しない）]
  PS --> TR2[TabRuntime（privateFor:）]
  MWC --> WB --> B
  B --> BS
  B --> TD
  TR --> TV --> VW
  TR --> PK & PW & NS & CB & DM & PT & TT
  TR2 -. 共有 .-> PW & CB & DM
```

- `Browser` が唯一の状態の持ち主で、`BrowserState`（値型の木）だけが `state.json` に保存される（State/Browser.swift:3-5、State/BrowserState.swift:1-5）。
- `Browser` は WebKit に依存せず、WebView の生成・破棄などは `Browser.Event` で外へ頼む（State/Browser.swift:9-26）。受けるのは `AppSession.handle`（App/AppSession.swift:73-90）と `PrivateSession.handle`（App/PrivateSession.swift:34-46）。
- WebView を持つのは `TabRuntime` だけで、タブ ID → `TabView` の辞書を持つ（Services/TabRuntime.swift:11）。
- 要件定義書 6.1 は「サービスは互いを直接は呼ばず、`Browser` を介する」とするが、実際には `TabRuntime` がパスキー・パスワード・通知・広告ブロック・ダウンロード・翻訳・縮小画像のサービスを持ち（Services/TabRuntime.swift:22-36、130-141）、`ExternalLinkRouting` がパスワードとパスキーの保管庫を直接読む（App/ExternalLinkRouting.swift:371-381）。6 章を参照。

---

## 2. 構成要素と持ち主

### 2.1 起動の順序

```mermaid
sequenceDiagram
  participant OS as macOS
  participant AD as AppDelegate
  participant L as InstanceLock
  participant AS as AppSession
  participant WM as WindowManager
  OS->>AD: applicationWillFinishLaunching
  AD->>AD: GetURL の Apple Event の受け口を登録（AppDelegate.swift:37-41）
  OS->>AD: applicationDidFinishLaunching
  AD->>AD: MainMenu.make()（:51）
  AD->>L: 保存場所の鍵（:54-65。-VamosRelaunch なら裏で 120 秒まで待つ）
  AD->>AD: 新しい版のデータなら知らせて終了（:87-94）
  AD->>AS: AppSession(directory:)（:96）
  AS->>AS: StateStore.load → Browser → TabRuntime → HistoryStore → SpaceRouter（AppSession.swift:22-35）
  AD->>AD: passwords.recoverFromKeychain（:99-104）
  AD->>WM: FaviconStore・WindowManager（:106-108）
  AD->>AD: 振り分けの中身取得と Apple Intelligence（:110-114）
  AD->>AD: 広告ブロックの load と自動更新（:119-122）、自動アンロード（:124）
  AD->>AD: 自動アーカイブの 10 分ごとのループ（:136-141）
  AD->>WM: restoreWindows（:143）
  AD->>AD: はじめの案内・保留した URL・起動時の知らせ（:146-158）
  AD->>AD: スリープの見張り・WebKit の更新の見張り（:160-167）
```

### 2.2 持ち主の一覧

| 部品 | 持ち主（強参照） | 数 | 主な責務 | 根拠 |
| --- | --- | --- | --- | --- |
| `AppDelegate` | `NSApplication`（`@main`） | 1 | 起動・終了・Apple Event・Arc の取り込み・設定ウィンドウ | App/AppDelegate.swift:4-33 |
| `InstanceLock` | `AppDelegate.instanceLock` | 1 | 同じ保存場所を 2 つの Vamos が開かない（`flock`） | App/AppDelegate.swift:23、Services/DurableFile.swift:193-231 |
| `AppSession` | `AppDelegate.session` | 1 | StateStore・Browser・TabRuntime・HistoryStore・ExternalLinkRouting を組み立て、Browser の Event を配る | App/AppSession.swift:6-71 |
| `StateStore` | `AppSession.store` | 1 | `state.json` 一式の読み書き | Services/StateStore.swift:13 |
| `Browser` | `AppSession.browser` | 1（＋プライベートごとに 1） | 状態の唯一の持ち主。変更はメソッドだけ | State/Browser.swift:3-7 |
| `TabDisplay` | `Browser.display` | Browser ごとに 1 | 同じタブを複数のウィンドウが選んだとき、本物を載せるウィンドウ | State/Browser.swift:46、State/TabDisplay.swift:11 |
| `TabRuntime` | `AppSession.runtime` | 1（＋プライベートごとに 1） | WebView の生成・保持・破棄、WebKit の委譲先 | Services/TabRuntime.swift:8、App/AppSession.swift:28 |
| `TabView` / `VamosWebView` | `TabRuntime.views` | 読み込み済みのタブごと | 1 タブの表示・確認（PromptView）・失敗の表示 | Services/TabRuntime.swift:11、Web/TabView.swift:7、Web/VamosWebView.swift:7 |
| `HistoryStore` | `AppSession.history` | 1 | 履歴のメモリ上の写しと SQLite | App/AppSession.swift:30、Services/HistoryStore.swift:42 |
| `ExternalLinkRouting` / `SpaceRouter` | `AppSession.routing` | 1 | 外部リンクの振り分けと学習、`routing.json` | App/AppSession.swift:35 |
| `WindowManager` | `AppDelegate.windows` | 1 | ウィンドウの一覧、TabRuntime の知らせをウィンドウへ配る | App/WindowManager.swift:7-43 |
| `MainWindowController` | `WindowManager.controllers` | ウィンドウごと | 1 枚のウィンドウの UI すべて | App/WindowManager.swift:10、UI/MainWindowController.swift:71 |
| `WindowBrowser` | `MainWindowController.browser` | ウィンドウごと | そのウィンドウから見た Browser（読むときは投影、変えるときは先に今のウィンドウにする） | State/WindowBrowser.swift:3-31 |
| `PrivateSession` | `WindowManager.privateSessions` | プライベートウィンドウごと | 専用の Browser（保存しない）と `TabRuntime(privateFor:)` | App/WindowManager.swift:11、116-131、App/PrivateSession.swift:8-30 |
| `FaviconStore` | `AppDelegate.favicons`／`PrivateSession.favicons` | 1＋プライベートごと | アイコンの取得と `icons/` | App/AppDelegate.swift:106、App/PrivateSession.swift:23 |
| `SettingsWindowController` / `SettingsModel` | `AppDelegate.settings` | 1（初めて開いたとき） | 設定の画面（SwiftUI） | App/AppDelegate.swift:227-234 |
| `PasskeyService`・`PasswordService`・`NotificationService`・`PageTranslator`・`ContentBlocker`・`DownloadManager`・`TabThumbnails` | `TabRuntime` | TabRuntime ごと（プライベートは一部共有） | 各機能 | Services/TabRuntime.swift:22-36、130-141、157-182 |

### 2.3 AppDelegate

- `main()` で `NSApplication` に自分を渡して走らせる（App/AppDelegate.swift:28-33）。単体テストの宿主として起動したときは何もしない（:38、:49）。
- 外から来る URL は 2 つの入口がある。起動前に登録する GetURL の Apple Event の受け口（:37-45。送り元のバンドル ID を読むため）と、AppKit の `application(_:open:)`（:424-427）。どちらも `receive` で http・https だけに絞り（:429-438）、起動途中なら `pendingURLs` に貯めて起動後に開く（:148-152）。
- 終了とスリープの前に `AppSession.saveEverything()` を同期で呼ぶ（:208-224）。
- Web エンジンの更新を見つけたら再起動を勧め、`-VamosRelaunch` を付けて自分を起動し直す（:171-205）。新しい方は前の方の鍵が外れるのを裏で待つ（:56-65、Services/DurableFile.swift:222-224）。
- Arc の取り込み（F-06）の流れはここにある（:268-373）。

### 2.4 AppSession

- `StateStore.load()` → `Browser(state:)` → `TabRuntime` → `HistoryStore` → `SpaceRouter`／`ExternalLinkRouting` の順に作る（App/AppSession.swift:22-35）。
- 状態を控えや空から始めたとき、または読めなかった状態のファイルを脇に残しているあいだは、今の状態にないタブの記録（`tabs/*.state`）を消さない（:27-29）。
- 持ち主のプロファイルがないパスキー・パスワードを、メモリの上だけで先頭のプロファイルに付け替える（:42-46）。
- `Browser.persist` を `StateStore.scheduleSave` につなぐ（:67）。プライベートの Browser はつながない（App/PrivateSession.swift:28）。
- 履歴の記録は `TabRuntime.onCommit`／`onTitleChange` から（:49-58）。

### 2.5 Browser・BrowserState・WindowBrowser

- `BrowserState` は `Codable` の値型の木。版は 2（State/BrowserState.swift:7-28）。
- 変更のたびに `commit()` が分割の整理・ほかのウィンドウとの突き合わせ・選択から外れたタブの時刻の記録・保存の依頼・`.changed` を行う（State/Browser.swift:341-347）。
- 複数ウィンドウ（F-24）は「今のウィンドウ（`focusedWindowID`）の見え方は従来の項目（`activeSpaceID`・`Space.selectedTabID`・`Space.split`・設定のサイドバーと URL バー）に、ほかのウィンドウの見え方は `windows` に持つ」形（State/BrowserState.swift:14-16、25-27）。ウィンドウを替えるたびに値を入れ替える（State/Browser.swift:360-372、482-485）。
- 別のウィンドウで操作するときは `perform(in:)` で一時的に今のウィンドウを替える（State/Browser.swift:413-419）。`WindowBrowser` は読むときに状態を丸ごと投影した写しを作り、版ごとに覚える（State/WindowBrowser.swift:18-25）。
- 保存しない実行時の印：`openers`（開いた元）、`visited`・`visitedByWindow`（⌃Tab の並び）、`transientZoom`（プライベートの拡大率）、`heldTabIDs`（自動アーカイブの時刻の記録用）（State/Browser.swift:39-50）。

### 2.6 TabRuntime・TabView・VamosWebView

- `view(for:)` が WebView を作り、保存した `interactionState` を戻すか URL を読み込む（Services/TabRuntime.swift:213-245）。戻したら `tabs/<ID>.state` を消す（:232）。
- 設定は `WebViewSettings.configuration`（Web/VamosWebView.swift:172-181）。スクリプトの置き場はタブごとに作り、共有しない（:183-217）。ページが開く窓も新しい置き場にする（Services/TabRuntime.swift:1228）。
- WebKit の委譲（WKNavigationDelegate・WKUIDelegate・非公開の委譲）はすべて `TabRuntime` が受ける（Services/TabRuntime.swift:889-1373）。
- `TabRuntime` はタブ ID をキーにした辞書を 17 個持つ（:11-18、55-90。`views`・`observations`・`audioObservers`・`lastCrash`・`pendingWeight`・`pendingMainOrigin`・`browserNavigation`・`nextBrowserNavigation`・`browserStartedNavigation`・`frameNavigationOrigins`・`heldDownloads`・`pendingHolds`・`lastPagePrint`・`unpromptedPrintUsed`・`livePopups`・`uncommittedPopups`・`lastRecorded`）。`discard` がそれぞれを片付ける（:613-646）。
- `VamosWebView` はメニューのキーをページより先にメニューへ渡す（Web/VamosWebView.swift:151-160）。本物のクリック・キーの時刻 `lastUserInput` を残す（:101-124）。
- `TabView` は確認（`ask`）を 1 つずつ出す列を持つ（Web/TabView.swift:167-189）。ページの移動で前のページの確認を取り下げる（:192-198）。

### 2.7 PrivateSession

- 専用の `Browser(state: .privateSession())` と `TabRuntime(privateFor:)` を持つ（App/PrivateSession.swift:19-30）。`persist` を付けないので `state.json` に入らない（:28）。
- `TabRuntime(privateFor:)` は `WKWebsiteDataStore.nonPersistent()` を 1 つ作る。ダウンロード・広告ブロックはふだんのものを共有し、パスキーの保管庫・パスワードの保管庫もふだんのものを渡す。ただしパスキーと通知の受け口はスクリプトの置き場に入れない（Services/TabRuntime.swift:157-182、207-210）。
- パスワードは保存を尋ねず、使った日時も書かない（Services/Passwords/PasswordService.swift:81-82、155、267、316）。毎回本人確認をする（Services/TabRuntime.swift:172-175）。
- 閉じたらタブを捨て、データストアを手放す（App/PrivateSession.swift:49-53、Services/TabRuntime.swift:820-828）。

### 2.8 WindowManager・MainWindowController

- ふだんのウィンドウは `Browser.state.windows` と 1 対 1、プライベートは自分の `PrivateSession` を持つ（App/WindowManager.swift:3-11）。
- TabRuntime からの知らせ（全画面・移動の状態・音・翻訳・拡大率）を、その TabRuntime を使うウィンドウへ配る（:46-59）。
- 外部リンクを開くウィンドウは `windowForExternalLinks()` の 1 か所で決める（:179-181）。
- `MainWindowController` は 1 枚のウィンドウの UI（サイドバー・Web 表示・URL バー・ページ内検索・コマンドバー・ライブラリ・Space の配色・はじめの案内・⌃Tab の一覧）を持つ（UI/MainWindowController.swift:71-110）。メニューの動作の受け手で、項目の有効・無効も決める（:1029-1083）。
- `VamosWindow` はメニューで受けられない JIS 配列の ⌃⇧= などを先に見て、ポインタの下のページを重なりの下で反応させないようにする（UI/MainWindowController.swift:1161、1223、Web/VamosWebView.swift:86-97）。

### 2.9 サービスの一覧

| サービス | ファイル | 持ち主 | 役割 |
| --- | --- | --- | --- |
| StateStore | Services/StateStore.swift | AppSession | `state.json`・写し・控え |
| DurableFile・Snapshots・InstanceLock | Services/DurableFile.swift | 各ストア | 失わない書き方、世代の控え、鍵 |
| HistoryStore | Services/HistoryStore.swift | AppSession | 履歴（F-13） |
| SpaceRouter・RoutingModel・RoutingFeatures・RoutingContent | Services/SpaceRouter.swift、Services/Routing/ | ExternalLinkRouting | 振り分け（F-23） |
| ExternalLinkRouting | App/ExternalLinkRouting.swift | AppSession | 見た時間・訂正・開く・送り元 |
| FaviconStore | Services/FaviconStore.swift | AppDelegate／PrivateSession | アイコン |
| PasskeyService・PasskeyStore・PasskeyCeremony・WebAuthn | Services/Passkeys/ | TabRuntime | パスキー（F-07） |
| PasswordService・PasswordStore・PasswordSealer・PasswordMatching・PasswordCSV | Services/Passwords/ | TabRuntime | パスワード（F-08） |
| NotificationService | Services/NotificationService.swift | TabRuntime | 通知（F-14） |
| ContentBlocker・BlockerUpdater・FilterConverter・ScriptletIndex・ScriptletLibrary・AdScriptlets | Services/Blocker/ | TabRuntime（プライベートは共有） | 広告ブロック（F-18） |
| DownloadManager | Services/DownloadManager.swift | TabRuntime（共有） | ダウンロード（F-16） |
| PageTranslator・TranslationDownload | Services/PageTranslator.swift、Services/TranslationDownload.swift | TabRuntime | 翻訳（F-21） |
| TabThumbnails | Services/TabThumbnails.swift | TabRuntime | ⌃Tab の縮小画像（F-26。メモリだけ） |
| ExtensionService・ExtensionStore・ExtensionTab・ExtensionWindow | Services/Extensions/ | AppSession（ふだんの TabRuntime だけが使う） | 拡張機能（F-27）。プロファイルごとの WKWebExtensionController、入れる・外す、タブとウインドウを拡張機能に見せる殻。UI は UI/ExtensionsMenu.swift（URL バーと一覧）・UI/ExtensionsManager.swift（管理の画面） |
| UnloadPolicy・CrashPolicy・PlaybackQuery | Services/UnloadPolicy.swift | TabRuntime が呼ぶ | 自動アンロード（F-11） |
| WebKitUpdateWatcher | Services/WebKitUpdateWatcher.swift | AppDelegate | Web エンジンの更新の見張り |
| CommandInput・CommandBarModel・SearchSuggestions | Services/ | CommandBarView | コマンドバー（F-04） |
| URLSchemePolicy | Services/URLSchemePolicy.swift | 各所 | API から読み込んでよいスキーム |
| PublicSuffixList | Services/PublicSuffixList.swift | 各所 | 登録可能なドメイン |
| ArcImport・ArcHistory | Services/ArcImport.swift、Services/ArcHistory.swift | AppDelegate | Arc の取り込み（F-06） |

---

## 3. データの流れ

### 3.1 入ってくるもの

| 入力 | 入口 | 確かめていること | 行き先 |
| --- | --- | --- | --- |
| Web のページ（移動） | `decidePolicyFor action`（Services/TabRuntime.swift:890-956） | スキームの振り分け（http・https・about・blob は通す、一番上の data: と file:・javascript: は断る、ほかは確認してほかのアプリへ。:907-921）。⌘・中ボタンは新しいタブ（:924-929） | WebKit、Browser.openTab |
| Web のページ（応答・ダウンロード） | `decidePolicyFor response`（:958-963）、`downloadDecision`（:1008-1018） | 表示中か、一番上か、ブラウザが始めた移動か（10 分）、枠のオリジン | DownloadManager、預かり（`heldDownloads`） |
| Web のページ（窓） | `createWebViewWith`（:1225-1242） | WebKit の利用者の操作の判定（`javaScriptCanOpenWindowsAutomatically = false`、Web/VamosWebView.swift:179）。確定まで URL を出さない | Browser.openTab |
| Web のページ（ダイアログ・権限・Basic 認証・印刷） | :1179-1202、1252-1273、1278-1311、1327-1360 | 表示中のタブだけ、オリジンを示す、埋め込みの決定は保存しない | TabView.ask、Browser.setPermission |
| Web のページ（スクリプトの知らせ） | 4.2 の 7 つの受け口 | 4.2 を参照 | 各サービス |
| 拡張機能（WKWebExtension） | `ExtensionService` の委譲（Services/Extensions/ExtensionService.swift）と `ExtensionTab`（Services/Extensions/ExtensionAdapters.swift） | タブの移動は http・https だけ。あとから求める権限は直前 5 秒の利用者の操作のあとだけ尋ねる。native messaging は断る。`webkit-extension:` へはタブを移さない（`decidePolicyFor action`） | WebKit、Browser |
| 利用者のキー・クリック | メインメニュー（App/MainMenu.swift）、`VamosWindow.performKeyEquivalent`、`VamosWebView.performKeyEquivalent`（Web/VamosWebView.swift:151-160） | メニューを先に通す | MainWindowController の `@objc` メソッド |
| 利用者の入力（コマンドバー） | `CommandInput.url(for:engine:)`（Services/CommandInput.swift:8-23） | 読み込まないスキーム・ローカルのパスは開かず検索もしない（:27-29） | TabRuntime.load（`URLSchemePolicy.isLoadable` をもう一度。Services/TabRuntime.swift:537-546） |
| ほかのアプリ（Apple Event） | `handleGetURL`（App/AppDelegate.swift:43-45）、`application(_:open:)`（:424-427） | http・https だけ（:430）、20 件まで（App/ExternalLinkRouting.swift:267）、送り元は `keySenderPIDAttr`（App/ExternalLinkRouting.swift:429-441 の `LinkSource`） | WindowManager.openExternal → ExternalLinkRouting.open |
| 広告ブロックのリストの取り直し | `BlockerUpdater.liveFetch`（Services/Blocker/BlockerUpdater.swift:62-77） | 1 リスト 20 MB まで（:55、70-75）、`trusted-` の規則は同梱の版が当たるドメインだけ（:51-53） | FilterConverter → WKContentRuleListStore、ScriptletIndex → ページの世界のスクリプト |
| Arc の取り込み | `importFromArc`（App/AppDelegate.swift:268-290） | `StorableSidebar.json` を `ArcImport.parse`（:316）、URL は `URLSchemePolicy.isRestorable`（Services/ArcImport.swift:98）、履歴は写してから読む（App/AppDelegate.swift:329-336） | Browser.importArc、HistoryStore.merge、`Imports/` に控え（ImportCopies.keep） |
| パスワードの CSV | `SettingsModel.importPasswordsCSV`（UI/Settings/SettingsModel.swift:429-466） | UTF-8・列の名前（`PasswordCSV.parse`） | PasswordStore.importCSV（キーチェーンへは裏で。Services/Passwords/PasswordStore.swift:281-303、372） |
| カレンダー | `CalendarLookup`（Services/Routing/RoutingContent.swift:100-130） | 設定で入れたときだけ、読むだけ | 振り分けの特徴 |
| oEmbed（YouTube・Vimeo） | `RoutingContentFetcher.content`（Services/Routing/RoutingContent.swift:32-56） | Cookie なしの一時のセッション、200 かつ 64 KB 未満、200 件までメモリ | 振り分けの特徴 |
| Apple Intelligence | `AppleIntelligenceAdvisor.pick`（Services/Routing/RoutingContent.swift:156-200） | 使える Mac だけ（:157-163）、判定の 1.5 秒の中で（App/ExternalLinkRouting.swift:17-18）。ページ・予定が書ける文と名前は `quotedText` で 1 行にし、長さを切り、「」で囲んだ資料として渡す | 振り分けの専門家 (c) |
| ファビコン | `FaviconStore.pageDidFinish`（Services/FaviconStore.swift:60-79） | http・https の URL だけ、200 かつ 1 MB 未満、画素数を見てから縮小しながら開く（:118-158） | `icons/` |
| Web エンジンの更新 | `WebKitUpdateWatcher`（Services/WebKitUpdateWatcher.swift） | ディスクの版と読み込んだ版の違い | 再起動の確認 |

### 3.2 保存先

保存場所は `~/Library/Containers/<バンドル ID>/Data/Library/Application Support/Vamos/`（Debug は `Vamos Debug/`）（Services/StateStore.swift:50-65）。

| 保存先 | 書く者 | 書く時機 | スレッド・キュー | 書き方と守り | プライベート |
| --- | --- | --- | --- | --- | --- |
| `state.json` | StateStore（`Browser.persist` から、変更の種類つき） | 構造の変更は 0.5 秒、題名と URL だけの変更は 15 秒まとめて（`StateStore.scheduleSave(_:change:)`。待っている間に構造の変更が来たら 0.5 秒に縮める）、終了・スリープは同期（:224-229） | エンコードも書き込みも直列キュー `Vamos.StateStore`（:30、232-237）。同期のときはメインがそのキューを `sync` で待つ（:236） | 一時ファイル → `F_FULLFSYNC` → `rename` → ディレクトリの fsync（Services/DurableFile.swift:10-46）。書く前に読み戻せるか確かめ、だめなら `state.unreadable.json` に置いて元は残す（Services/StateStore.swift:264-271） | 書かない（App/PrivateSession.swift:28） |
| `state.mirror.json` | 同上 | 毎回 `state.json` のあと | 同上 | 同上（:279） | 書かない |
| `state.prev.json` | StateStore.load | 起動時に読めた直後の写し | メイン | DurableFile（:92） | — |
| `state.daily.json` | writeJob | その日の最初の書き込みの前 | `Vamos.StateStore` | DurableFile（:257-263） | — |
| `backups/state-<日時>_s<n>.json` | writeJob → Snapshots | その時間の最初の書き込み | `Vamos.StateStore` | 24 時間は 1 時間ごと、7 日は 1 日ごと、計 64 MB まで（Services/DurableFile.swift:90-189）。履歴を消したとき・プロファイルを消したときは、`StateStore.replaceBackups` が今の状態を書いてから、prev・daily・世代の控えを今の状態の写し 1 つずつに置き換え、`state.v<N>.json`・`state.unreadable.json`・`state.*broken-*` を消す（`queue.sync`） | — |
| `state.v<N>.json` | StateMigration | 版の移行の前に 1 回 | 読む側（メイン） | DurableFile（Services/StateStore.swift:163-169） | — |
| `state.broken-*`、`*.broken-*` | DurableFile.moveAside | 読めなかったとき | 呼んだ側 | 改名、だめなら写す（Services/DurableFile.swift:57-74） | — |
| `tabs/<ID>.state`（`interactionState`） | TabRuntime | アンロード時（`discard` の `removeSavedState: false`）、終了・スリープ（Services/TabRuntime.swift:613-624、669-680） | メイン | `Data.write(.atomic)`（fsync なし）。戻る・進むの一覧に POST の結果の項目があるタブと、8 MB を超える状態は書かず、前の記録も消して、次は今の URL を GET で開く（`restoreByURL`。POST の本文＝パスワードをディスクに残さない）。戻したら消す（:232）。閉じたら消す（:620-621）。起動時に持ち主のないものを消す（:683-691） | 書かない（:618-619、674） |
| `history.sqlite`（＋ -wal・-shm） | HistoryStore → HistoryDatabase（開く・確かめる・作り直すのもキューの上。読み込みが届くまでの記録はメインで溜めて、届いてから流す） | ページの確定・題名の変更のたび、Arc の履歴の取り込み | 直列キュー `Vamos.History`（Services/HistoryStore.swift:160-161）。メインのメモリ上の写しが先に変わる（:77-89） | WAL、`synchronous=NORMAL`、`secure_delete=ON`（:200-203）。消したあと `wal_checkpoint(TRUNCATE)`（:541）。1 年で消す（:44）。壊れていたら脇へ残して作り直す（:166-195） | 記録しない（プライベートの TabRuntime に `onCommit` を付けない。App/PrivateSession.swift:19-30） |
| `passwords.json` | PasswordStore | 保存・更新・削除・取り込みの最後はすぐ。使った日時（`markUsed`）は 5 秒まとめて書き、終了・スリープで `flush`（AppSession.saveEverything） | メイン（`@MainActor`。DurableFile の `F_FULLFSYNC` もメイン） | DurableFile。読めないファイルは改名して残し、控えから戻す（:91-117） | 使った日時を書かない（Services/Passwords/PasswordService.swift:267） |
| `backups/passwords-*.json` | PasswordStore | 中身が変わった書き込みのたび（使った日時だけの書き込みでは取らない）。削除・プロファイルの削除のあとは、ほかの世代から消した記録を除いて書き直す（`Snapshots.rewriteAll`、読めない控えは消す） | メイン | Snapshots | — |
| キーチェーン「Vamos Passwords」 | PasswordStore | 保存・更新・削除、CSV の取り込み、起動時の移し替え（`recoverFromKeychain` → `migrateItem`） | メイン（取り込みの `SecItemAdd` だけ `Task.detached`） | 汎用パスワード、`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`。中身は `KeychainEnvelope`（`VPH1`＋手がかりの JSON＋暗号文）。属性は ID・サービス名・版の印（`kSecAttrDescription`）だけで、`kSecAttrGeneric` は空。前の版が属性に置いた手がかりは、起動時に 1 項目ずつ 1 回の `SecItemUpdate` で中身へ移す | 読むだけ |
| キーチェーン「Vamos Passwords Keys」 | PasswordSealer | 初めて封をするとき | メイン | Secure Enclave の鍵の表現（`.privateKeyUsage`・`.userPresence`）と HMAC の鍵（Services/Passwords/PasswordSealer.swift:134-199） | — |
| `passkeys.json` | PasskeyStore | 作成・削除 | メイン | DurableFile。書けなければ鍵を捨てて失敗を返す（Services/Passkeys/PasskeyStore.swift:165-185、Services/Passkeys/PasskeyService.swift:83-98） | 受け口を入れない（使わない） |
| `backups/passkeys-*.json` | PasskeyStore | 書くたびに毎回。削除・プロファイルの削除のあとは、ほかの世代から消した記録を除いて書き直す（`Snapshots.rewriteAll`） | メイン | Snapshots。Secure Enclave の鍵の表現はこの記録の中にしかない（:58-59） | — |
| Secure Enclave の鍵（パスキー） | PasskeyStore.makeKey | 作成時 | メイン | `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`、`.privateKeyUsage`・`.userPresence`（:196-201）。Secure Enclave のない Mac だけキーチェーン「Vamos Passkeys」（:205-216、237-245） | — |
| `routing.json` | SpaceRouter | 変更のあと裏で（`scheduleSave`）、終了・スリープは同期（Services/SpaceRouter.swift:286-294） | 直列キュー `Vamos.SpaceRouter.save`（:43）。同期のときはメインが `sync` で待つ（:291） | DurableFile。1 時間に 1 回 `backups/routing-*.json`（:297-307）。読めなければ改名して控えから戻す（:56-70） | 学ばない（App/WindowManager.swift:40-42） |
| `icons/<ホスト>.png` | FaviconStore | 読み込みの完了時（7 日に 1 回まで）、ピン留め・お気に入りの先取り | メイン（画像の変換だけ `Task.detached`） | `Data.write(.atomic)`。プロファイルで分けない。履歴を消したとき・プロファイルを消したとき（`AppSession.forgetTraces`）に、どこにも使われないホストのものを消す。起動時に 60 日より古く、サイドバー・アーカイブに出ていないものを裏で消す（`FaviconStore.pruneUnused`） | 書かない（`persistent: false`） |
| 履歴の検索の索引 | HistorySearch（CommandBarModel が候補・補完に使う） | 履歴を読み込んだときに裏で作る。消したとき（`replaceAll`）は残りからメインでその場で作り直す。記録・1 件の削除は差分（`upsert`・`remove`）として重ね、差分が 2000 件を超えたら作り直す | 読み込み時は `Task.detached`、使うのはメイン | メモリだけ。結果は全件を探すときと同じ（できるまでは全件を探す） | 使わない（プライベートは履歴がない） |
| 縮小画像 | TabThumbnails | タブを離れるとき・一覧を出す直前 | メイン | メモリだけ 12 枚 | 自分の TabRuntime の中だけ |
| `extensions.json`・`Extensions/<ID>/` | ExtensionStore | 入れる・外す・設定を変えたとき | メイン（写しと確かめは `Task.detached`） | `DurableFile.write`。入れるものは `Extensions/.staging-<ID>/` に写して確かめてから置く。途中の写しは次の起動で消す。読めない記録は脇へ移す | 使わない |
| 広告ブロック `Blocker/state.json`・`raw/`・`current/`・WKContentRuleListStore | BlockerUpdater、ContentBlocker | 1 日 1 回の取り直し・初回のコンパイル | メイン（変換は `Task.detached`。Services/Blocker/BlockerUpdater.swift:197） | `.atomic`（:122、243）。新しい一式は `next/` に作ってから `current/` と入れ替える（:231-239）。コンパイル済みの規則は WebKit の `WKContentRuleListStore.default()`（Services/Blocker/ContentBlocker.swift:65） | 共有（読むだけ） |
| サイトの権限 `permissions` | Browser.setPermission | 確認の答え | メイン → StateStore | `state.json` の一部（State/Browser.swift:808-813） | プライベートの Browser の中だけ（保存しない） |
| サイトごとの拡大率 `Profile.zoom` | Browser.setZoom | ⌘+・⌘-・⌘0 | メイン → StateStore | `state.json` の一部（State/Browser.swift:857-875） | `transientZoom` にだけ（Services/TabRuntime.swift:498-501） |
| ダウンロードしたファイル | DownloadManager | WKDownload | WebKit | `~/Downloads`、隔離の属性（Services/DownloadManager.swift:251-269） | 保存する。隔離の属性に元の URL を残さない（:266） |
| `Imports/Arc-<日時>.json` | ImportCopies.keep | Arc の取り込み | メイン | `copyItem`。最新の 1 つだけ。30 日で起動時に消す（AppSession の init）。履歴を消したとき・プロファイルを消したときに消す（Services/ImportCopies.swift） | — |
| UserDefaults（このアプリの領域） | L10n.setChoice | 設定の「言語」 | メイン | `AppleLanguages`（App/L10n.swift:40-45） | — |
| UserDefaults（旧ウィンドウ位置） | なし（読むだけ） | — | — | `setFrameUsingName("MainWindow")` は前の版の位置を読むだけ（UI/MainWindowController.swift:95-99） | — |
| サイトのデータ（Cookie など） | WebKit | — | WebKit | `WKWebsiteDataStore(forIdentifier:)` をプロファイルごと（Services/TabRuntime.swift:107-113）。プロファイルを消すと `removeDataStore`、使用中なら次回の起動でやり直す（:650-661、App/AppSession.swift:70） | `nonPersistent()`（Services/TabRuntime.swift:160） |

```mermaid
flowchart LR
  U[利用者の操作・ページの知らせ] --> B[Browser のメソッド]
  B -->|commit| P[persist]
  P --> SS[StateStore.scheduleSave<br>構造 0.5 秒・題名と URL 15 秒]
  SS -->|Vamos.StateStore キュー| W[encode → 読み戻し確認 → state.json → mirror → 控え]
  B -->|onEvent| AS[AppSession.handle]
  AS --> TR[TabRuntime: preload / load / discard / removeDataStore]
  TR -->|discard| TS[tabs/ID.state]
  TR -->|onCommit / onTitleChange| HS[HistoryStore → Vamos.History キュー → history.sqlite]
  TR -->|onCommit / onTitleChange| ELR[ExternalLinkRouting → SpaceRouter → routing.json]
  Q[終了・スリープ] --> SE[AppSession.saveEverything]
  SE --> TS
  SE --> HS
  SE --> ELR
  SE --> W
```

### 3.3 終了・スリープの書き切り

`AppSession.saveEverything()` が、タブの状態 → パスワードの使った日時の書き切り → 履歴のキューの空け → 振り分けの締めと同期の書き込み → `state.json` の同期の書き込みの順に行う（App/AppSession.swift:93-100）。新しい版のデータを開いたときは何も書かない（:94）。

---

## 4. 信頼の境界

### 4.1 世界と差し込むスクリプト

| スクリプト | 世界 | 枠 | 時機 | 根拠 |
| --- | --- | --- | --- | --- |
| PasskeyScript（`navigator.credentials` の差し替え） | ページ | 一番上だけ | 文書の始め | Web/PasskeyScript.swift:7-9。プライベートでは入れない（Services/TabRuntime.swift:208） |
| NotificationScript（`Notification` の差し替え） | ページ | 一番上だけ | 文書の始め | Web/NotificationScript.swift:8-10。プライベートでは入れない |
| AdScriptlets（広告ブロックのスクリプト） | ページ | すべて | 文書の始め | Services/Blocker/AdScriptlets.swift:16-18 |
| 細いスクロールバーの CSS | ページ（世界を指定しない） | すべて | 文書の始め | Web/VamosWebView.swift:234-247 |
| PasswordScript | 隔離（`vamos-passwords`） | すべて | 文書の始め | Web/PasswordScript.swift:10-15 |
| UnsavedInput | 隔離（`VamosInput`） | すべて | 文書の始め | Web/UnsavedInput.swift:11-15 |
| LinkHover | 隔離（`.defaultClient`） | すべて | 文書の始め | Web/LinkHover.swift:11-13 |
| SwipeNavigator（横の wheel を止めたかの記録） | 隔離（`.defaultClient`） | 一番上だけ | 文書の始め | Web/SwipeNavigation.swift:131-137 |
| TranslationScript | 隔離（`vamos-translate`） | 一番上（選んだときに `callAsyncJavaScript` で） | 選んだとき | Web/TranslationScript.swift:7-12、Services/PageTranslator.swift:231-233 |
| はじめの案内（`window.VAMOS`） | ページ（案内の専用 WebView） | 一番上 | 文書の始め | UI/WelcomeView.swift:23-27 |

`.defaultClient` は Vamos の 3 つのスクリプト（LinkHover・SwipeNavigator・FaviconStore の問い合わせ）と FindBar・PageTranslator の問い合わせが共有する（Services/FaviconStore.swift:110、UI/FindBar.swift:101、Services/PageTranslator.swift:46）。ページの世界からは見えない。

### 4.2 WKScriptMessageHandler

メッセージの受け口は、登録した世界のすべての枠から呼べる（ユーザースクリプトを一番上だけに入れても、iframe のスクリプトが `window.webkit.messageHandlers.<名前>` を呼べる）。そのため、一番上に限るものは Swift の側で `frameInfo.isMainFrame` を確かめている。

| 名前 | 世界 | 受けてよい枠（Swift 側の確認） | 受け付けるもの | 返すもの・すること | 根拠 |
| --- | --- | --- | --- | --- | --- |
| `vamosPasskey` | ページ | 一番上だけ（`isMainFrame`）、https か localhost、表示中のタブ、1 タブ 1 件 | `{kind: create/get, publicKey の中身}` を `PasskeyRequest` で読む | 利用者の確認 → 本人確認 → 鍵の作成・署名 | Services/Passkeys/PasskeyService.swift:26-58。登録は Web/VamosWebView.swift:188-191 |
| `vamosNotify` | ページ | 一番上だけ、https か localhost のオリジン | `{type: state/request/show/close, id, title, body, tag, silent}` | 権限の値、確認、macOS の通知（10 秒に 5 件まで、題名 200 字・本文 1000 字） | Services/NotificationService.swift:44-102、148-176、187-193 |
| `vamosPassword` | 隔離 `vamos-passwords` | すべての枠。世界の名前を確かめる（:128）。候補は一番上か同じサイトの枠だけ（`PasswordMatching.frameAllowed`） | `{type: focus/blur/key/submit/username, field, rect, hasPassword, username, password}`、文字は 4096 字まで | 候補の表示、保存・更新の確認。入れるのは利用者が選び本人確認を通したときだけ | Services/Passwords/PasswordService.swift:124-162、176-269、315-358 |
| `vamosInput` | 隔離 `VamosInput` | すべての枠（落とす知らせは一番上だけ） | `Bool` | `hasUnsavedInput` を立てる（本物の操作から 3 秒以内だけ）・落とす | Web/UnsavedInput.swift:56-70、Web/VamosWebView.swift:127 |
| `vamosHover` | 隔離 `.defaultClient` | すべての枠 | `String`（4096 字まで） | 左下の行き先の札 | Web/LinkHover.swift:77-89 |
| `vamosTranslate` | 隔離 `vamos-translate` | 一番上だけ | `"more"`・`"restored"` | 続きを訳す、原文に戻す | Services/PageTranslator.swift:197-213 |
| `vamos` | はじめの案内の WebView（ページの世界） | — | `{type: color/importArc/makeDefault/finish, colors}` | 色（`#` で 7 字のものだけ）、取り込み、既定のブラウザ、終わり | UI/WelcomeView.swift:92-104。案内の WebView はほかへ移動しない（:88-90） |

要件定義書 6.6 は受け口を 4 つ（`passkey`・`notify`・`vamosPassword`・`vamosInput`）とするが、実際は上の 7 つで、名前も違う（6 章）。

### 4.3 アプリからページへの問い合わせ

| 呼ぶところ | 世界 | 中身 | 根拠 |
| --- | --- | --- | --- |
| アイコンの URL | `.defaultClient` | `link[rel~=icon]` の一覧 | Services/FaviconStore.swift:107-116 |
| パスワードを入れる・枠の位置・候補を閉じた | `vamos-passwords`（入れるときは欄のある枠に限る） | 引数で渡す（文字列を組み立てない） | Services/Passwords/PasswordService.swift:199-200、266、299 |
| 翻訳（集める・書き戻す・戻す）・言語 | `vamos-translate`、`.defaultClient` | 引数で渡す | Services/PageTranslator.swift:46、135、208、231-233 |
| 通知を押した | ページ | `window.__vamosNotificationClicked(<JSON の文字列>)` | Services/NotificationService.swift:197-208 |
| スクロールバーの切り替え | ページ | 固定の文 | Services/TabRuntime.swift:193-202 |
| 横スワイプの問い合わせ | `.defaultClient` | 数値だけを埋め込む | Web/SwipeNavigation.swift:91-127 |
| ページ内検索の選択の解除 | `.defaultClient` | 固定の文 | UI/FindBar.swift:101 |

### 4.4 非公開 API

| 非公開 API | 使う所 | 無いときの扱い | 要件定義書 4.3 にあるか |
| --- | --- | --- | --- |
| `_handleInsertFromPasswordsCommand:`（AppKit） | UI/MainWindowController.swift:853-866 | `NSApp.target(forAction:)` が nil なら項目を灰色（:855-858、1041） | ある |
| `_webView:printFrame:pdfFirstPageSize:completionHandler:`・`_webView:printFrame:`（WKUIDelegatePrivate） | Services/TabRuntime.swift:1327-1337 | 呼ばれなくなるだけ | ある |
| `_webView:contextMenuDidCreateDownload:`（WKNavigationDelegatePrivate） | Services/TabRuntime.swift:1369-1372 | 呼ばれなくなるだけ | ある |
| `_isPlayingAudio`・`_mediaMutedState`・`_setPageMuted:`、`_isPlayingAudio` の KVO | Web/PageAudio.swift:18-62、Services/TabRuntime.swift:568-570 | 起動時に型の符号を照合し、合わなければ印もボタンも出さない（Web/PageAudio.swift:27-42） | ある（2026-12-04 に追記） |
| `-[WKWebView _inspector]`・`-[_WKInspector show]` | Web/WebInspector.swift:10-33 | 型の符号を照合し、合わなければ ⌥⌘I を灰色（:13-20、UI/MainWindowController.swift:1053-1056） | ある（2026-12-04 に追記） |

位置情報の委譲先は使わない（要件定義書 9.9。位置情報の権限がないと呼ばれない【実測】）。ページの `navigator.geolocation` は、ページの世界の文書の始めのスクリプト（`WebViewSettings.noGeolocationSource`）がいつも権限のエラーを返す。

いずれも `responds(to:)`・`class_getInstanceMethod` などで確かめてから呼ぶ。WebKit が呼ぶ側の委譲は、セレクタが WebKit にあることを単体テスト（WebKitDelegateTests・ReviewRound5Tests）で確かめる（要件定義書 4.3）。

### 4.5 信用しない入力が特権のコードへ入る所

1. **ページの世界から呼べる受け口**：`vamosPasskey`（鍵を作る・署名する）と `vamosNotify`（macOS の通知を出す）。どちらも一番上の枠・https・表示中のタブ・利用者の確認を Swift 側で確かめる（4.2）。受け口はページの世界に置くので、どのサイトからも `window.webkit.messageHandlers.vamosPasskey` の有無で Vamos を見分けられる。
2. **隔離した世界の受け口**：ページは呼べないが、中身（欄の値・DOM・位置）はページが作れる。パスワードの欄の位置は TabView の中に収める（Web/TabView.swift:81-83）。打ち込みの印は本物の操作から 3 秒以内だけ（Web/UnsavedInput.swift:63-66）。
3. **WebKit の委譲**：移動・応答・窓・ダウンロード・ダイアログ・権限・Basic 認証・印刷。すべて表示中のタブか、利用者の操作の印で絞る（3.1）。Basic 認証は要求元が一番上のページと同じオリジンのときだけ（Services/TabRuntime.swift:1173-1192）。
4. **ほかのアプリ**：GetURL の URL は http・https だけ、20 件まで。送り元のバンドル ID は振り分けの特徴にしか使わない。
5. **ネットワーク**：広告ブロックのリスト（20 MB まで・`trusted-` は同梱のドメインだけ）、ファビコン（1 MB・画素数の上限）、oEmbed（64 KB）、検索候補（Services/SearchSuggestions.swift）。どれも Cookie を持たない一時のセッション。
6. **利用者が選んだファイル**：Arc のフォルダ（JSON と SQLite の履歴）、Chrome のプロファイル（ブックマーク・履歴・拡張機能）、拡張機能のフォルダ、パスワードの CSV。Arc と Chrome のフォルダは読むだけの一時的な例外の権限で、ほかは「利用者が選んだもの」の権限で読む。拡張機能は写してから確かめる（リンク・大きさ・数・深さ。Services/Extensions/ExtensionStore.swift）。
10. **拡張機能**：入れた拡張機能は、許したサイトのページを読み書きでき、WebKit の API でタブを操作できる。ふだんのタブだけに付け（プライベートには付けない）、プロファイルごとにコントローラとデータを分ける。拡張機能のスクリプトは自分の世界で動き、Vamos の受け口は見えない（VamosTests/ExtensionServiceTests.swift）。
7. **保存したファイル自身**：state.json などは壊れていることを前提に読む（拾い読み・控え。Services/StateStore.swift:76-132、State/StateSalvage.swift）。
8. **ページが開くほかのアプリ**：http・https・about・blob 以外は、表示中のタブで渡す先のアプリを示して確認する（Services/TabRuntime.swift:1205-1216）。
9. **起動の引数**：`-VamosUITest` があると、状態を一時フォルダに置き、データストアをメモリだけにし、`tmp/VamosBlockerOverride/` の規則を読む（Services/StateStore.swift:46、59-63、Services/TabRuntime.swift:110、Services/Blocker/ContentBlocker.swift:147）。`StateStore.isUITest` は `#if DEBUG` の中だけで引数を見るので、Release では効かない（UI テストの scheme は Debug で動かす）。

---

## 5. 並行性

### 5.1 方針

- UI・状態・サービスの型はほぼすべて `@MainActor`（例：State/Browser.swift:6、Services/TabRuntime.swift:7、Services/StateStore.swift:12、Services/Passwords/PasswordStore.swift:33）。
- ディスクの重い書き込みは型ごとの直列キュー（`Vamos.StateStore`・`Vamos.History`・`Vamos.SpaceRouter.save`）。
- WebKit の委譲・スクリプトの受け口は `async` 版を使い、待っている間もメインを止めない。受け口の `nonisolated` メソッドは `MainActor.assumeIsolated` で中へ入る（WebKit はメインで呼ぶ）。
- 本人確認（`LAContext.evaluatePolicy`）と、パスワードの封を開ける・パスキーで署名する処理はメインで行う（Services/Passwords/PasswordService.swift:24-26、255-256、Services/Passkeys/PasskeyService.swift:137-143）。

### 5.2 キューと裏の仕事

| 仕事 | 種類 | 中で触るもの | 根拠 |
| --- | --- | --- | --- |
| state.json の書き込み | 直列キュー `Vamos.StateStore` | 値型の `BrowserState` の写しと URL だけ | Services/StateStore.swift:30、239-283 |
| 履歴の SQLite | 直列キュー `Vamos.History` | `HistoryDatabase` の `db`・`loaded` | Services/HistoryStore.swift:160-161、408-556 |
| routing.json | 直列キュー `Vamos.SpaceRouter.save` | 値型の `RoutingModel` の写し | Services/SpaceRouter.swift:43、270-308 |
| 保存場所の鍵を待つ | `Task.detached`（`Thread.sleep` で 100 ms ごと） | ファイル記述子 | Services/DurableFile.swift:211-224 |
| Arc の履歴を読む | `Task.detached` | 選んだファイルの写し | App/AppDelegate.swift:329-336 |
| ファビコンの変換 | `Task.detached(priority: .utility)` | `Data` だけ | Services/FaviconStore.swift:122 |
| CSV の取り込みのキーチェーン | `Task.detached(priority: .userInitiated)` | `SecItemAdd` だけ | Services/Passwords/PasswordStore.swift:303 |
| 広告ブロックのリストの変換 | `Task.detached(priority: .utility)` | 文字列と変換の結果 | Services/Blocker/BlockerUpdater.swift:197 |
| 振り分けの締め切り | `Task.detached`（`OSAllocatedUnfairLock` で 1 回だけ返す） | 続きの `continuation` | App/ExternalLinkRouting.swift:385-410 |
| 再生中かの問い合わせ | WebKit の完了 → `PlaybackQuery`（メイン）、1.5 秒の締め切り | | Services/TabRuntime.swift:432-448、Services/UnloadPolicy.swift:86-105 |

### 5.3 `@unchecked Sendable` と `nonisolated(unsafe)`

| 宣言 | 守っているもの | 判定 |
| --- | --- | --- |
| `InstanceLock: @unchecked Sendable`（Services/DurableFile.swift:193） | `let fd` だけ（変わらない）。`flock` はスレッドをまたいで使える | 正当 |
| `HistoryDatabase: @unchecked Sendable`（Services/HistoryStore.swift:160） | `db`・`loaded` は `init`（共有する前）とキューの上でだけ触る（:408-556 を確認）。SQLite も `FULLMUTEX`（:359） | 正当 |
| `PageTranslator.SessionBox: @unchecked Sendable`（Services/PageTranslator.swift:219-222） | Sendable でない `TranslationSession` を `nonisolated` の訳す処理と取り込みの処理へ渡す箱。1 タブで同時に 1 回（`Job.running`）を頼みにしている | 要確認（同じセッションを 2 つのタブで共有しないことは型では守られていない） |
| `ExternalLinkRouting.resignObserver: nonisolated(unsafe)`（App/ExternalLinkRouting.swift:108） | `init`（メイン）で 1 回書き、`deinit` で読む | 正当。ただし `KeyObserver` と同じ `isolated deinit`（Web/PageAudio.swift:81）にすれば `unsafe` は要らない |

### 5.4 `MainActor.assumeIsolated` の呼び出し

37 か所（`grep -rn assumeIsolated Vamos`）。どれも次のいずれかで、メインで呼ばれることが API で決まっているか、メインへ回してから入る。

- `NotificationCenter.addObserver(... queue: .main)` の中（App/AppDelegate.swift:209-214、App/ExternalLinkRouting.swift:103-105、Services/TabRuntime.swift:195-201、Services/WebKitUpdateWatcher.swift:49-56 など）
- `DispatchSource`・`Timer` をメインのキュー・RunLoop に付けたもの（Services/TabRuntime.swift:303-309、325-332、Services/Blocker/ContentBlocker.swift:163-165）
- `DispatchQueue.main.async` の中（Web/PageAudio.swift:87-89、Services/SpaceRouter.swift:257-262）
- WebKit の KVO とスクリプトの受け口（Services/TabRuntime.swift:572-604、Services/Passkeys/PasskeyService.swift:28、Services/NotificationService.swift:46、Services/Passwords/PasswordService.swift:126、Services/PageTranslator.swift:199）。WebKit はメインで知らせるが、API の型では保証されていない。KVO だけは `KeyObserver` がメインへ回してから入る（Web/PageAudio.swift:85-90）ので、ほかの KVO も同じ形にそろえられる。
- `NSAnimationContext` の完了（Web/TabView.swift:126-131）

### 5.5 メインスレッドで同期で待つ所

| 所 | 待つもの | いつ | 根拠 |
| --- | --- | --- | --- |
| `StateStore.flush(sync: true)` | `Vamos.StateStore` キュー（エンコード＋`F_FULLFSYNC` 2〜4 回） | 終了・スリープ | Services/StateStore.swift:236 |
| `SpaceRouter.flush` | `Vamos.SpaceRouter.save` キュー | 終了・スリープ | Services/SpaceRouter.swift:291 |
| `HistoryDatabase.flush` | `Vamos.History` キュー | 終了・スリープ | Services/HistoryStore.swift:554-556 |
| `HistoryStore.loadIfNeeded` | 起動時の履歴の読み込み（1 年分）が終わるまで | 読み込みが届く前にコマンドバーで履歴を引いたとき・終了の書き切り。ページの確定と題名の変更は待たずに溜める | Services/HistoryStore.swift |
| `PasswordStore.persist`・`PasskeyStore.save` | `F_FULLFSYNC` と控えの書き込み | 保存・更新・削除のとき。使った日時は 5 秒まとめ、控えは中身が変わったときだけ | Services/Passwords/PasswordStore.swift:213-217、427-445 |
| キーチェーン | `SecItemCopyMatching` など | パスワードを開く・保存する | Services/Passwords/PasswordStore.swift:180-185 ほか |
| `NSAlert.runModal`・`NSOpenPanel.runModal` | 利用者の答え | 見えるウィンドウがないときの知らせ、設定の確認 | App/AppDelegate.swift:79、91、184、289、419、UI/Settings/SettingsModel.swift:157-581 |

`DispatchQueue.main.sync`・セマフォ・`DispatchGroup.wait` は使っていない。

---

## 6. 要件定義書との食い違い（事実だけ）

| 要件定義書 | 実際 | 根拠 |
| --- | --- | --- |
| 6.1：サービスは互いを直接呼ばず `Browser` を介する | TabRuntime がほかのサービスを持ち、ExternalLinkRouting・AppSession が保管庫を直接呼ぶ | Services/TabRuntime.swift:22-36、App/ExternalLinkRouting.swift:371-381、App/AppSession.swift:83-86 |
| （解消 2026-12-04：要件定義書を実装に合わせた）6.6：受け口は `passkey`・`notify`・`vamosPassword`・`vamosInput` の 4 つ | 7 つ（`vamosPasskey`・`vamosNotify`・`vamosPassword`・`vamosInput`・`vamosHover`・`vamosTranslate`・案内の `vamos`） | 4.2 |
| （解消 2026-12-04：要件定義書を実装に合わせた）6.6：アプリ内部の HTML ページは持たない | はじめの案内は WKWebView の HTML | UI/WelcomeView.swift:1-8、53 |
| （解消 2026-12-04：要件定義書に追記し、位置情報を外した）4.3：非公開 API はこの 4 つに限る（足すなら改訂） | 音の 3 つと Web インスペクタの 2 つが載っていない。位置情報の委譲は載っているが実装がない | 4.4 |
| （解消 2026-12-04：要件定義書を実装に合わせた）7.4：パスキーはキーチェーン | Secure Enclave のある Mac では、鍵の表現は `passkeys.json` と控えにだけある | Services/Passkeys/PasskeyStore.swift:58-59、205-216 |
| （解消 2026-12-04：位置情報は持たず、権限と使用目的の文を外し、ページには権限のエラーを返す）F-22：位置情報の許可を確認して保存 | 委譲がない。権限（`com.apple.security.personal-information.location`）と使用目的の文は入っている。設定の一覧には種類だけある | Config/Vamos.entitlements、Vamos.xcodeproj/project.pbxproj:349-350、UI/Settings/SettingsModel.swift:243 |
| 10.6：日本語でも英語でもなければ日本語 | `L10n.language` は `Bundle.main.preferredLocalizations` に従う。CF の選び方で英語に落ちるかは実機で未確認（監査 (d)） | App/L10n.swift:9-12 |
