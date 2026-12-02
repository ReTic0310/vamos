import WebKit

/// パスキーのページ側（9.6）。文書の開始時に、一番上の枠のページの世界へ入れる。
/// `navigator.credentials.create`・`get` のうち `publicKey` を伴うものを `vamosPasskey` へ渡し、
/// 返ってきた値から `PublicKeyCredential` などのプロトタイプを持つオブジェクトを作る。ほかの呼び出しは元の関数へ
enum PasskeyScript {
    @MainActor static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }

    static let source = #"""
    (() => {
      'use strict';
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vamosPasskey;
      const container = navigator.credentials;
      if (!handler || !container || container.__vamosPasskey) return;
      const post = handler.postMessage.bind(handler);
      const origCreate = container.create ? container.create.bind(container) : null;
      const origGet = container.get ? container.get.bind(container) : null;

      const bytes = (v) => v instanceof ArrayBuffer ? new Uint8Array(v) : new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
      const isBuf = (v) => v instanceof ArrayBuffer || ArrayBuffer.isView(v);
      const b64u = (v) => {
        let s = '';
        for (const b of bytes(v)) s += String.fromCharCode(b);
        return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
      };
      const buf = (s) => {
        if (s == null) return null;
        let t = s.replace(/-/g, '+').replace(/_/g, '/');
        while (t.length % 4) t += '=';
        const bin = atob(t);
        const out = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
        return out.buffer;
      };
      // 依頼のうち、バイト列を base64url に変える（入れ子も）
      const plain = (v) => {
        if (v == null) return v;
        if (isBuf(v)) return b64u(v);
        if (Array.isArray(v)) return v.map(plain);
        if (typeof v === 'object') {
          const o = {};
          for (const k of Object.keys(v)) if (k !== 'signal') o[k] = plain(v[k]);
          return o;
        }
        return v;
      };
      const fail = (name, message) => new DOMException(message || 'The operation is not allowed.', name);

      // ページが持たないときに使う、型の代わり
      const Shim = (name) => { const C = function () { throw new TypeError('Illegal constructor'); }; Object.defineProperty(C, 'name', { value: name }); return C; };
      const PKC = window.PublicKeyCredential || (window.PublicKeyCredential = Shim('PublicKeyCredential'));
      const AttResp = window.AuthenticatorAttestationResponse || Shim('AuthenticatorAttestationResponse');
      const AssResp = window.AuthenticatorAssertionResponse || Shim('AuthenticatorAssertionResponse');
      const define = (o, props) => {
        for (const k of Object.keys(props)) Object.defineProperty(o, k, { value: props[k], enumerable: typeof props[k] !== 'function', configurable: true });
        return o;
      };

      const credential = (r, kind) => {
        const raw = buf(r.id);
        let response;
        let json;
        if (kind === 'create') {
          response = define(Object.create(AttResp.prototype), {
            clientDataJSON: buf(r.clientDataJSON),
            attestationObject: buf(r.attestationObject),
            getTransports: () => r.transports.slice(),
            getAuthenticatorData: () => buf(r.authenticatorData),
            getPublicKey: () => buf(r.publicKey),
            getPublicKeyAlgorithm: () => r.publicKeyAlgorithm,
          });
          json = { clientDataJSON: r.clientDataJSON, attestationObject: r.attestationObject, authenticatorData: r.authenticatorData,
                   transports: r.transports.slice(), publicKey: r.publicKey, publicKeyAlgorithm: r.publicKeyAlgorithm };
        } else {
          response = define(Object.create(AssResp.prototype), {
            clientDataJSON: buf(r.clientDataJSON),
            authenticatorData: buf(r.authenticatorData),
            signature: buf(r.signature),
            userHandle: buf(r.userHandle),
          });
          json = { clientDataJSON: r.clientDataJSON, authenticatorData: r.authenticatorData, signature: r.signature, userHandle: r.userHandle };
        }
        return define(Object.create(PKC.prototype), {
          id: r.id,
          rawId: raw,
          type: 'public-key',
          authenticatorAttachment: 'platform',
          response,
          getClientExtensionResults: () => ({}),
          toJSON: () => ({ id: r.id, rawId: r.id, type: 'public-key', authenticatorAttachment: 'platform', clientExtensionResults: {}, response: json }),
        });
      };

      const run = (kind, options) => new Promise((resolve, reject) => {
        const signal = options.signal;
        if (signal && signal.aborted) return reject(signal.reason || fail('AbortError', 'The operation was aborted.'));
        // 「自動入力で候補を出す」形の get は、中止されるまで保留する（9.6）
        if (kind === 'get' && options.mediation === 'conditional') {
          if (signal) signal.addEventListener('abort', () => reject(signal.reason || fail('AbortError', 'The operation was aborted.')), { once: true });
          return;
        }
        let settled = false;
        if (signal) signal.addEventListener('abort', () => { if (!settled) { settled = true; reject(signal.reason || fail('AbortError', 'The operation was aborted.')); } }, { once: true });
        let message;
        try { message = { type: kind, publicKey: plain(options.publicKey) }; } catch (e) { return reject(fail('NotAllowedError')); }
        post(message).then((r) => {
          if (settled) return;
          settled = true;
          if (!r || r.error) return reject(fail((r && r.error) || 'NotAllowedError', r && r.message));
          resolve(credential(r, kind));
        }, () => { if (!settled) { settled = true; reject(fail('NotAllowedError')); } });
      });

      Object.defineProperty(container, 'create', { configurable: true, writable: true, value: function create(options) {
        if (options && options.publicKey) return run('create', options);
        return origCreate ? origCreate(options) : Promise.reject(fail('NotSupportedError', 'Not supported.'));
      } });
      Object.defineProperty(container, 'get', { configurable: true, writable: true, value: function get(options) {
        if (options && options.publicKey) return run('get', options);
        return origGet ? origGet(options) : Promise.reject(fail('NotSupportedError', 'Not supported.'));
      } });
      Object.defineProperty(container, '__vamosPasskey', { value: true });

      const statics = {
        isUserVerifyingPlatformAuthenticatorAvailable: () => Promise.resolve(true),
        isConditionalMediationAvailable: () => Promise.resolve(false),
        getClientCapabilities: () => Promise.resolve({
          conditionalCreate: false, conditionalGet: false, hybridTransport: false, passkeyPlatformAuthenticator: true,
          userVerifyingPlatformAuthenticator: true, relatedOrigins: false, signalAllAcceptedCredentials: false,
          signalCurrentUserDetails: false, signalUnknownCredential: false,
        }),
      };
      for (const k of Object.keys(statics)) Object.defineProperty(PKC, k, { configurable: true, writable: true, value: statics[k] });
    })();
    """#
}
