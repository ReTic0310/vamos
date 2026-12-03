import WebKit

/// パスワードの保存と自動入力（9.7）のページ側。専用の隔離した世界（`vamos-passwords`）で、すべての枠に入れる。
/// ページの世界からはこのスクリプトも受け口も見えない。ページに渡るのは、利用者が選んで入力欄に入った値だけ。
/// - ログインの欄（パスワードの欄と、その前にある ID の欄。ID だけを先に聞く画面の欄）にフォーカスが来たら、欄の位置を送る
/// - 送信（フォームの送信、送信ボタンの押下、パスワード欄での Enter、値の入ったパスワード欄が消える・ページを離れる）を 1 回だけ送る
/// - 読み込んだだけでは何も入れない。アプリが `fill` を呼んだときだけ入れる
@MainActor
enum PasswordScript {
    static let world = WKContentWorld.world(name: "vamos-passwords")
    static let handlerName = "vamosPassword"

    static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }

    /// その枠の欄に入れる（`callAsyncJavaScript` の本文）。枠のオリジンが `origin` と違えば何もしない
    static let fill = "return window.__vamosPasswords ? window.__vamosPasswords.fill(field, origin, username, password) : false"
    /// 一番上の枠で、指定したオリジンの iframe の位置を探す（別オリジンの枠の欄の位置を、一番上の座標に直すため）
    static let frameRect = "return window.__vamosPasswords ? window.__vamosPasswords.frameRect(origin) : null"
    /// 候補を閉じた（キーを横取りしない）
    static let menuClosed = "if (window.__vamosPasswords) window.__vamosPasswords.menuClosed(); return true"

    static let source = #"""
    (() => {
      'use strict';
      if (window.__vamosPasswords) return;
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vamosPassword;
      if (!handler) return;
      const post = (m) => { try { return Promise.resolve(handler.postMessage(m)); } catch (e) { return Promise.resolve(null); } };

      // 欄の番号（アプリへは要素ではなく番号を渡す）
      const ids = new WeakMap();
      const byID = new Map();
      let nextID = 1;
      const idOf = (el) => {
        let id = ids.get(el);
        if (!id) { id = nextID++; ids.set(el, id); byID.set(id, new WeakRef(el)); }
        return id;
      };
      const elementOf = (id) => { const ref = byID.get(id); return ref ? ref.deref() : undefined; };

      const isInput = (el) => !!el && el.nodeType === 1 && el.localName === 'input';
      const isPassword = (el) => isInput(el) && el.type === 'password';
      const isText = (el) => isInput(el) && (el.type === 'text' || el.type === 'email' || el.type === 'tel');
      const visible = (el) => el.getClientRects().length > 0 && getComputedStyle(el).visibility !== 'hidden';
      // 利用者に見えている（大きさがあり、透明でなく、画面の外へ出していない）
      const shown = (el) => {
        if (!visible(el)) return false;
        const r = el.getBoundingClientRect();
        // 位置は文書の座標で見る（スクロールして見えなくなっただけの欄は見えているものとする）
        const left = r.left + scrollX, top = r.top + scrollY;
        // 右・下へのはみ出しは見ない（中のスクロールの箱の下にある欄は、文書の大きさの外に見えても利用者は見られる）
        if (r.width < 4 || r.height < 4 || left + r.width <= 0 || top + r.height <= 0) return false;
        for (let node = el; node && node.nodeType === 1; node = node.parentElement) {
          if (parseFloat(getComputedStyle(node).opacity) < 0.1) return false;
        }
        return true;
      };
      const tokens = (el) => (el.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/);
      const scopeOf = (el) => el.form || el.getRootNode();
      const inputsOf = (scope) => scope.elements ? Array.from(scope.elements).filter(isInput) : Array.from(scope.querySelectorAll('input'));

      // パスワード欄の ID の欄：その前にある、いちばん近い見える文字の欄。なければ autocomplete="username" の欄（隠れていてもよい）
      const usernameFor = (pw) => {
        const inputs = inputsOf(scopeOf(pw));
        for (let i = inputs.indexOf(pw) - 1; i >= 0; i--) {
          if (isText(inputs[i]) && visible(inputs[i])) return inputs[i];
        }
        return inputs.find((el) => isText(el) && (tokens(el).includes('username') || tokens(el).includes('email'))) || null;
      };
      const passwordsIn = (scope) => inputsOf(scope).filter(isPassword);
      // ID の欄のあとにあるパスワード欄
      const passwordFor = (el) => passwordsIn(scopeOf(el)).find((pw) => usernameFor(pw) === el) || null;
      // ID だけを先に聞く画面の欄
      const isUsernameOnly = (el) => {
        if (!isText(el)) return false;
        const scope = scopeOf(el);
        if (passwordsIn(scope).length) return false;
        const t = tokens(el);
        if (t.includes('username') || t.includes('webauthn')) return true;
        const named = /user|email|login/i.test((el.name || '') + ' ' + (el.id || ''));
        return named && inputsOf(scope).filter((x) => isText(x) && visible(x)).length === 1;
      };
      const classify = (el) => {
        if (isPassword(el)) return { kind: 'password', hasPassword: true };
        if (!isText(el)) return null;
        if (passwordFor(el)) return { kind: 'username', hasPassword: true };
        if (isUsernameOnly(el)) return { kind: 'username', hasPassword: false };
        return null;
      };

      // 送信の中身（パスワードと ID）
      let snapshot = null;      // { username, password }
      let watched = null;       // 値の入ったパスワード欄（消えたら送信とみなす）
      const posted = new Set();
      const choosePassword = (pws) => {
        const filled = pws.filter((p) => p.value);
        return filled.find((p) => tokens(p).includes('new-password')) || filled[0] || null;
      };
      const take = (pw) => {
        const user = usernameFor(pw);
        return { username: user ? user.value : '', password: pw.value };
      };
      const send = (values) => {
        if (!values || !values.password) return;
        const key = values.username + '\u0000' + values.password;
        if (posted.has(key)) return;
        posted.add(key);
        post({ type: 'submit', origin: location.origin, username: values.username, password: values.password });
      };
      const sendUsername = (el) => {
        if (!el || !el.value) return;
        const key = 'u\u0000' + el.value;
        if (posted.has(key)) return;
        posted.add(key);
        post({ type: 'username', origin: location.origin, username: el.value });
      };
      const submitScope = (scope) => {
        const pw = choosePassword(passwordsIn(scope));
        if (pw) { send(take(pw)); return true; }
        const user = inputsOf(scope).find(isUsernameOnly);
        if (user) sendUsername(user);
        return false;
      };
      // 値の入ったパスワード欄が消えた（画面を書き換えるログイン）。DOM の変化は、見張る欄があるあいだだけ見る
      // （ふだんからすべての枠で見ると、ページが DOM を書き換えるたびに記録を作らせてしまう）
      let observer = null;
      const unwatch = () => {
        watched = null;
        if (observer) { observer.disconnect(); observer = null; }
      };
      const watch = (el) => {
        watched = el;
        if (observer) return;
        observer = new MutationObserver(() => {
          if (watched && !watched.isConnected) { const values = snapshot; unwatch(); send(values); }
        });
        observer.observe(document, { childList: true, subtree: true });
      };
      const remember = (el) => {
        if (isPassword(el)) {
          if (el.value) { snapshot = take(el); watch(el); }
        } else if (isText(el)) {
          const pw = passwordFor(el);
          if (pw && pw.value) { snapshot = take(pw); watch(pw); }
        }
      };
      const flush = () => {
        if (watched && watched.isConnected && watched.value) snapshot = take(watched);
        if (snapshot) send(snapshot);
      };

      // 候補の一覧（アプリ側）を出しているあいだは、矢印・Enter・Esc を横取りする
      let menuField = null;
      let menuSelected = false;
      const closeMenu = () => { menuField = null; menuSelected = false; };

      // 欄の位置（ビューポートの座標）。同じオリジンの親の枠があれば、その位置を足す
      const rectOf = (el) => {
        const r = el.getBoundingClientRect();
        let x = r.left, y = r.top, known = true;
        try {
          for (let w = window; w !== w.top; w = w.parent) {
            const frame = w.frameElement;
            if (!frame) { known = false; break; }
            const f = frame.getBoundingClientRect();
            x += f.left + frame.clientLeft;
            y += f.top + frame.clientTop;
          }
        } catch (e) { known = false; }
        return { x, y, width: r.width, height: r.height, known };
      };
      const activate = (el) => {
        const info = classify(el);
        if (!info) return;
        // 見えない欄（透明・画面の外）には候補を出さない（ページが focus() で隠した欄に候補を出させ、選ばせない）
        if (!shown(el)) return;
        const field = idOf(el);
        if (menuField === field) return;
        const rect = rectOf(el);
        post({ type: 'focus', field, kind: info.kind, hasPassword: info.hasPassword, rect: { x: rect.x, y: rect.y, width: rect.width, height: rect.height }, offsetKnown: rect.known })
          .then((open) => { if (open === true && el.getRootNode().activeElement === el) { menuField = field; menuSelected = false; } });
      };
      const targetOf = (e) => (e.composedPath ? e.composedPath()[0] : e.target);

      // 候補の一覧は本物の操作（利用者のクリック・Tab）のときだけ出す（アプリ側でも、本物のクリック・キーから 2 秒のうちかを確かめる。
      // autofocus やページの el.focus() だけでは出さず、欄をクリックすれば出す）。ページのスクリプトが送る
      // 合成した focusin・click（isTrusted が false）では出さない（透明な欄に一覧を出させ、ほかのクリックを当てさせない。9.7）
      document.addEventListener('focusin', (e) => { if (e.isTrusted) activate(targetOf(e)); }, true);
      document.addEventListener('click', (e) => {
        const el = targetOf(e);
        if (isInput(el)) { if (e.isTrusted) activate(el); return; }
        // 送信ボタン（フォームの中）。フォームの外のパスワード欄には、近くのボタンも送信とみなす
        const button = el && el.closest ? el.closest('button, input[type=submit], input[type=image], [role=button]') : null;
        if (!button) return;
        if (button.form && (button.type === 'submit' || button.type === 'image')) { submitScope(button.form); return; }
        if (!button.form && watched && !watched.form && watched.isConnected && (button.textContent || button.value || '').trim()) flush();
      }, true);
      document.addEventListener('focusout', (e) => {
        const el = targetOf(e);
        if (menuField !== null && ids.get(el) === menuField) { closeMenu(); post({ type: 'blur' }); }
      }, true);
      document.addEventListener('input', (e) => {
        const el = targetOf(e);
        remember(el);
        if (menuField !== null && ids.get(el) === menuField && e.isTrusted) { closeMenu(); post({ type: 'blur' }); }
      }, true);
      window.addEventListener('keydown', (e) => {
        const el = targetOf(e);
        if (e.isTrusted && menuField !== null && ids.get(el) === menuField) {
          const key = e.key;
          if (key === 'ArrowDown' || key === 'ArrowUp' || key === 'Escape' || (key === 'Enter' && menuSelected)) {
            e.preventDefault();
            e.stopImmediatePropagation();
            if (key === 'Escape') closeMenu();
            post({ type: 'key', key }).then((r) => {
              if (!r || r.open !== true) { closeMenu(); return; }
              menuSelected = r.selected === true;
            });
            return;
          }
        }
        if (e.key !== 'Enter' || e.isComposing) return;
        if (isPassword(el) && el.value) { send(take(el)); return; }
        if (isText(el)) {
          const pw = passwordFor(el);
          if (pw && pw.value) send(take(pw));
          else if (isUsernameOnly(el)) sendUsername(el);
        }
      }, true);
      document.addEventListener('submit', (e) => { if (e.target && e.target.localName === 'form') submitScope(e.target); }, true);
      window.addEventListener('blur', () => { if (menuField !== null) { closeMenu(); post({ type: 'blur' }); } });
      window.addEventListener('scroll', () => { if (menuField !== null) { closeMenu(); post({ type: 'blur' }); } }, true);
      window.addEventListener('pagehide', flush);
      window.addEventListener('beforeunload', flush);

      const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
      const setValue = (el, value) => {
        setter.call(el, value);
        el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      };

      Object.defineProperty(window, '__vamosPasswords', { value: Object.freeze({
        fill: (field, origin, username, password) => {
          if (location.origin !== origin) return false;
          const el = elementOf(field);
          if (!el || !el.isConnected) return false;
          let user = null, pw = null;
          if (isPassword(el)) { pw = el; user = usernameFor(el); }
          else { user = el; pw = passwordFor(el); }
          // 選んだ欄でないパスワード欄は、見えているときだけ入れる（隠した欄・画面の外の欄・透明な欄にパスワードを入れさせない）
          if (pw && pw !== el && !shown(pw)) pw = null;
          if (user && username) setValue(user, username);
          if (pw && password) setValue(pw, password);
          closeMenu();
          return true;
        },
        frameRect: (origin) => {
          for (const frame of document.querySelectorAll('iframe, frame')) {
            let src;
            try { src = new URL(frame.src, location.href).origin; } catch (e) { continue; }
            if (src !== origin) continue;
            const f = frame.getBoundingClientRect();
            return { x: f.left + frame.clientLeft, y: f.top + frame.clientTop };
          }
          return null;
        },
        menuClosed: closeMenu,
      }) });
    })();
    """#
}
