import WebKit

/// 規則（WKContentRuleList）では消せない広告を、ページのスクリプトで消す（9.10）。
/// YouTube の動画広告は本編と同じサーバーから届くので、通信を止めても消えない。uBlock Origin と同じく、
/// プレーヤーに渡る情報から広告の項目を取り除き、それでも流れた広告は飛ばす。
/// 広告ブロックを切ったサイトでは、規則と一緒に外す（ContentBlocker.apply）。
@MainActor
enum AdScriptlets {
    /// 付けたスクリプトを見分ける印（WKUserContentController は 1 つずつ外せないので、印で選んで付け直す）
    static let marker = "/* vamos-adblock */"

    static var userScripts: [WKUserScript] {
        [WKUserScript(source: marker + youtube, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)]
    }

    static func isOurs(_ script: WKUserScript) -> Bool {
        script.source.hasPrefix(marker)
    }

    /// YouTube（埋め込みの youtube-nocookie を含む）。関数の差し替えは Proxy で行い、toString などからは元の関数に見える
    static let youtube = #"""
    (() => {
      'use strict';
      if (!/(^|\.)(youtube\.com|youtube-nocookie\.com)$/.test(location.hostname)) return;
      if (window.__vamosAds) return;
      Object.defineProperty(window, '__vamosAds', { value: true });

      // 1. プレーヤーに渡る情報から広告の項目を除く
      const adKeys = ['adPlacements', 'adSlots', 'playerAds', 'adBreakHeartbeatParams'];
      const prune = (o, depth = 0) => {
        if (!o || typeof o !== 'object' || depth > 2) return o;
        if (Array.isArray(o)) { for (const x of o) prune(x, depth + 1); return o; }
        for (const k of adKeys) if (k in o) delete o[k];
        if (o.playerResponse) prune(o.playerResponse, depth + 1);
        return o;
      };
      JSON.parse = new Proxy(JSON.parse, {
        apply(target, self, args) { return prune(Reflect.apply(target, self, args)); }
      });
      Response.prototype.json = new Proxy(Response.prototype.json, {
        apply(target, self, args) { return Reflect.apply(target, self, args).then((o) => prune(o)); }
      });
      // ページに直接書かれた初期値（var ytInitialPlayerResponse = {...}）
      let initial;
      try {
        Object.defineProperty(window, 'ytInitialPlayerResponse', {
          configurable: true,
          get() { return initial; },
          set(v) { initial = prune(v); }
        });
      } catch (e) {}

      // 2. 一覧の広告枠・勧誘を隠す
      const css = [
        '#masthead-ad', '#player-ads', 'ytd-ad-slot-renderer', 'ytd-in-feed-ad-layout-renderer',
        'ytd-rich-item-renderer:has(ytd-ad-slot-renderer)', 'ytd-rich-section-renderer:has(ytd-statement-banner-renderer)',
        'ytd-display-ad-renderer', 'ytd-promoted-sparkles-web-renderer', 'ytd-promoted-video-renderer',
        'ytd-search-pyv-renderer', 'ytd-banner-promo-renderer', 'ytd-statement-banner-renderer',
        'ytd-companion-slot-renderer', 'ytd-action-companion-ad-renderer', 'ytd-merch-shelf-renderer',
        'ytd-engagement-panel-section-list-renderer[target-id="engagement-panel-ads"]',
        'ytd-reel-video-renderer:has(ytd-ad-slot-renderer)', 'ytd-mealbar-promo-renderer',
        'tp-yt-paper-dialog:has(yt-mealbar-promo-renderer)', 'tp-yt-paper-dialog:has(ytd-enforcement-message-view-model)',
        'ytd-enforcement-message-view-model', '.ytp-ad-overlay-container', '.ytp-ad-image-overlay',
        '.ytp-featured-product', '.ytp-suggested-action', 'ytm-promoted-sparkles-web-renderer', 'ytm-companion-ad-renderer',
        'ad-slot-renderer', 'ytm-rich-item-renderer:has(ad-slot-renderer)'
      ].join(',') + '{display:none!important}';
      const addStyle = () => {
        const s = document.createElement('style');
        s.textContent = css;
        (document.head || document.documentElement).appendChild(s);
      };
      if (document.documentElement) addStyle(); else document.addEventListener('DOMContentLoaded', addStyle);

      // 3. それでも流れた広告は、音を消して終わりまで送り、スキップのボタンを押す
      let mutedByUs = null;
      const skip = () => {
        const player = document.querySelector('.html5-video-player');
        const video = player && player.querySelector('video');
        if (player && player.classList.contains('ad-showing')) {
          if (video) {
            if (mutedByUs === null) { mutedByUs = video; video.muted = true; }
            if (isFinite(video.duration) && video.duration > 0) video.currentTime = video.duration;
          }
          const button = player.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern');
          if (button) button.click();
        } else if (mutedByUs) {
          // 広告のために消した音だけ戻す
          mutedByUs.muted = false;
          mutedByUs = null;
        }
        // 広告ブロックの警告で止められた本編を再開する
        const dialog = document.querySelector('ytd-enforcement-message-view-model');
        if (dialog) {
          dialog.closest('tp-yt-paper-dialog')?.remove();
          const main = document.querySelector('#movie_player video');
          if (main && main.paused) main.play().catch(() => {});
        }
      };
      setInterval(skip, 300);
    })();
    """#
}
