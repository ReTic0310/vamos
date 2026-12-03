import WebKit

/// ページの世界に入れる広告ブロックのスクリプト（9.10）を、タブごとに組み立てる。
/// 中身は、どのページにも入る小さな共通部分（ScriptletLibrary.core）と、そのタブで開いたホストのぶんのスクリプトの差し込みだけ。
/// すべての枠に、文書の始まりで入れる。サイト単位で切ったときは、規則と一緒に外す（ContentBlocker.apply）
@MainActor
enum AdScriptlets {
    /// 付けたスクリプトを見分ける印（WKUserContentController は 1 つずつ外せないので、印で選んで付け直す）。ページからは見えない
    static let marker = "/* vamos-adblock */"

    static func isOurs(_ script: WKUserScript) -> Bool {
        script.source.hasPrefix(marker)
    }

    /// `hosts` のそれぞれに当たるスクリプトと、どのホストか分からない枠のための汎用のもの
    static func userScript(index: ScriptletIndex, hosts: [String]) -> WKUserScript {
        WKUserScript(source: marker + source(index: index, hosts: hosts), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    static func source(index: ScriptletIndex, hosts: [String]) -> String {
        var plan: [String: [Int]] = ["": index.genericCalls()]
        for host in hosts { plan[host] = index.calls(for: host) }
        let fallback = hosts.contains(where: needsFallback) ? youtubeFallback : ""
        return ScriptletLibrary.source(calls: index.calls, plan: plan, extra: fallback)
    }

    static func needsFallback(_ host: String) -> Bool {
        host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtube-nocookie.com" || host.hasSuffix(".youtube-nocookie.com")
    }

    /// YouTube の予備。リスト（uBlock filters）のスクリプトで広告の情報を除いても流れてしまった広告を、音を消して終わりまで送り、
    /// スキップのボタンを押す。広告ブロックの警告で止められたら、閉じて本編を再開する。
    /// 見回りはせず、動画の再生の知らせ（timeupdate・pause）を受けたときだけ見る
    static let youtubeFallback = #"""
    if (/(^|\.)(youtube\.com|youtube-nocookie\.com)$/.test(location.hostname)) {
      let mutedByUs = null;
      document.addEventListener('timeupdate', (e) => {
        const video = e.target;
        if (!(video instanceof HTMLVideoElement)) return;
        const player = video.closest('.html5-video-player');
        if (player && player.classList.contains('ad-showing')) {
          if (!video.muted) { video.muted = true; mutedByUs = video; }
          if (isFinite(video.duration) && video.duration > 0 && video.currentTime < video.duration - 0.2) video.currentTime = video.duration;
          const skip = player.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern');
          if (skip) skip.click();
        } else if (mutedByUs === video) {
          // 広告のために消した音だけ戻す
          video.muted = false;
          mutedByUs = null;
        }
      }, true);
      document.addEventListener('pause', (e) => {
        const dialog = document.querySelector('ytd-enforcement-message-view-model');
        if (!dialog || !(e.target instanceof HTMLVideoElement)) return;
        const popup = dialog.closest('tp-yt-paper-dialog');
        (popup || dialog).remove();
        document.querySelector('tp-yt-iron-overlay-backdrop')?.remove();
        e.target.play().catch(() => {});
      }, true);
    }
    """#
}
