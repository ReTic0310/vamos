import Foundation

/// ページの世界に入れるスクリプトの本体（9.10）。uBlock Origin の scriptlets と同じ名前と引数で動く一部と、
/// 止めた広告のスクリプトや通信が「失敗した」と見えないようにする共通の部分（core）。
///
/// 見つかりにくくするための決まり：
/// - 差し替えた関数は Proxy にし、`Function.prototype.toString` も元の関数の文字列を返す（`function fetch() { [native code] }`）
/// - グローバルに名前を残さない（すべて 1 つの即時関数の中）。差し替えは代入で行い、プロパティの属性を変えない
/// - 見回り（setInterval）をしない。DOM の変化は MutationObserver、時刻は呼ばれたときに見る
enum ScriptletLibrary {
    /// 共通の部分。どのページのどの枠にも入る。`$` を作り、止めた通信の失敗を成功に見せ、代わりの広告の API を置く
    static let core = #"""
    const W = window, R = Reflect, O = Object, apply = R.apply, defineProperty = O.defineProperty, getDesc = O.getOwnPropertyDescriptor;
    const natives = new WeakMap();
    const fnToString = Function.prototype.toString;
    const toStringProxy = new Proxy(fnToString, { apply(t, self, args) { return apply(t, natives.get(self) || self, args); } });
    natives.set(toStringProxy, fnToString);
    try { Function.prototype.toString = toStringProxy; } catch (e) {}
    const setTimeout_ = W.setTimeout, then_ = Promise.prototype.then, JSONparse = JSON.parse, JSONstringify = JSON.stringify;
    const Response_ = W.Response, URL_ = W.URL, Event_ = W.Event, dispatch = EventTarget.prototype.dispatchEvent;
    const XHRp = XMLHttpRequest.prototype;
    const $ = {
      natives,
      wrap(owner, key, trap) {
        const original = owner && owner[key];
        if (typeof original !== 'function') return;
        const proxy = new Proxy(original, { apply: trap });
        natives.set(proxy, original);
        try { owner[key] = proxy; } catch (e) {}
        if (owner[key] !== proxy) {
          const d = getDesc(owner, key);
          if (d && d.configurable && 'value' in d) defineProperty(owner, key, { ...d, value: proxy });
        }
        return original;
      },
      // `/re/flags` は正規表現、それ以外は文字列として含むか。空は何にでも当たる
      regex(p, flags) {
        if (p === undefined || p === '' || p === '*') return /^/;
        const m = /^\/(.+)\/([dgimsuvy]*)$/.exec(p);
        if (m) { try { return new RegExp(m[1], flags === undefined ? m[2].replace('g', '') : m[2] || flags); } catch (e) { return /^\b\B/; } }
        return new RegExp(p.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), flags || '');
      },
      // 先頭の `!` は否定
      needle(p) {
        let not = false;
        if (typeof p === 'string' && p.startsWith('!')) { not = true; p = p.slice(1); }
        const re = $.regex(p);
        return (s) => re.test(String(s)) !== not;
      },
      text(f) {
        if (typeof f === 'function') { try { return apply(fnToString, f, []); } catch (e) { return ''; } }
        if (f && typeof f.handleEvent === 'function') return $.text(f.handleEvent);
        return String(f);
      },
      // 名前の付いた引数（`propsToMatch, /x/`）
      named(list) {
        const out = {};
        for (let i = 0; i + 1 < list.length; i += 2) out[list[i]] = list[i + 1];
        return out;
      },
      // `url:/x/ method:POST` か、ただのパターン（URL）
      props(raw) {
        const out = [];
        if (!raw || raw === '*') return out;
        for (const part of raw.split(/\s+/)) {
          if (!part) continue;
          const i = part.indexOf(':');
          let key = 'url', value = part;
          if (i > 0 && /^[\w-]+$/.test(part.slice(0, i))) { key = part.slice(0, i); value = part.slice(i + 1); }
          out.push([key, $.needle(value)]);
        }
        return out;
      },
      matches(props, details) {
        for (const [key, test] of props) if (!test(details[key] === undefined ? '' : details[key])) return false;
        return true;
      },
      abs(url) { try { return new URL_(String(url), location.href).href; } catch (e) { return String(url); } },
      fetchDetails(args) {
        const input = args[0], init = args[1] || {};
        const isRequest = input instanceof Request;
        return { url: $.abs(isRequest ? input.url : input), method: String(init.method || (isRequest ? input.method : 'GET')).toUpperCase(), body: init.body };
      },
      response(text, from) {
        const init = from ? { status: from.status, statusText: from.statusText, headers: from.headers } : { status: 200, statusText: 'OK' };
        const r = new Response_(text, init);
        if (from) { try { O.defineProperties(r, { url: { value: from.url }, type: { value: from.type }, redirected: { value: from.redirected } }); } catch (e) {} }
        return r;
      },
      // 例外を投げて止めるときの印。この印のついたエラーは、ページの onerror にもコンソールにも出さない
      token: null,
      arm() {
        if ($.token !== null) return;
        $.token = Math.random().toString(36).slice(2);
        // 差し込んだスクリプトから投げたエラーは、WebKit では「Script error.」に伏せられて届く。投げた直後のものだけ止める
        W.addEventListener('error', (e) => {
          if (typeof e.message !== 'string') return;
          if (e.message.includes($.token) || ($.thrown && e.message === 'Script error.')) { $.thrown = false; e.preventDefault(); e.stopImmediatePropagation(); }
        }, true);
      },
      thrown: false,
      abort() {
        // エラーの知らせはマイクロタスクより後に来るので、次のタスクで下ろす
        if (!$.thrown) setTimeout_(() => { $.thrown = false; }, 0);
        $.thrown = true;
        throw new ReferenceError($.token);
      },
      // DOM の準備に合わせて走らせる。`asap` はすぐ、`complete` は読み込みの後、それ以外は DOMContentLoaded
      when(behavior, fn) {
        const b = behavior || '';
        if (b.includes('asap')) { fn(); return; }
        const want = b.includes('complete') ? ['complete'] : ['interactive', 'complete'];
        if (want.includes(document.readyState)) { fn(); return; }
        document.addEventListener('readystatechange', function on() {
          if (!want.includes(document.readyState)) return;
          document.removeEventListener('readystatechange', on);
          fn();
        });
      },
      // DOM の変化を見る。`stay` でなければ読み込みが終わったら外す
      observe(fn, stay, attributeFilter) {
        const mo = new MutationObserver((records) => fn(records));
        mo.observe(document, attributeFilter ? { childList: true, subtree: true, attributes: true, attributeFilter } : { childList: true, subtree: true });
        if (!stay) W.addEventListener('load', () => mo.disconnect(), { once: true });
        return mo;
      },
      fetchHooks: [],
      xhrHooks: [],
      xhr: new WeakMap(),
      prune(root, paths, needles) {
        if (!root || typeof root !== 'object') return false;
        if (needles.length && !needles.every((p) => $.owner(root, p, false))) return false;
        let changed = false;
        for (const p of paths) if ($.owner(root, p, true)) changed = true;
        return changed;
      },
      // uBlock Origin の objectFindOwner と同じ道のたどり方（`[]` は配列の各要素、`[-]` は当たる要素を消す、`*` はすべての鍵）
      owner(o, chain, prune) {
        for (;;) {
          if (o === null || typeof o !== 'object') return false;
          const i = chain.indexOf('.');
          if (i === -1) {
            if (!prune) return O.prototype.hasOwnProperty.call(o, chain);
            if (chain === '*') { let found = false; for (const k of O.keys(o)) { delete o[k]; found = true; } return found; }
            if (!O.prototype.hasOwnProperty.call(o, chain)) return false;
            delete o[chain];
            return true;
          }
          const key = chain.slice(0, i), rest = chain.slice(i + 1);
          if (key === '[-]' && Array.isArray(o)) {
            let found = false;
            for (let j = o.length - 1; j >= 0; j--) if ($.owner(o[j], rest, false)) { o.splice(j, 1); found = true; }
            return found;
          }
          if ((key === '[]' && Array.isArray(o)) || key === '*' || key === '{}') {
            let found = false;
            for (const k of O.keys(o)) if ($.owner(o[k], rest, prune)) found = true;
            return found;
          }
          if (!O.prototype.hasOwnProperty.call(o, key)) return false;
          o = o[key];
          chain = rest;
        }
      },
      pruneText(text, paths, needles) {
        try {
          const o = apply(JSONparse, JSON, [text]);
          return $.prune(o, paths, needles) ? apply(JSONstringify, JSON, [o]) : text;
        } catch (e) { return text; }
      },
    };

    // 止めた広告のホスト。この通信の失敗は成功に見せる
    const adHost = /^https?:\/\/(?:[^/?#]+\.)?(?:doubleclick\.net|googlesyndication\.com|googleadservices\.com|googletagservices\.com|google-analytics\.com|googletagmanager\.com|adservice\.google\.[a-z.]+|imasdk\.googleapis\.com|amazon-adsystem\.com|adnxs\.com|criteo\.(?:com|net)|rubiconproject\.com|pubmatic\.com|openx\.net|casalemedia\.com|taboola\.com|outbrain\.com|scorecardresearch\.com|moatads\.com|adsafeprotected\.com|doubleverify\.com|i-mobile\.co\.jp|microad\.jp|fluct\.jp|adingo\.jp|impact-ad\.jp|logly\.co\.jp|ad-stir\.com|gmossp-sp\.jp|genieesspv\.jp|socdm\.com|yads\.yahoo\.co\.jp|popads\.net|propellerads\.com|adsterra\.com|pagead2\.googlesyndication\.com)(?::\d+)?[/?#]/;
    // 広告らしい名前（検出の囮によく使われる）。止めたスクリプトと画像の失敗にだけ使う
    const adPath = /(?:^|[/_.?&=-])(?:ads?|adv|advert(?:s|ising|isement)?|adsbygoogle|adframe|adbanner|banners?|pagead\d*|prebid|show_ads|fuckadblock|blockadblock|ad[-_]?(?:block|sense|box|unit|serve|server|manager))(?:[/_.?&=#-]|$)/i;
    const isAd = (url) => adHost.test(url);

    // 代わりの広告の API（uBlock Origin の redirect の資源と同じ役目）。止めたスクリプトの読み込みが「成功した」ときに置く
    const noop = function () {}, noopThis = function () { return this; }, noopNull = function () { return null; }, noopArray = function () { return []; }, noopStr = function () { return ''; };
    const surrogates = [
      [/\/tag\/js\/gpt\.js|\/gpt\/pubads_impl|\/gampad\/.*\.js/, () => {
        const pubads = { addEventListener: noopThis, removeEventListener: noopThis, clear: noop, clearCategoryExclusions: noopThis, clearTagForChildDirectedTreatment: noopThis, clearTargeting: noopThis, collapseEmptyDivs: noop, defineOutOfPagePassback() { return new Slot(); }, definePassback() { return new Slot(); }, disableInitialLoad: noop, display: noop, enableAsyncRendering: noop, enableLazyLoad: noop, enableSingleRequest: noop, enableSyncRendering: noop, enableVideoAds: noop, get: noopNull, getAttributeKeys: noopArray, getTargeting: noopArray, getTargetingKeys: noopArray, getSlots: noopArray, isInitialLoadDisabled() { return true; }, refresh: noop, set: noopThis, setCategoryExclusion: noopThis, setCentering: noop, setCookieOptions: noopThis, setForceSafeFrame: noopThis, setLocation: noopThis, setPrivacySettings: noopThis, setPublisherProvidedId: noopThis, setRequestNonPersonalizedAds: noopThis, setSafeFrameConfig: noopThis, setTagForChildDirectedTreatment: noopThis, setTargeting: noopThis, setVideoContent: noopThis, updateCorrelator: noop };
        function Slot() {}
        Slot.prototype = { addService: noopThis, clearCategoryExclusions: noopThis, clearTargeting: noopThis, defineSizeMapping: noopThis, get: noopNull, getAdUnitPath: noopStr, getAttributeKeys: noopArray, getCategoryExclusions: noopArray, getDomId: noopStr, getResponseInformation: noopNull, getSlotElementId: noopStr, getSlotId: noopThis, getTargeting: noopArray, getTargetingKeys: noopArray, set: noopThis, setCategoryExclusion: noopThis, setClickUrl: noopThis, setCollapseEmptyDiv: noopThis, setConfig: noopThis, setTargeting: noopThis, updateTargetingFromMap: noopThis };
        function SizeMapping() { this.addSize = noopThis; this.build = noopNull; }
        const gt = W.googletag || {};
        const queue = Array.isArray(gt.cmd) ? gt.cmd.slice() : [];
        O.assign(gt, { apiReady: true, pubadsReady: true, companionAds() { return { addEventListener: noopThis, enableSyncLoading: noop, setRefreshUnfilledSlots: noop }; }, content() { return { addEventListener: noopThis, setContent: noop }; }, defineOutOfPageSlot() { return new Slot(); }, defineSlot() { return new Slot(); }, destroySlots: noop, disablePublisherConsole: noop, display: noop, enableServices: noop, getVersion: noopStr, pubads() { return pubads; }, setAdIframeTitle: noop, setConfig: noop, sizeMapping() { return new SizeMapping(); }, enums: { OutOfPageFormat: { BOTTOM_ANCHOR: 3, INTERSTITIAL: 5, REWARDED: 4, TOP_ANCHOR: 2 } } });
        gt.cmd = [];
        gt.cmd.push = function (f) { try { f(); } catch (e) {} return 1; };
        W.googletag = gt;
        for (const f of queue) gt.cmd.push(f);
      }],
      [/\/pagead\/js\/adsbygoogle\.js|\/pagead\/show_ads\.js/, () => {
        const fill = () => {
          const slots = document.querySelectorAll('ins.adsbygoogle');
          for (let i = 0; i < slots.length; i++) {
            const ins = slots[i];
            if (ins.getAttribute('data-adsbygoogle-status')) continue;
            ins.setAttribute('data-adsbygoogle-status', 'done');
            ins.setAttribute('data-ad-status', 'unfilled');
            const frame = document.createElement('iframe');
            frame.id = 'aswift_' + i;
            frame.style.cssText = 'height:1px!important;max-height:1px!important;max-width:1px!important;width:1px!important;border:0';
            ins.appendChild(frame);
          }
        };
        W.adsbygoogle = { loaded: true, push() { fill(); } };
        fill();
      }],
      [/\/sdkloader\/ima3(?:_dai)?\.js/, () => {
        if (W.google && W.google.ima && W.google.ima.AdsLoader) return;
        const bag = () => new Proxy({}, { get(t, k) { if (k in t) return t[k]; if (typeof k === 'string' && /^(?:set|enable|disable)/.test(k)) return noop; if (typeof k === 'string' && /^(?:get|is)/.test(k)) return noopNull; return undefined; } });
        const error = { getErrorCode: () => 1009, getVastErrorCode: () => 303, getMessage: () => 'The VAST response document is empty.', getType: () => 'adLoadError', getInnerError: noopNull, toString: () => 'AdError 1009: The VAST response document is empty.' };
        class Listeners { constructor() { this.l = new Map(); } addEventListener(type, fn) { for (const t of [].concat(type)) { if (!this.l.has(t)) this.l.set(t, []); this.l.get(t).push(fn); } } removeEventListener(type, fn) { for (const t of [].concat(type)) { const a = this.l.get(t); if (a) { const i = a.indexOf(fn); if (i >= 0) a.splice(i, 1); } } } fire(t, e) { for (const fn of (this.l.get(t) || []).slice()) { try { fn(e); } catch (x) {} } } }
        class AdsLoader extends Listeners {
          getSettings() { return ima.settings; } contentComplete() {} destroy() {} getVersion() { return ima.VERSION; }
          requestAds(request, context) { setTimeout_(() => this.fire('adError', { type: 'adError', getError: () => error, getUserRequestContext: () => context || {} }), 0); }
        }
        class AdDisplayContainer { constructor() {} initialize() {} destroy() {} }
        const ima = {
          AdDisplayContainer, AdsLoader, VERSION: '3.700.0',
          AdsRequest: function () { return bag(); }, AdsRenderingSettings: function () { return bag(); }, CompanionAdSelectionSettings: function () { return bag(); },
          ImaSdkSettings: function () { return bag(); }, settings: bag(),
          AdError: { ErrorCode: { VAST_EMPTY_RESPONSE: 1009 }, Type: { AD_LOAD: 'adLoadError', AD_PLAY: 'adPlayError' } },
          AdErrorEvent: { Type: { AD_ERROR: 'adError' } },
          AdEvent: { Type: { AD_BREAK_READY: 'adBreakReady', AD_BUFFERING: 'adBuffering', AD_CAN_PLAY: 'adCanPlay', AD_METADATA: 'adMetadata', AD_PROGRESS: 'adProgress', ALL_ADS_COMPLETED: 'allAdsCompleted', CLICK: 'click', COMPLETE: 'complete', CONTENT_PAUSE_REQUESTED: 'contentPauseRequested', CONTENT_RESUME_REQUESTED: 'contentResumeRequested', DURATION_CHANGE: 'durationChange', FIRST_QUARTILE: 'firstQuartile', IMPRESSION: 'impression', INTERACTION: 'interaction', LINEAR_CHANGED: 'linearChanged', LOADED: 'loaded', LOG: 'log', MIDPOINT: 'midpoint', PAUSED: 'pause', RESUMED: 'resume', SKIPPABLE_STATE_CHANGED: 'skippableStateChanged', SKIPPED: 'skip', STARTED: 'start', THIRD_QUARTILE: 'thirdQuartile', USER_CLOSE: 'userClose', VIDEO_CLICKED: 'videoClicked', VIDEO_ICON_CLICKED: 'videoIconClicked', VOLUME_CHANGED: 'volumeChange', VOLUME_MUTED: 'mute' } },
          AdsManagerLoadedEvent: { Type: { ADS_MANAGER_LOADED: 'adsManagerLoaded' } },
          ViewMode: { NORMAL: 'normal', FULLSCREEN: 'fullscreen' },
          UiElements: { AD_ATTRIBUTION: 'adAttribution', COUNTDOWN: 'countdown' },
        };
        ima.ImaSdkSettings.VpaidMode = { DISABLED: 0, ENABLED: 1, INSECURE: 2 };
        W.google = W.google || {};
        W.google.ima = ima;
      }],
      [/google-analytics\.com\/(?:analytics|ga)\.js|googletagmanager\.com\/(?:gtm\.js|gtag\/js)|\/urchin\.js/, () => {
        function Tracker() {}
        Tracker.prototype = { get: noop, set: noop, send: noop };
        const name = W.GoogleAnalyticsObject || 'ga', queue = W[name];
        const ga = function () {
          const args = [...arguments], last = args[args.length - 1];
          let fn;
          if (last instanceof Object && typeof last.hitCallback === 'function') fn = last.hitCallback;
          else if (typeof last === 'function') fn = () => last(ga.create());
          else { const i = args.indexOf('hitCallback'); if (i !== -1 && typeof args[i + 1] === 'function') fn = args[i + 1]; }
          if (fn) try { fn(); } catch (e) {}
        };
        O.assign(ga, { create: () => new Tracker(), getByName: () => new Tracker(), getAll: () => [new Tracker()], remove: noop, loaded: true });
        if (typeof queue !== 'function' || !queue.loaded) W[name] = ga;
        const dl = W.dataLayer;
        const callback = (item) => {
          if (!(item instanceof Object)) return;
          for (const o of [item, item[2]]) {
            if (!(o instanceof Object)) continue;
            for (const k of ['eventCallback', 'event_callback']) if (typeof o[k] === 'function') { setTimeout_(o[k], 1); o[k] = noop; }
          }
        };
        if (dl instanceof Object) {
          if (dl.hide instanceof Object && typeof dl.hide.end === 'function') { dl.hide.end(); dl.hide.end = noop; }
          if (typeof dl.push === 'function' && !natives.has(dl.push)) {
            $.wrap(dl, 'push', (t, self, args) => { callback(args[0]); return apply(t, self, args); });
            if (Array.isArray(dl)) for (const item of dl.slice()) callback(item);
          }
        }
        if (queue && Array.isArray(queue.q)) { const q = queue.q.slice(); queue.q.length = 0; for (const entry of q) ga(...entry); }
      }],
      [/amazon-adsystem\.com\/aax2\/apstag\.js/, () => {
        const queue = W.apstag && Array.isArray(W.apstag._Q) ? W.apstag._Q.slice() : [];
        const apstag = { _Q: [], init: noop, setDisplayBids: noop, targetingKeys: noopArray, fetchBids(config, cb) { if (typeof cb === 'function') setTimeout_(() => cb([]), 1); } };
        W.apstag = apstag;
        for (const [method, args] of queue) { try { apstag[method](...args); } catch (e) {} }
      }],
      [/(?:fuckadblock|blockadblock)[\w.-]*\.js/i, () => fab()],
    ];
    // FuckAdBlock・BlockAdBlock：いつでも「広告ブロックなし」と答える
    const fab = () => {
      function Fab() {}
      Fab.prototype = { check: noop, clearEvent: noop, emitEvent: noop, on(detected, fn) { if (!detected && typeof fn === 'function') setTimeout_(fn, 1); return this; }, onDetected() { return this; }, onNotDetected(fn) { if (typeof fn === 'function') setTimeout_(fn, 1); return this; }, setOption: noopThis, options: { set: noopThis, get: noopNull } };
      const instance = new Fab();
      for (const k of ['FuckAdBlock', 'BlockAdBlock']) try { W[k] = Fab; } catch (e) {}
      for (const k of ['fuckAdBlock', 'blockAdBlock', 'sniffAdBlock']) try { W[k] = instance; } catch (e) {}
    };
    $.fab = fab;
    const surrogate = (url) => { for (const [re, fn] of surrogates) if (re.test(url)) { try { fn(); } catch (e) {} return; } };

    // 1. 止めたスクリプト・画像の error を、ページより先に受けて load にする（onerror で検出させない）
    W.addEventListener('error', (e) => {
      const t = e.target;
      if (!t || t === W) return;
      const name = t.nodeName;
      if (name !== 'SCRIPT' && name !== 'IMG' && name !== 'LINK' && name !== 'IFRAME') return;
      const url = t.src || t.href || '';
      if (!isAd(url) && !adPath.test(url)) return;
      e.stopImmediatePropagation();
      if (name === 'SCRIPT') surrogate(url);
      apply(dispatch, t, [new Event_('load')]);
    }, true);

    // 2. fetch：止めた広告の通信の失敗は、空の成功にする。スクリプトの差し込みの書き換えもここで行う
    $.wrap(W, 'fetch', (target, self, args) => {
      let details;
      let transforms = null;
      if ($.fetchHooks.length) {
        details = $.fetchDetails(args);
        for (const hook of $.fetchHooks) {
          const r = hook(details);
          if (!r) continue;
          if (r.prevent) return Promise.resolve(r.prevent());
          (transforms || (transforms = [])).push(r.transform);
        }
      }
      let p = apply(target, self, args);
      if (transforms) {
        p = apply(then_, p, [(response) => apply(then_, response.clone().text(), [(text) => {
          let out = text;
          for (const t of transforms) out = t(out);
          return out === text ? response : $.response(out, response);
        }, () => response])]);
      }
      const url = details ? details.url : $.abs(args[0] instanceof Request ? args[0].url : args[0]);
      if (isAd(url)) p = apply(then_, p, [undefined, (err) => { if (err instanceof TypeError) return $.response(''); throw err; }]);
      return p;
    });

    // 3. XHR：広告のホストへは送らずに空の成功を返す。スクリプトの差し込みが応答を書き換える
    $.wrap(XHRp, 'open', (target, self, args) => {
      const state = { url: $.abs(args[1]), method: String(args[0] || 'GET').toUpperCase() };
      for (const hook of $.xhrHooks) {
        const r = hook(state);
        if (!r) continue;
        if (r.prevent !== undefined) state.fake = r.prevent;
        else (state.transforms || (state.transforms = [])).push(r.transform);
      }
      if (state.fake === undefined && isAd(state.url)) state.fake = '';
      $.xhr.set(self, state);
      return apply(target, self, args);
    });
    $.wrap(XHRp, 'send', (target, self, args) => {
      const state = $.xhr.get(self);
      if (!state || state.fake === undefined) return apply(target, self, args);
      state.done = true;
      setTimeout_(() => {
        for (const type of ['readystatechange', 'load', 'loadend']) apply(dispatch, self, [new Event_(type)]);
      }, 1);
    });
    for (const key of ['readyState', 'status', 'statusText', 'responseText', 'response', 'responseURL']) {
      const d = getDesc(XHRp, key);
      if (!d || typeof d.get !== 'function') continue;
      const get = new Proxy(d.get, { apply(t, self, args) {
        const state = $.xhr.get(self);
        if (state && state.done) {
          switch (key) {
            case 'readyState': return 4;
            case 'status': return 200;
            case 'statusText': return 'OK';
            case 'responseURL': return state.url;
            default: return self.responseType === 'json' ? null : state.fake;
          }
        }
        if (state && state.transforms && (key === 'response' || key === 'responseText') && apply(getReadyState, self, []) === 4) {
          if (state.out === undefined) {
            const type = self.responseType;
            if (type === '' || type === 'text') {
              let text = apply(getText, self, []);
              for (const f of state.transforms) text = f(text);
              state.out = text;
            } else if (type === 'json') {
              let text = apply(JSONstringify, JSON, [apply(t, self, args)]);
              for (const f of state.transforms) text = f(text);
              try { state.out = apply(JSONparse, JSON, [text]); } catch (e) { state.out = null; }
            } else {
              return apply(t, self, args);
            }
          }
          return state.out;
        }
        return apply(t, self, args);
      } });
      natives.set(get, d.get);
      defineProperty(XHRp, key, { get, set: d.set, enumerable: d.enumerable, configurable: d.configurable });
    }
    const getReadyState = natives.get(getDesc(XHRp, 'readyState').get);
    const getText = natives.get(getDesc(XHRp, 'responseText').get);
    """#

    /// 各スクリプト。名前は ScriptletIndex の正式な名前。`$` は core のもの
    static let scriptlets: [String: String] = [
        // 任意の値（`json:`）は自分の信用するリストの `trusted-set-constant` だけ。ふつうのリスト（EasyList など、毎日取り直す）の
        // `set-constant` は決まった値に限る（uBlock Origin と同じ。リストの 1 行で、任意のサイトの設定を任意の値に書き換えさせない）
        "set-constant": setConstant(trusted: false),
        "trusted-set-constant": setConstant(trusted: true),
        "abort-on-property-read": #"""
        function (chain) {
          if (!chain) return;
          $.arm();
          const trap = (owner, rest) => {
            const i = rest.indexOf('.');
            const prop = i === -1 ? rest : rest.slice(0, i);
            const next = i === -1 ? '' : rest.slice(i + 1);
            let value = owner[prop];
            if (next && value instanceof Object) { trap(value, next); return; }
            try {
              Object.defineProperty(owner, prop, { configurable: true,
                get() { if (!next) $.abort(); return value; },
                set(v) { value = v; if (next && v instanceof Object) trap(v, next); } });
            } catch (e) {}
          };
          trap(window, chain);
        }
        """#,
        "abort-on-property-write": #"""
        function (prop) {
          if (!prop) return;
          $.arm();
          let owner = window;
          const parts = prop.split('.');
          for (const p of parts.slice(0, -1)) { owner = owner[p]; if (!(owner instanceof Object)) return; }
          const key = parts[parts.length - 1];
          try { delete owner[key]; } catch (e) {}
          try { Object.defineProperty(owner, key, { configurable: true, set() { $.abort(); } }); } catch (e) {}
        }
        """#,
        "abort-current-script": #"""
        function (target, needle, context) {
          if (!target) return;
          $.arm();
          const reNeedle = $.regex(needle), reContext = $.regex(context);
          let owner = window, chain = target;
          for (;;) {
            const i = chain.indexOf('.');
            if (i === -1) break;
            owner = owner[chain.slice(0, i)];
            if (!(owner instanceof Object)) return;
            chain = chain.slice(i + 1);
          }
          const desc = Object.getOwnPropertyDescriptor(owner, chain);
          // 自分のプロパティでなければ（document.createElement など）、原型から読んだ値を持つ
          let value = desc ? desc.value : owner[chain];
          const validate = () => {
            const s = document.currentScript;
            if (!(s instanceof HTMLScriptElement)) return;
            if (context && !reContext.test(s.src)) return;
            const text = s.src && !s.textContent ? s.src : s.textContent;
            if (needle && !reNeedle.test(text)) return;
            $.abort();
          };
          try {
            Object.defineProperty(owner, chain, { configurable: true,
              get() { validate(); return desc && desc.get ? desc.get.call(owner) : value; },
              set(v) { validate(); if (desc && desc.set) desc.set.call(owner, v); else value = v; } });
          } catch (e) {}
        }
        """#,
        "abort-on-stack-trace": #"""
        function (chain, needle) {
          if (!chain) return;
          $.arm();
          const test = $.needle(needle);
          let owner = window;
          const parts = chain.split('.');
          for (const p of parts.slice(0, -1)) { owner = owner[p]; if (!(owner instanceof Object)) return; }
          const key = parts[parts.length - 1];
          let value = owner[key];
          const check = () => { if (test(new Error().stack || '')) $.abort(); };
          try { Object.defineProperty(owner, key, { configurable: true, get() { check(); return value; }, set(v) { check(); value = v; } }); } catch (e) {}
        }
        """#,
        "json-prune": #"""
        function (prunePaths, needlePaths) {
          const paths = (prunePaths || '').split(/\s+/).filter(Boolean), needles = (needlePaths || '').split(/\s+/).filter(Boolean);
          if (!paths.length) return;
          $.wrap(JSON, 'parse', (t, self, args) => {
            const o = Reflect.apply(t, self, args);
            $.prune(o, paths, needles);
            return o;
          });
          $.wrap(Response.prototype, 'json', (t, self, args) => Reflect.apply(t, self, args).then((o) => { $.prune(o, paths, needles); return o; }));
        }
        """#,
        "json-prune-fetch-response": #"""
        function (prunePaths, needlePaths, ...extra) {
          const paths = (prunePaths || '').split(/\s+/).filter(Boolean), needles = (needlePaths || '').split(/\s+/).filter(Boolean);
          if (!paths.length) return;
          const props = $.props($.named(extra).propsToMatch);
          $.fetchHooks.push((d) => $.matches(props, d) ? { transform: (text) => $.pruneText(text, paths, needles) } : null);
        }
        """#,
        "json-prune-xhr-response": #"""
        function (prunePaths, needlePaths, ...extra) {
          const paths = (prunePaths || '').split(/\s+/).filter(Boolean), needles = (needlePaths || '').split(/\s+/).filter(Boolean);
          if (!paths.length) return;
          const props = $.props($.named(extra).propsToMatch);
          $.xhrHooks.push((d) => $.matches(props, d) ? { transform: (text) => $.pruneText(text, paths, needles) } : null);
        }
        """#,
        "trusted-replace-fetch-response": #"""
        function (pattern, replacement, propsToMatch) {
          if (!pattern) return;
          const re = pattern === '*' ? null : $.regex(pattern, 'gms');
          const props = $.props(propsToMatch);
          $.fetchHooks.push((d) => $.matches(props, d) ? { transform: (text) => re ? text.replace(re, replacement || '') : (replacement || '') } : null);
        }
        """#,
        "trusted-replace-xhr-response": #"""
        function (pattern, replacement, propsToMatch) {
          if (!pattern) return;
          const re = pattern === '*' ? null : $.regex(pattern, 'gms');
          const props = $.props(propsToMatch);
          $.xhrHooks.push((d) => $.matches(props, d) ? { transform: (text) => re ? text.replace(re, replacement || '') : (replacement || '') } : null);
        }
        """#,
        "prevent-fetch": #"""
        function (propsToMatch, responseBody, responseType) {
          const props = $.props(propsToMatch);
          const body = { emptyObj: '{}', emptyArr: '[]', emptyStr: '', '': '' }[responseBody || ''];
          if (body === undefined && responseBody !== 'true' && responseBody !== 'false') return;
          const text = body === undefined ? responseBody : body;
          $.fetchHooks.push((d) => $.matches(props, d) ? { prevent: () => {
            const r = $.response(text);
            if (responseType === 'opaque' || responseType === 'cors' || responseType === 'basic') { try { Object.defineProperty(r, 'type', { value: responseType }); } catch (e) {} }
            try { Object.defineProperty(r, 'url', { value: d.url }); } catch (e) {}
            return r;
          } } : null);
        }
        """#,
        "prevent-xhr": #"""
        function (propsToMatch, directive) {
          const props = $.props(propsToMatch);
          const body = { emptyObj: '{}', emptyArr: '[]', '': '' }[directive || ''];
          $.xhrHooks.push((d) => $.matches(props, d) ? { prevent: body === undefined ? '' : body } : null);
        }
        """#,
        "no-setTimeout-if": timerDefuser("setTimeout"),
        "no-setInterval-if": timerDefuser("setInterval"),
        "adjust-setTimeout": timerBooster("setTimeout"),
        "adjust-setInterval": timerBooster("setInterval"),
        "prevent-addEventListener": #"""
        function (type, pattern) {
          const testType = $.needle(type), testHandler = $.needle(pattern);
          $.wrap(EventTarget.prototype, 'addEventListener', (t, self, args) => {
            if ((!type || testType(args[0])) && (!pattern || testHandler($.text(args[1])))) return;
            return Reflect.apply(t, self, args);
          });
        }
        """#,
        "remove-attr": #"""
        function (attrs, selector, behavior) {
          const names = (attrs || '').split(/\s*\|\s*/).filter(Boolean);
          if (!names.length) return;
          const query = selector || names.map((n) => `[${CSS.escape(n)}]`).join(',');
          const run = () => { try { for (const el of document.querySelectorAll(query)) for (const n of names) if (el.hasAttribute(n)) el.removeAttribute(n); } catch (e) {} };
          $.when(behavior, () => { run(); if ((behavior || '').includes('stay')) $.observe(run, true, names); });
        }
        """#,
        "remove-class": #"""
        function (classes, selector, behavior) {
          const names = (classes || '').split(/\s*\|\s*/).filter(Boolean);
          if (!names.length) return;
          const query = selector || names.map((n) => `.${CSS.escape(n)}`).join(',');
          // 付いているときだけ外す（外すだけでも属性の変化として知らされ、見張りが回り続けるため）
          const run = () => { try { for (const el of document.querySelectorAll(query)) if (names.some((n) => el.classList.contains(n))) el.classList.remove(...names); } catch (e) {} };
          $.when(behavior, () => { run(); if ((behavior || '').includes('stay')) $.observe(run, true, ['class']); });
        }
        """#,
        "noeval": #"""
        function () { $.wrap(window, 'eval', () => undefined); }
        """#,
        "noeval-if": #"""
        function (needle) {
          const test = $.needle(needle);
          $.wrap(window, 'eval', (t, self, args) => test(String(args[0])) ? undefined : Reflect.apply(t, self, args));
        }
        """#,
        "set-cookie": #"""
        function (name, value, path) {
          if (!name) return;
          const allowed = /^(?:true|false|yes|no|y|n|ok|on|off|accept|accepted|reject|rejected|allow|deny|necessary|essential|nonessential|hide|hidden|dismiss|dismissed|\d{1,5}|)$/i;
          if (!allowed.test(value || '') || /;/.test(value || '')) return;
          // path は `/` か `none` だけ（ほかの文字で `; domain=` などの属性を足させない）
          if (path && path !== '/' && path !== 'none') return;
          const cookie = `${encodeURIComponent(name)}=${encodeURIComponent(value || '')}; path=${path === 'none' ? '' : '/'}`;
          if (document.cookie.split(/;\s*/).includes(`${encodeURIComponent(name)}=${encodeURIComponent(value || '')}`)) return;
          try { document.cookie = cookie; } catch (e) {}
        }
        """#,
        "set-local-storage-item": storageItem("localStorage"),
        "set-session-storage-item": storageItem("sessionStorage"),
        "remove-cookie": #"""
        function (needle) {
          const test = $.needle(needle);
          const run = () => {
            for (const part of document.cookie.split(/;\s*/)) {
              const name = part.split('=')[0];
              if (!name || (needle && !test(name))) continue;
              for (const domain of ['', `; domain=${location.hostname}`, `; domain=.${location.hostname}`]) document.cookie = `${name}=; max-age=-1; path=/${domain}`;
            }
          };
          run();
          window.addEventListener('beforeunload', run);
        }
        """#,
        "no-window-open-if": #"""
        function (pattern) {
          const test = $.needle(pattern);
          $.wrap(window, 'open', (t, self, args) => test(String(args[0] || '')) ? null : Reflect.apply(t, self, args));
        }
        """#,
        "remove-node-text": nodeText(replace: false),
        "trusted-replace-node-text": nodeText(replace: true),
        "nofab": #"""
        function () { $.fab(); }
        """#,
        "nobab": #"""
        function () { $.fab(); }
        """#,
    ]

    private static func setConstant(trusted: Bool) -> String {
        setConstantSource.replacingOccurrences(of: "/*JSON*/", with: trusted
            ? "else if (raw && raw.startsWith('json:')) { try { value = JSON.parse(raw.slice(5)); } catch (e) { return; } }"
            : "")
    }

    private static let setConstantSource = #"""
    function (chain, raw, ...extra) {
      if (!chain) return;
      const values = { undefined: undefined, false: false, true: true, null: null, "''": '', '""': '', emptyStr: '', '': '',
        noopFunc: function () {}, trueFunc: function () { return true; }, falseFunc: function () { return false; },
        throwFunc: function () { throw new Error(); }, emptyArr: [], emptyObj: {}, '[]': [], '{}': {},
        noopCallbackFunc: function () { return function () {}; }, yes: 'yes', no: 'no', '-1': -1, '-0': -0 };
      let value;
      if (Object.prototype.hasOwnProperty.call(values, raw)) value = values[raw];
      else if (/^\d+$/.test(raw) && Number(raw) <= 0x7FFF) value = Number(raw);
      /*JSON*/
      else return;
      const as = extra[0];
      if (as === 'asFunction') { const v = value; value = function () { return v; }; }
      else if (as === 'asCallback') { const v = value; value = function () { return function () { return v; }; }; }
      else if (as === 'asResolved') value = Promise.resolve(value);
      else if (as === 'asRejected') value = Promise.reject(value);
      let aborted = false;
      const mustAbort = (v) => aborted || (aborted = v !== undefined && v !== null && value !== undefined && value !== null && typeof v !== typeof value);
      const trapProp = (owner, prop, configurable, handler) => {
        if (handler.init(configurable ? owner[prop] : value) === false) return;
        const d = Object.getOwnPropertyDescriptor(owner, prop);
        let prevGet, prevSet;
        if (d instanceof Object) {
          if (d.configurable === false) return;
          owner[prop] = value;
          if (typeof d.get === 'function') prevGet = d.get;
          if (typeof d.set === 'function') prevSet = d.set;
        }
        try {
          Object.defineProperty(owner, prop, { configurable, enumerable: d ? d.enumerable : true,
            get() { if (prevGet) prevGet.call(owner); return handler.get(); },
            set(a) { if (prevSet) prevSet.call(owner, a); handler.set(a); } });
        } catch (e) {}
      };
      const trapChain = (owner, chain) => {
        const i = chain.indexOf('.');
        if (i === -1) {
          let normal;
          trapProp(owner, chain, false, {
            init(v) { if (mustAbort(v)) return false; normal = v; return true; },
            get() { return aborted ? normal : value; },
            set(a) { if (!mustAbort(a)) return; normal = a; },
          });
          return;
        }
        const prop = chain.slice(0, i), rest = chain.slice(i + 1), v = owner[prop];
        if (v instanceof Object || (typeof v === 'object' && v !== null)) { trapChain(v, rest); return; }
        let current;
        trapProp(owner, prop, true, {
          init(v) { current = v; return true; },
          get() { return current; },
          set(a) { current = a; if (a instanceof Object) trapChain(a, rest); },
        });
      };
      trapChain(window, chain);
    }
    """#

    private static func timerDefuser(_ name: String) -> String {
        """
        function (needle, delay) {
          const testNeedle = $.needle(needle || '');
          let testDelay = () => true;
          if (delay) { const not = delay.startsWith('!'); const n = Number(not ? delay.slice(1) : delay); testDelay = (d) => (Number(d) === n) !== not; }
          $.wrap(window, '\(name)', (t, self, args) => {
            if ((!needle || testNeedle($.text(args[0]))) && testDelay(args[1])) args[0] = function () {};
            return Reflect.apply(t, self, args);
          });
        }
        """
    }

    private static func timerBooster(_ name: String) -> String {
        """
        function (needle, delay, boost) {
          const testNeedle = $.needle(needle || '');
          const any = delay === '*';
          const d = delay === undefined || delay === '' ? 1000 : Number(delay);
          let b = boost === undefined || boost === '' ? 0.05 : Number(boost);
          if (!(b >= 0.001 && b <= 50)) b = 0.05;
          $.wrap(window, '\(name)', (t, self, args) => {
            if ((any || Number(args[1]) === d) &&(!needle || testNeedle($.text(args[0])))) args[1] = Number(args[1]) * b;
            return Reflect.apply(t, self, args);
          });
        }
        """
    }

    private static func storageItem(_ storage: String) -> String {
        """
        function (key, value) {
          if (!key) return;
          let s;
          try { s = window.\(storage); } catch (e) { return; }
          if (value === '$remove$') { try { s.removeItem(key); } catch (e) {} return; }
          const values = { undefined: 'undefined', null: 'null', false: 'false', true: 'true', emptyArr: '[]', emptyObj: '{}', '': '', yes: 'yes', no: 'no', on: 'on', off: 'off', accept: 'accept', accepted: 'accepted', reject: 'reject', rejected: 'rejected' };
          let v = Object.prototype.hasOwnProperty.call(values, value) ? values[value] : (/^\\d+$/.test(value) && Number(value) <= 0x7FFF ? value : undefined);
          if (v === undefined) return;
          try { if (s.getItem(key) !== v) s.setItem(key, v); } catch (e) {}
        }
        """
    }

    /// `remove-node-text`・`replace-node-text`。読み込みの途中（スクリプトが動く前）に、当たる文字を消す・置き換える
    private static func nodeText(replace: Bool) -> String {
        """
        function (nodeName, pattern\(replace ? ", replacement" : ""), ...extra) {
          if (!nodeName || !pattern) return;
          const reName = nodeName.startsWith('/') ? $.regex(nodeName) : null;
          const nameOK = (n) => reName ? reName.test(n) : n === nodeName.toLowerCase();
          const re = $.regex(pattern, 'gms');
          const opts = $.named(extra);
          const condition = opts.condition ? $.regex(opts.condition) : null;
          let count = opts.sedCount ? Number(opts.sedCount) : Infinity;
          const handle = (node) => {
            const text = node.textContent;
            if (!text || count <= 0) return;
            if (condition && !condition.test(text)) return;
            re.lastIndex = 0;
            if (!re.test(text)) return;
            re.lastIndex = 0;
            node.textContent = \(replace ? "text.replace(re, replacement || '')" : "''");
            count--;
          };
          const check = (node) => {
            if (node.nodeType === 3) { const p = node.parentNode; if (p && nameOK(p.nodeName.toLowerCase())) handle(node); }
            else if (node.nodeType === 1 && nameOK(node.nodeName.toLowerCase())) handle(node);
          };
          if (document.documentElement && !reName) for (const el of document.querySelectorAll(nodeName)) check(el);
          $.observe((records) => { for (const r of records) for (const n of r.addedNodes) check(n); }, false);
        }
        """
    }

    /// 1 つの WKUserScript の本文。`plan` はホスト名 → 呼び出しの番号（`""` はどのホストか分からない枠）
    static func source(calls: [[String]], plan: [String: [Int]], extra: String = "") -> String {
        var used = Set<Int>()
        for ids in plan.values { used.formUnion(ids) }
        // 使うものだけを番号を詰めて入れる（範囲の外の番号は捨てる）
        let order = used.filter(calls.indices.contains).sorted()
        var renumber: [Int: Int] = [:]
        for (i, id) in order.enumerated() { renumber[id] = i }
        let selected = order.map { calls[$0] }
        let names = Set(selected.compactMap(\.first))
        let functions = names.sorted().compactMap { name in scriptlets[name].map { "\(json(name)):\($0)" } }.joined(separator: ",\n")
        let planJSON = "{" + plan.keys.sorted().map { key in
            json(key) + ":[" + plan[key]!.compactMap { renumber[$0] }.map(String.init).joined(separator: ",") + "]"
        }.joined(separator: ",") + "}"
        let callsJSON = "[" + selected.map { call in "[" + call.map(json).joined(separator: ",") + "]" }.joined(separator: ",") + "]"
        return """
        (() => {
        'use strict';
        \(core)
        \(extra)
        const S = {\(functions)};
        const C = \(callsJSON), P = \(planJSON);
        let h = location.hostname;
        if (!h) { try { h = new URL(location.ancestorOrigins[0]).hostname; } catch (e) {} }
        for (const i of (P[h] || P[''] || [])) { const c = C[i]; try { if (S[c[0]]) S[c[0]](...c.slice(1)); } catch (e) {} }
        })();
        """
    }

    private static func json(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s], options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
        let text = String(decoding: data, as: UTF8.self)
        // `[...]` の中身。U+2028・U+2029 は JS の文字列に入れられるが、念のため逃がす
        return String(text.dropFirst().dropLast()).replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }
}
