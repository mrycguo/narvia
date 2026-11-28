import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../exceptions/media_server_exceptions.dart';
import '../../utils/log_redaction_manager.dart';
import '../../utils/media_server_http_client.dart';
import '../../utils/platform_http_client_stub.dart'
    if (dart.library.io) '../../utils/platform_http_client_io.dart'
    as platform;
import 'fntv_signer.dart';

/// An authenticated, single-origin FN TV API transport. Media/CDN traffic has a
/// separate credential contract; it must not borrow this API client's headers.
class FnTVTransport {
  FnTVTransport({required String baseUrl, String? token, String? cookie, http.Client? client, FnTVSigner? signer})
    : baseUri = _parseBase(baseUrl),
      _signer = signer ?? FnTVSigner() {
    _http = MediaServerHttpClient(
      baseUrl: baseUri.toString(),
      client: _FnTVOriginClient(client ?? platform.createPlatformClient(), baseUri),
    );
    LogRedactionManager.registerServerUrl(baseUri.toString());
    setCredentials(token: token, cookie: cookie);
  }

  final Uri baseUri;
  final FnTVSigner _signer;
  late final MediaServerHttpClient _http;
  String? _token;
  String? _cookie;

  static Uri _parseBase(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const MediaServerUrlException('FN TV requires an HTTP(S) server URL without credentials or query');
    }
    return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
  }

  void setCredentials({String? token, String? cookie}) {
    _token = token;
    _cookie = cookie;
    for (final secret in [token, cookie]) {
      if (secret != null && secret.isNotEmpty) LogRedactionManager.registerCustomValue(secret);
    }
  }

  /// Cookies are deduplicated by name. Explicit gateway grants precede the
  /// session cookie, while the current media token always owns Trim-MC-token.
  Map<String, String> get resourceHeaders {
    final cookies = <String, String>{};
    final seen = <String>{};
    for (final pair in (_cookie ?? '').split(';')) {
      final index = pair.indexOf('=');
      if (index <= 0) continue;
      final name = pair.substring(0, index).trim();
      final normalized = name.toLowerCase();
      if (normalized == 'trim-mc-token' || (isRelayHost(baseUri.host) && normalized == 'mode')) continue;
      if (seen.add(normalized)) cookies[name] = pair.substring(index + 1).trim();
    }
    if (isRelayHost(baseUri.host)) cookies['mode'] = 'relay';
    final token = _token;
    if (token != null && token.isNotEmpty) cookies['Trim-MC-token'] = token;
    return {
      'User-Agent': 'Mozilla/5.0',
      'x-trim-client': 'web',
      'x-trim-client-version': '616',
      if (token != null && token.isNotEmpty) 'Authorization': token,
      if (cookies.isNotEmpty) 'Cookie': cookies.entries.map((entry) => '${entry.key}=${entry.value}').join('; '),
    };
  }

  Future<Object?> get(String path, {Map<String, Object?> query = const {}, AbortController? abort}) =>
      _request('GET', path, query: query, abort: abort);

  Future<Object?> post(String path, {Object? body, Map<String, Object?> query = const {}, AbortController? abort}) =>
      _request('POST', path, body: body, query: query, abort: abort);

  Future<Object?> put(String path, {Object? body, Map<String, Object?> query = const {}, AbortController? abort}) =>
      _request('PUT', path, body: body, query: query, abort: abort);

  Future<Object?> delete(String path, {Object? body, Map<String, Object?> query = const {}, AbortController? abort}) =>
      _request('DELETE', path, body: body, query: query, abort: abort);

  Future<Object?> _request(
    String method,
    String path, {
    Object? body,
    Map<String, Object?> query = const {},
    AbortController? abort,
  }) async {
    abort?.throwIfAborted();
    final parameters = {
      for (final entry in query.entries)
        if (entry.value != null) entry.key: entry.value,
    };
    final uri = _resolveUri(path, parameters);
    _requireOrigin(uri);
    final bytes = body == null ? null : utf8.encode(jsonEncode(body));
    final headers = {
      ...resourceHeaders,
      'Accept': 'application/json',
      if (bytes != null) 'Content-Type': 'application/json; charset=utf-8',
      'Authx': _signer.sign(_signingPath(path), bodyBytes: bytes, query: {...uri.queryParameters, ...parameters}),
    };
    final response = await switch (method) {
      'GET' => _http.get(uri.toString(), headers: headers, abort: abort),
      'POST' => _http.post(uri.toString(), headers: headers, body: bytes, abort: abort),
      'PUT' => _http.put(uri.toString(), headers: headers, body: bytes, abort: abort),
      'DELETE' => _http.delete(uri.toString(), headers: headers, body: bytes, abort: abort),
      _ => throw ArgumentError.value(method, 'method'),
    };
    abort?.throwIfAborted();
    return _unwrap(response, uri);
  }

  Object? _unwrap(MediaServerResponse response, Uri uri) {
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw MediaServerAuthException('FN TV rejected authentication or permission', statusCode: response.statusCode);
    }
    if (response.statusCode >= 300 && response.statusCode < 400) {
      throw const FnTVGatewayException('FN TV API redirected to an authentication gateway');
    }
    throwIfHttpError(response);
    final envelope = response.data;
    if (envelope is! Map<String, dynamic>) {
      throw const FnTVGatewayException('FN TV API returned a gateway page or invalid JSON envelope');
    }
    final code = envelope['code'];
    if (code is! num) {
      throw MediaServerHttpException(
        type: MediaServerHttpErrorType.unknown,
        message: 'FN TV response has no numeric business code',
        requestUri: uri,
      );
    }
    if (code != 0) throw FnTVApiException(code.toInt(), operation: uri.path);
    return envelope['data'];
  }

  Future<Object?> upload(String path, {required http.MultipartFile file, AbortController? abort}) async {
    abort?.throwIfAborted();
    final uri = _resolveUri(path, const {});
    // FN TV signs multipart uploads using the empty payload digest. The
    // file remains a stream and is not serialized as a JSON byte array.
    final response = await _http.postMultipart(
      uri.toString(),
      file: file,
      headers: {...resourceHeaders, 'Accept': 'application/json', 'Authx': _signer.sign(_signingPath(path))},
      abort: abort,
    );
    abort?.throwIfAborted();
    return _unwrap(response, uri);
  }

  /// Binary requests remain confined to the NAS and share cancellation and
  /// bounded buffering with the existing application transport.
  Future<Uint8List> getBytes(String path, {AbortController? abort, int? maxBytes}) {
    final uri = _resolveUri(path, const {});
    _requireOrigin(uri);
    return _http.getBytes(
      uri.toString(),
      headers: {
        ...resourceHeaders,
        'Authx': _signer.sign(_signingPath(path), query: uri.queryParameters),
      },
      abort: abort,
      maxBytes: maxBytes,
      requireSuccess: true,
    );
  }

  /// The relay family uses a portal path prefix for routing, while Authx
  /// signs the API path supplied by the client before that prefix is added.
  static bool isRelayHost(String host) {
    final value = host.toLowerCase();
    return value == '5ddd.com' || value.endsWith('.5ddd.com') || value == 'fnos.net' || value.endsWith('.fnos.net');
  }

  static String _signingPath(String path) {
    final value = Uri.parse(path).path;
    return value.startsWith('/') ? value : '/$value';
  }

  Uri _resolveUri(String path, Map<String, Object?> query) {
    final target = Uri.parse(path);
    final uri = target.hasScheme
        ? target.replace(queryParameters: {...target.queryParameters, ...query})
        : _http.buildUri(path, queryParameters: query);
    _requireOrigin(uri);
    if (uri.hasFragment || uri.userInfo.isNotEmpty) {
      throw const MediaServerUrlException('FN TV request URL contains a fragment or embedded credentials');
    }
    return uri;
  }

  void _requireOrigin(Uri uri) {
    if (uri.origin != baseUri.origin) {
      throw const MediaServerUrlException('FN TV API credentials cannot be sent to another origin');
    }
  }

  void close() => _http.close();
}

class _FnTVOriginClient extends http.BaseClient {
  _FnTVOriginClient(this._inner, this._base);
  final http.Client _inner;
  final Uri _base;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.url.origin != _base.origin) {
      throw const MediaServerUrlException('FN TV transport rejected a cross-origin request');
    }
    request.followRedirects = false;
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}
