import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../../utils/certificate_trust.dart';
import '../../utils/happy_eyeballs.dart';

/// Native players receive only opaque loopback URLs and no origin credentials.
/// Every redirect and HLS child request chooses credentials again by origin.
/// A session owns the server, bounded connection pool and all cancellation.
class FnTVResourceProxy {
  FnTVResourceProxy({
    required this.headersFor,
    this.directOrigins = const {},
    this.maxConcurrent = 12,
    this.maxPlaylistBytes = 1024 * 1024,
  }) : _key = SecretKeyData.random(length: 32),
       _nonce = base64UrlEncode(List.generate(18, (_) => Random.secure().nextInt(256))).replaceAll('=', '');

  final Map<String, String> Function(Uri uri) headersFor;
  final Set<String> directOrigins;
  final int maxConcurrent;
  final int maxPlaylistBytes;
  final SecretKeyData _key;
  final _cipher = AesGcm.with256bits();
  final _roots = <String, Future<String>>{};
  final String _nonce;
  final _clients = <HttpClient>{};
  final _idle = <HttpClient>[];
  final _sockets = <Socket>{};
  final _requests = <Future<void>>{};
  final _cookies = <String, Map<String, Cookie>>{};
  HttpServer? _server;
  Future<void>? _opening;
  Future<void>? _closing;
  bool _closed = false;

  Future<String> register(String url) async {
    final uri = Uri.parse(url);
    _requireHttp(uri);
    if (_closed) throw StateError('FN TV resource proxy closed');
    await (_opening ??= _open());
    if (_closed) throw StateError('FN TV resource proxy closed');
    final identity = uri.toString();
    if (_roots.length >= 256 && !_roots.containsKey(identity)) unawaited(_roots.remove(_roots.keys.first));
    final result = await _roots.putIfAbsent(identity, () => _alias(uri));
    if (_closed) throw StateError('FN TV resource proxy closed');
    return result;
  }

  Future<void> _open() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    if (_closed) {
      await server.close(force: true);
      return;
    }
    server.listen((request) {
      final pending = _serve(request).catchError((Object _, StackTrace _) {});
      _requests.add(pending);
      unawaited(pending.whenComplete(() => _requests.remove(pending)));
    });
  }

  static void _requireHttp(Uri uri) {
    if (!const {'http', 'https'}.contains(uri.scheme) || !uri.hasAuthority || uri.host.isEmpty || uri.hasFragment) {
      throw const FormatException('Invalid FN TV resource URL');
    }
  }

  Future<String> _alias(Uri uri) async {
    _requireHttp(uri);
    if (_closed || _server == null) throw StateError('FN TV resource proxy closed');
    if (uri.origin == 'http://127.0.0.1:${_server!.port}') {
      throw const FormatException('Recursive FN TV resource URL');
    }
    final hint = uri.path.toLowerCase().endsWith('.m3u8') ? 'resource.m3u8' : 'resource';
    final box = await _cipher.encrypt(utf8.encode(uri.toString()), secretKey: _key, aad: utf8.encode('$_nonce/$hint'));
    final payload = base64UrlEncode([...box.nonce, ...box.cipherText, ...box.mac.bytes]).replaceAll('=', '');
    if (payload.length > 16000) throw const FormatException('FN TV resource URL exceeds limit');
    return 'http://127.0.0.1:${_server!.port}/$_nonce/$payload/$hint';
  }

  Future<Uri?> _target(Uri request) async {
    if (request.hasQuery || request.pathSegments.length != 3) return null;
    final parts = request.pathSegments;
    if (parts[0] != _nonce || parts[1].length > 16000) return null;
    try {
      final bytes = base64Url.decode(base64Url.normalize(parts[1]));
      final nonceLength = _cipher.nonceLength;
      final macLength = _cipher.macAlgorithm.macLength;
      if (bytes.length < nonceLength + macLength) return null;
      final clear = await _cipher.decrypt(
        SecretBox(
          bytes.sublist(nonceLength, bytes.length - macLength),
          nonce: bytes.sublist(0, nonceLength),
          mac: Mac(bytes.sublist(bytes.length - macLength)),
        ),
        secretKey: _key,
        aad: utf8.encode('$_nonce/${parts[2]}'),
      );
      final uri = Uri.parse(utf8.decode(clear));
      _requireHttp(uri);
      return uri;
    } catch (_) {
      return null;
    }
  }

  HttpClient _lease() {
    if (_closed) throw StateError('FN TV resource proxy closed');
    if (_idle.isNotEmpty) return _idle.removeLast();
    if (_clients.length >= maxConcurrent) throw const HttpException('FN TV resource concurrency limit');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..autoUncompress = false
      ..badCertificateCallback = CertificateTrust.acceptsServerCertificate
      ..connectionFactory = happyEyeballsConnectionFactory
      ..findProxy = (uri) =>
          directOrigins.contains(uri.origin) || InternetAddress.tryParse(uri.host)?.isLoopback == true
          ? 'DIRECT'
          : HttpClient.findProxyFromEnvironment(uri);
    _clients.add(client);
    return client;
  }

  void _drop(HttpClient client) {
    _idle.remove(client);
    _clients.remove(client);
    client.close(force: true);
  }

  Map<String, String> _headers(Uri uri) {
    final result = <String, String>{};
    if (uri.userInfo.isEmpty) {
      result.addAll(headersFor(uri));
    } else {
      // Explicit source credentials belong only to that source URL. They
      // never borrow the NAS session and are discarded on other origins.
      final split = uri.userInfo.indexOf(':');
      final user = Uri.decodeComponent(split < 0 ? uri.userInfo : uri.userInfo.substring(0, split));
      final password = split < 0 ? '' : Uri.decodeComponent(uri.userInfo.substring(split + 1));
      result['Authorization'] = 'Basic ${base64Encode(utf8.encode('$user:$password'))}';
    }
    final merged = <String, String>{};
    final key = result.keys.where((key) => key.toLowerCase() == 'cookie').firstOrNull;
    for (final pair in (key == null ? '' : result.remove(key) ?? '').split(';')) {
      final split = pair.indexOf('=');
      if (split > 0) merged[pair.substring(0, split).trim()] = pair.substring(split + 1).trim();
    }
    for (final cookie in _cookies[uri.origin]?.values ?? <Cookie>[]) {
      if (cookie.expires?.isBefore(DateTime.now()) == true || (cookie.secure && uri.scheme != 'https')) continue;
      if (cookie.path?.isNotEmpty == true && !uri.path.startsWith(cookie.path!)) continue;
      merged[cookie.name] = cookie.value;
    }
    if (merged.isNotEmpty) result['Cookie'] = merged.entries.map((entry) => '${entry.key}=${entry.value}').join('; ');
    return result;
  }

  void _rememberCookies(Uri uri, HttpClientResponse response) {
    if (_cookies.length >= 32 && !_cookies.containsKey(uri.origin)) _cookies.remove(_cookies.keys.first);
    for (final value in response.headers[HttpHeaders.setCookieHeader] ?? <String>[]) {
      if (value.length > 8192) continue;
      try {
        final cookie = Cookie.fromSetCookieValue(value);
        final scoped = _cookies.putIfAbsent(uri.origin, () => {});
        if (scoped.length >= 32 && !scoped.containsKey(cookie.name)) scoped.remove(scoped.keys.first);
        if (cookie.maxAge != null && cookie.maxAge! <= 0) {
          scoped.remove(cookie.name);
        } else {
          if (cookie.maxAge != null) cookie.expires = DateTime.now().add(Duration(seconds: cookie.maxAge!));
          scoped[cookie.name] = cookie;
        }
      } on FormatException {
        // An invalid optional cookie does not change the credential scope.
      }
    }
  }

  Future<(HttpClientResponse, Uri)> _fetch(
    HttpClient client,
    Uri source,
    String method,
    HttpHeaders incoming,
    bool Function() cancelled,
  ) async {
    var uri = source;
    for (var redirect = 0; redirect <= 5; redirect++) {
      if (_closed || cancelled()) throw StateError('FN TV resource reader closed');
      final request = await client.openUrl(method, uri.replace(userInfo: '')).timeout(const Duration(seconds: 20));
      if (_closed || cancelled()) {
        request.abort();
        throw StateError('FN TV resource reader closed');
      }
      request.followRedirects = false;
      _headers(uri).forEach(request.headers.set);
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      for (final header in [HttpHeaders.rangeHeader, HttpHeaders.ifRangeHeader]) {
        final value = incoming.value(header);
        if (value != null && !uri.path.toLowerCase().endsWith('.m3u8')) request.headers.set(header, value);
      }
      final response = await request.close().timeout(const Duration(seconds: 30));
      _rememberCookies(uri, response);
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode)) return (response, uri);
      final location = response.headers.value(HttpHeaders.locationHeader);
      await response.listen((_) {}).cancel();
      if (location == null || redirect == 5) throw const HttpException('FN TV resource redirect limit');
      final next = uri.resolve(location);
      _requireHttp(next);
      if (uri.scheme == 'https' && next.scheme != 'https') throw const HttpException('Unsafe FN TV resource redirect');
      uri = next;
    }
    throw const HttpException('FN TV resource redirect limit');
  }

  void _writeHeaders(Socket socket, int status, HttpHeaders source, {int? length, bool playlist = false}) {
    final headers = <String, String>{'Connection': 'close', 'Cache-Control': 'no-store'};
    for (final name in ['content-type', 'content-range', 'accept-ranges', 'etag', 'last-modified']) {
      final value = source.value(name);
      if (value != null && !value.contains(RegExp(r'[\r\n]'))) headers[name] = value;
    }
    if (playlist) {
      headers.remove('content-range');
      headers['content-type'] = 'application/vnd.apple.mpegurl';
      headers['accept-ranges'] = 'none';
    }
    if (length != null && length >= 0) headers['Content-Length'] = '$length';
    socket.add(
      ascii.encode(
        'HTTP/1.1 $status Response\r\n${headers.entries.map((entry) => '${entry.key}: ${entry.value}\r\n').join()}\r\n',
      ),
    );
  }

  Future<String> _playlist(String body, Uri effective) async {
    if (!body.trimLeft().startsWith('#EXTM3U')) throw const FormatException('Invalid FN TV HLS playlist');
    Future<String> rewrite(String value) async {
      if (value.startsWith('data:')) return value;
      return _alias(effective.resolve(value));
    }

    final output = StringBuffer();
    var bytes = 0;
    for (final line in body.split(RegExp(r'\r?\n'))) {
      final value = line.trim();
      String rewritten;
      if (value.isEmpty) {
        rewritten = line;
      } else if (!value.startsWith('#')) {
        rewritten = await rewrite(value);
      } else {
        final result = StringBuffer();
        var last = 0;
        for (final match in RegExp(r'URI="([^"]+)"').allMatches(line)) {
          result.write(line.substring(last, match.start));
          result.write('URI="${await rewrite(match[1]!)}"');
          last = match.end;
        }
        result.write(line.substring(last));
        rewritten = result.toString();
      }
      bytes += utf8.encode(rewritten).length + 1;
      if (bytes > maxPlaylistBytes * 8) throw const HttpException('Rewritten FN TV playlist exceeds limit');
      output.writeln(rewritten);
    }
    return output.toString();
  }

  Future<void> _serve(HttpRequest request) async {
    final target = await _target(request.uri);
    if (_closed || target == null || !const {'GET', 'HEAD'}.contains(request.method) || request.contentLength > 0) {
      request.response.statusCode = target == null ? 404 : 405;
      await request.response.close();
      return;
    }
    HttpClient? client;
    Socket? downstream;
    StreamSubscription<Uint8List>? subscription;
    var cancelled = false, finished = false, complete = false, headersSent = false;
    void cancel() {
      if (finished) return;
      cancelled = true;
      if (client != null) _drop(client);
    }

    try {
      final socket = await request.response.detachSocket(writeHeaders: false);
      downstream = socket;
      _sockets.add(socket);
      subscription = socket.listen((_) {}, onDone: cancel, onError: (Object _, StackTrace _) => cancel());
      client = _lease();
      final (response, effective) = await _fetch(client, target, request.method, request.headers, () => cancelled);
      final encoding = response.headers.value(HttpHeaders.contentEncodingHeader)?.toLowerCase();
      Stream<List<int>> stream = response.timeout(const Duration(seconds: 30));
      if (encoding == 'gzip') {
        stream = stream.transform(gzip.decoder);
      } else if (encoding != null && encoding != 'identity') {
        throw const HttpException('Unsupported FN TV resource encoding');
      }
      final iterator = StreamIterator<List<int>>(stream);
      final prefix = BytesBuilder(copy: false);
      if (request.method != 'HEAD') {
        while (prefix.length < 8 && await iterator.moveNext()) {
          prefix.add(iterator.current);
        }
      }
      final first = prefix.takeBytes();
      final hls =
          effective.path.toLowerCase().endsWith('.m3u8') ||
          (response.headers.contentType?.mimeType.toLowerCase().contains('mpegurl') ?? false) ||
          utf8.decode(first.take(16).toList(), allowMalformed: true).trimLeft().startsWith('#EXTM3U');
      if (hls && request.method != 'HEAD' && response.statusCode < 300) {
        final body = BytesBuilder(copy: false)..add(first);
        if (body.length > maxPlaylistBytes) throw const HttpException('FN TV playlist exceeds limit');
        while (await iterator.moveNext()) {
          if (body.length + iterator.current.length > maxPlaylistBytes) {
            throw const HttpException('FN TV playlist exceeds limit');
          }
          body.add(iterator.current);
        }
        final rewritten = utf8.encode(await _playlist(utf8.decode(body.takeBytes()), effective));
        _writeHeaders(socket, 200, response.headers, length: rewritten.length, playlist: true);
        headersSent = true;
        socket.add(rewritten);
      } else {
        final length = encoding == 'gzip' ? null : response.contentLength;
        _writeHeaders(socket, response.statusCode, response.headers, length: length);
        headersSent = true;
        var count = first.length;
        socket.add(first);
        while (request.method != 'HEAD' && await iterator.moveNext()) {
          count += iterator.current.length;
          await socket.addStream(Stream<List<int>>.value(iterator.current));
        }
        if (request.method != 'HEAD' && length != null && length >= 0 && count != length) {
          throw const HttpException('Truncated FN TV resource');
        }
      }
      await socket.flush();
      complete = true;
    } catch (_) {
      if (downstream != null && !cancelled && !headersSent) {
        try {
          downstream.add(ascii.encode('HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'));
          await downstream.flush();
        } catch (_) {
          /* Reader disconnected. */
        }
      }
    } finally {
      finished = true;
      if (client != null) {
        if (complete && !cancelled && !_closed && _clients.contains(client)) {
          _idle.add(client);
        } else {
          _drop(client);
        }
      }
      if (downstream != null) {
        _sockets.remove(downstream);
        downstream.destroy();
      }
      await subscription?.cancel();
    }
  }

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _closed = true;
    for (final client in _clients.toList()) {
      _drop(client);
    }
    for (final socket in _sockets.toList()) {
      socket.destroy();
    }
    await _server?.close(force: true);
    if (_opening != null) await _opening;
    await Future.wait(_requests.toList()).timeout(const Duration(seconds: 2), onTimeout: () => <void>[]);
    _cookies.clear();
    _roots.clear();
    _key.destroy();
  }
}
