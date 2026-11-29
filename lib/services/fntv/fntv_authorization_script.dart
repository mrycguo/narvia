import 'dart:convert';

import 'fntv_nas_authorization.dart';

/// Observe only the NAS authorization response. Password forms and unrelated
/// requests are deliberately left to the NAS page and its private WebView.
String fnTVAuthorizationScript(FnTVNasAuthorization flow, String handlerName) {
  final origin = jsonEncode(flow.origin.origin);
  final path = jsonEncode('${Uri.parse(flow.baseUrl).path}/oauthapi/authorize');
  final handler = jsonEncode(handlerName);
  final cookiePairs = jsonEncode(
    (flow.gatewayCookie ?? '').split(';').map((pair) => pair.trim()).where((pair) => pair.isNotEmpty).toList(),
  );
  return '''
(() => {
  'use strict';
  if (window.top !== window || location.origin !== $origin || window.__narviaAuthorization) return;
  window.__narviaAuthorization = true;
  const expectedPath = $path;
  const cookiePairs = $cookiePairs;
  const cookieKey = 'narvia-cookie-' + $handler;
  if (cookiePairs.length && !sessionStorage.getItem(cookieKey)) {
    sessionStorage.setItem(cookieKey, '1');
    let changed = false;
    for (const pair of cookiePairs) {
      if (!document.cookie.split(';').some(current => current.trim() === pair)) {
        document.cookie = pair + '; Path=/; SameSite=Lax' + (location.protocol === 'https:' ? '; Secure' : '');
        changed = true;
      }
    }
    if (changed) { location.replace(location.href); return; }
  }
  function deliver(requestUrl, status, body) {
    try {
      const url = new URL(requestUrl, location.href);
      if (url.origin !== $origin || url.pathname !== expectedPath || status < 200 || status >= 300) return;
      const payload = typeof body === 'string' ? JSON.parse(body) : body;
      if (!payload || (payload.code != null && payload.code !== 0 && payload.code !== '0')) return;
      const code = payload.data && payload.data.code;
      if (typeof code !== 'string' || !code || code.length > 8192) return;
      const send = () => window.flutter_inappwebview.callHandler($handler, code);
      if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) send();
      else window.addEventListener('flutterInAppWebViewPlatformReady', send, {once: true});
    } catch (_) {}
  }
  if (typeof window.fetch === 'function') {
    const fetch = window.fetch;
    window.fetch = function(...args) {
      return fetch.apply(this, args).then(response => {
        const request = args[0];
        const url = typeof request === 'string' ? request : request && request.url;
        try {
          const parsed = new URL(url, location.href);
          if (parsed.origin === $origin && parsed.pathname === expectedPath) {
            response.clone().text().then(body => deliver(response.url || url, response.status, body)).catch(() => {});
          }
        } catch (_) {}
        return response;
      });
    };
  }
  const open = XMLHttpRequest.prototype.open;
  const send = XMLHttpRequest.prototype.send;
  const paths = new WeakMap();
  XMLHttpRequest.prototype.open = function(method, url, ...rest) {
    paths.set(this, url);
    return open.call(this, method, url, ...rest);
  };
  XMLHttpRequest.prototype.send = function(...args) {
    this.addEventListener('load', () => {
      try { deliver(this.responseURL || paths.get(this), this.status,
        this.responseType === 'json' ? this.response : this.responseText); } catch (_) {}
    }, {once: true});
    return send.apply(this, args);
  };
})();
''';
}
