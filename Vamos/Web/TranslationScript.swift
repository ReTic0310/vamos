import WebKit

/// 翻訳（F-21、9.14）のページ側。専用の隔離した世界で動かす（ページの世界からは見えず、ページのスクリプトに原文や訳文を触らせない）。
/// 常駐はせず、利用者が「このページを翻訳」を選んだときにだけ入れる。状態はその世界の `window.__vamosTranslate` に持つ
@MainActor
enum TranslationScript {
    static let world = WKContentWorld.world(name: "vamos-translate")
    static let handlerName = "vamosTranslate"
    /// 1 回に集める文の数の上限（大きなページで固まらないように。残りは次の回に集める）
    static let batchLimit = 400

    /// 入れる（2 回目からは何もしない）。`callAsyncJavaScript` の本文として使う
    static let install = """
    if (window.__vamosTranslate) return true;
    const SKIP = new Set(['script', 'style', 'noscript', 'code', 'pre', 'kbd', 'samp', 'var', 'textarea', 'input', 'select', 'option', 'template', 'svg', 'math', 'canvas', 'iframe']);
    const entries = [];            // 番号 → { node, original, lead, trail, translated }
    let indexOf = new WeakMap();   // 文字のノード → 番号
    let active = false, observer = null, timer = null;
    const post = (type) => { try { window.webkit.messageHandlers.\(handlerName).postMessage(type); } catch (e) {} };
    const skipped = (element) => {
      for (let e = element; e; e = e.parentElement) {
        if (SKIP.has(e.localName)) return true;
        if (e.isContentEditable) return true;
        if (e.getAttribute('translate') === 'no' || e.classList.contains('notranslate')) return true;
      }
      return false;
    };
    // 文字（どの言語の字でも）を含むノードだけ。数字や記号だけのものは訳さない
    const hasWords = (text) => /\\p{L}/u.test(text);
    const collect = (limit) => {
      const out = [];
      if (!document.body) return out;
      const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      for (let node = walker.nextNode(); node && out.length < limit; node = walker.nextNode()) {
        const value = node.nodeValue;
        if (!value || !hasWords(value)) continue;
        const known = indexOf.get(node);
        const entry = known === undefined ? undefined : entries[known];
        if (entry) {
          // 訳したまま、または訳す途中なら飛ばす。ページが書き換えていたら、新しい原文として訳し直す
          if (value === entry.translated || (entry.translated === null && value === entry.original)) continue;
        }
        if (!node.parentElement || skipped(node.parentElement)) continue;
        const text = value.trim();
        const lead = value.slice(0, value.length - value.trimStart().length);
        const trail = value.slice(value.trimEnd().length);
        const index = entries.length;
        entries.push({ node, original: value, lead, trail, translated: null });
        indexOf.set(node, index);
        out.push([index, text]);
      }
      return out;
    };
    const quiet = (work) => {
      work();
      // 自分で書き換えた分の知らせは捨てる（書き戻すたびに集め直さない）
      if (observer) observer.takeRecords();
    };
    window.__vamosTranslate = {
      isActive: () => active,
      sample: () => (document.body ? document.body.innerText : '').slice(0, 3000),
      start: () => {
        active = true;
        if (!observer) {
          observer = new MutationObserver(() => {
            if (!active) return;
            clearTimeout(timer);
            timer = setTimeout(() => post('more'), 600);
          });
        }
        observer.observe(document.body || document.documentElement, { childList: true, subtree: true, characterData: true });
      },
      collect: (limit) => collect(limit),
      apply: (pairs) => quiet(() => {
        if (!active) return;
        for (const [index, text] of pairs) {
          const entry = entries[index];
          if (!entry || entry.node.nodeValue !== entry.original) continue;
          entry.translated = entry.lead + text + entry.trail;
          entry.node.nodeValue = entry.translated;
        }
      }),
      restore: () => quiet(() => {
        active = false;
        clearTimeout(timer);
        if (observer) observer.disconnect();
        for (const entry of entries) {
          // ページがその後に書き換えたものはそのままにする
          if (entry.translated !== null && entry.node.nodeValue === entry.translated) entry.node.nodeValue = entry.original;
        }
        entries.length = 0;
        indexOf = new WeakMap();
      }),
    };
    // 戻る・進むでキャッシュから戻ったページは、訳したまま戻る。アプリ側の印を合わせる
    window.addEventListener('pageshow', (event) => { if (event.persisted && active) post('restored'); });
    return true;
    """
}
