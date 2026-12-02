import WebKit

/// 通知のページ側（F-14、9.8）。一番上の枠のページの世界で `window.Notification` を差し替え、`vamosNotify` へ渡す。
/// WebKit の通知の委譲は非公開で、`new Notification()` に対して呼ばれなかったため（9.8【実測】）。DuckDuckGo for macOS と同じ方式
enum NotificationScript {
    static let handlerName = "vamosNotify"

    @MainActor static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }

    static let source = #"""
    (() => {
      'use strict';
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vamosNotify;
      if (!handler || window.__vamosNotify) return;
      Object.defineProperty(window, '__vamosNotify', { value: true });
      const post = (message) => handler.postMessage(message);

      // permission は同期で読まれるので、アプリの返事が届くまでは default
      let permission = 'default';
      post({ type: 'state' }).then((p) => { permission = p; }).catch(() => {});

      const live = new Map();
      let sequence = 0;

      class Notification extends EventTarget {
        #id;
        constructor(title, options = {}) {
          super();
          if (arguments.length === 0) throw new TypeError("Failed to construct 'Notification': 1 argument required, but only 0 present.");
          options = options || {};
          this.title = String(title);
          this.body = options.body == null ? '' : String(options.body);
          this.tag = options.tag == null ? '' : String(options.tag);
          this.icon = options.icon == null ? '' : String(options.icon);
          this.data = options.data === undefined ? null : options.data;
          this.silent = !!options.silent;
          this.requireInteraction = !!options.requireInteraction;
          this.dir = options.dir || 'auto';
          this.lang = options.lang || '';
          this.onclick = null; this.onshow = null; this.onclose = null; this.onerror = null;
          this.#id = 'n' + (++sequence) + '-' + Date.now();
          if (permission !== 'granted') { queueMicrotask(() => this.#fire('error')); return; }
          live.set(this.#id, this);
          post({ type: 'show', id: this.#id, title: this.title, body: this.body, tag: this.tag, silent: this.silent })
            .then((shown) => {
              if (shown) { this.#fire('show'); } else { live.delete(this.#id); this.#fire('error'); }
            })
            .catch(() => {});
        }
        #fire(type) {
          const event = new Event(type, { cancelable: type === 'click' });
          this.dispatchEvent(event);
          const handler = this['on' + type];
          if (typeof handler === 'function') handler.call(this, event);
        }
        close() {
          if (!live.delete(this.#id)) return;
          post({ type: 'close', id: this.#id }).catch(() => {});
          this.#fire('close');
        }
        static get permission() { return permission; }
        static get maxActions() { return 0; }
        static requestPermission(callback) {
          return post({ type: 'request' }).then((result) => {
            permission = result;
            if (typeof callback === 'function') callback(result);
            return result;
          });
        }
        // アプリが、利用者が通知を押したときに呼ぶ
        static _clicked(id) {
          const n = live.get(id);
          if (n) n.#fire('click');
        }
      }
      Object.defineProperty(window, 'Notification', { value: Notification, writable: true, configurable: true });
      Object.defineProperty(window, '__vamosNotificationClicked', { value: (id) => Notification._clicked(id) });

      // ページから呼ぶ registration.showNotification() も同じ経路で出す（Service Worker の中からのものは届かない）
      if (window.ServiceWorkerRegistration) {
        ServiceWorkerRegistration.prototype.showNotification = function (title, options) {
          if (permission !== 'granted') return Promise.reject(new TypeError('No notification permission has been granted for this origin.'));
          new Notification(title, options);
          return Promise.resolve();
        };
        ServiceWorkerRegistration.prototype.getNotifications = function () { return Promise.resolve([]); };
      }

      // 許可の状態を permissions.query で調べるサイトにも、同じ状態を返す
      if (navigator.permissions && navigator.permissions.query) {
        navigator.permissions.query = new Proxy(navigator.permissions.query, {
          apply(target, self, args) {
            const name = args[0] && args[0].name;
            if (name === 'notifications' || name === 'push') {
              const state = permission === 'granted' ? 'granted' : permission === 'denied' ? 'denied' : 'prompt';
              return Promise.resolve({ name, state, onchange: null, addEventListener() {}, removeEventListener() {} });
            }
            return Reflect.apply(target, self, args);
          }
        });
      }
    })();
    """#
}
