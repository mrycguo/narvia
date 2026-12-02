import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import 'fntv_source_route.dart';

/// A bounded loopback byte-range bridge for Quark's CDN. A reader prefetches
/// three 10 MiB blocks and writes them with socket backpressure. Each reader
/// owns its requests, so seeking/cancellation releases the old producer.
class FnTVRangeBridge {
  FnTVRangeBridge({this.chunkSize = 10 * 1024 * 1024, this.prefetch = 3});
  final int chunkSize;
  final int prefetch;
  final _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20)
    ..autoUncompress = false;
  final _requests = <HttpClientRequest>{};
  final _readers = <HttpClient>{};
  final _downstreams = <Socket>{};
  HttpServer? _server;
  bool _closed = false;
  final String _path = '/${const Uuid().v4()}';
  Uri? _source;
  Map<String, String> _headers = const {};
  int _total = 0;
  String _contentType = 'application/octet-stream';
  Future<void>? _closing;

  Future<String> open(Uri source, Map<String, String> headers) async {
    if (_source != null || _closed || chunkSize <= 0 || prefetch < 1 || prefetch > 3) {
      throw StateError('FN TV range bridge cannot be reopened');
    }
    if (!source.hasAuthority || source.userInfo.isNotEmpty || !const {'http', 'https'}.contains(source.scheme)) {
      throw const FormatException('Invalid FN TV CDN source');
    }
    _source = source;
    _headers = FnTVSourceRoute.providerHeaders(headers);
    try {
      final owner = <HttpClientRequest>{};
      final probeRequest = await _request(0, 0, owner);
      final probe = probeRequest.$2;
      final match = RegExp(r'^bytes 0-0/(\d+)$').firstMatch(probe.headers.value(HttpHeaders.contentRangeHeader) ?? '');
      if (probe.statusCode != HttpStatus.partialContent || match == null) {
        for (final request in owner) {
          request.abort();
        }
        throw const HttpException('CDN does not serve byte ranges');
      }
      _total = int.parse(match.group(1)!);
      _contentType = probe.headers.contentType?.mimeType ?? _contentType;
      var probeBytes = 0;
      await for (final part in probe.timeout(const Duration(seconds: 30))) {
        probeBytes += part.length;
        if (probeBytes > 1) throw const HttpException('CDN returned an invalid probe range');
      }
      if (probeBytes != 1 || _total < 1) throw const HttpException('CDN returned an invalid probe range');
      _requests.removeAll(owner);
      if (_closed) throw StateError('FN TV range bridge was closed');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      if (_closed) {
        await server.close(force: true);
        throw StateError('FN TV range bridge was closed');
      }
      server.listen((request) => unawaited(_serve(request)));
      return 'http://127.0.0.1:${server.port}$_path';
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<(HttpClientRequest, HttpClientResponse)> _request(
    int start,
    int end,
    Set<HttpClientRequest> owner, {
    bool Function()? isCancelled,
    HttpClient? httpClient,
  }) async {
    var target = _source!;
    for (var redirects = 0; redirects <= 5; redirects++) {
      if (_closed || (isCancelled?.call() ?? false)) throw StateError('FN TV range reader was closed');
      final request = await (httpClient ?? _http).getUrl(target).timeout(const Duration(seconds: 20));
      if (_closed || (isCancelled?.call() ?? false)) {
        request.abort();
        throw StateError('FN TV range reader was closed');
      }
      owner.add(request);
      _requests.add(request);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (target.origin == _source!.origin) _headers.forEach(request.headers.set);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final response = await request.close().timeout(const Duration(seconds: 30));
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode)) return (request, response);
      final location = response.headers.value(HttpHeaders.locationHeader);
      request.abort();
      owner.remove(request);
      _requests.remove(request);
      if (location == null || redirects == 5) throw const HttpException('CDN redirect limit reached');
      final next = target.resolve(location);
      if (!next.hasAuthority ||
          next.userInfo.isNotEmpty ||
          !const {'http', 'https'}.contains(next.scheme) ||
          (target.scheme == 'https' && next.scheme != 'https')) {
        throw const HttpException('Unsafe CDN redirect');
      }
      target = next;
    }
    throw const HttpException('CDN redirect limit reached');
  }

  Future<Uint8List> _block(
    int start,
    int end,
    Set<HttpClientRequest> owner, {
    bool Function()? isCancelled,
    HttpClient? httpClient,
  }) async {
    HttpClientRequest? active;
    try {
      final result = await _request(start, end, owner, isCancelled: isCancelled, httpClient: httpClient);
      active = result.$1;
      final response = result.$2;
      final expected = 'bytes $start-$end/$_total';
      if (response.statusCode != HttpStatus.partialContent ||
          response.headers.value(HttpHeaders.contentRangeHeader) != expected) {
        throw const HttpException('CDN returned an invalid byte range');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final part in response.timeout(const Duration(seconds: 30))) {
        if (_closed || (isCancelled?.call() ?? false) || bytes.length + part.length > end - start + 1) {
          throw const HttpException('Invalid CDN range length');
        }
        bytes.add(part);
      }
      if (bytes.length != end - start + 1) throw const HttpException('Truncated CDN range');
      return bytes.takeBytes();
    } finally {
      if (active != null) {
        owner.remove(active);
        _requests.remove(active);
        active.abort();
      }
    }
  }

  (int, int)? _range(String? value) {
    if (value == null) return _total > 0 ? (0, _total - 1) : null;
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(value);
    if (match == null || (match.group(1)!.isEmpty && match.group(2)!.isEmpty)) return null;
    final first = int.tryParse(match.group(1)!);
    final last = int.tryParse(match.group(2)!);
    final start = first ?? (_total - (last ?? 0)).clamp(0, _total);
    final end = first == null ? _total - 1 : (last ?? _total - 1).clamp(0, _total - 1);
    return start < _total && start <= end ? (start, end) : null;
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    final owner = <HttpClientRequest>{};
    final reader = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..autoUncompress = false;
    var adopted = false;
    var disconnected = false;
    Socket? downstream;
    StreamSubscription<Uint8List>? downstreamSubscription;
    void cancelReader() {
      disconnected = true;
      // Request.abort alone cannot stop a response body already handed out by
      // close(). Each reader owns a client, so cancelling it leaves others alive.
      reader.close(force: true);
      for (final pending in owner.toList()) {
        pending.abort();
        _requests.remove(pending);
      }
      owner.clear();
    }

    try {
      if (_closed || request.uri.path != _path || request.uri.hasQuery) {
        response.statusCode = 404;
        return;
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = 405;
        return;
      }
      if (_readers.length >= 3) {
        response.statusCode = 503;
        return;
      }
      final range = _range(request.headers.value(HttpHeaders.rangeHeader));
      if (range == null) {
        response.statusCode = 416;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$_total');
        return;
      }
      _readers.add(reader);
      adopted = true;
      final (start, end) = range;
      response.statusCode = request.headers.value(HttpHeaders.rangeHeader) == null ? 200 : 206;
      response.contentLength = end - start + 1;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, _contentType);
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (response.statusCode == 206) response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$_total');
      if (request.method == 'HEAD') return;
      // Keep the input side observable while no CDN bytes arrive. A normal
      // HttpResponse cannot report a peer disconnect until the next write.
      // detachSocket serializes the existing status/headers for us; close each
      // response connection so no pipelined request escapes the HTTP parser.
      response.persistentConnection = false;
      final socket = await response.detachSocket(writeHeaders: true);
      downstream = socket;
      _downstreams.add(socket);
      downstreamSubscription = socket.listen(
        (_) {},
        onDone: cancelReader,
        onError: (Object _, StackTrace _) => cancelReader(),
      );
      final queue = Queue<Future<Uint8List>>();
      var next = start;
      void schedule() {
        while (!_closed && !disconnected && queue.length < prefetch && next <= end) {
          final last = (next + chunkSize - 1).clamp(next, end);
          final future = _block(next, last, owner, isCancelled: () => disconnected, httpClient: reader);
          // Queued requests can fail before reaching the front of the queue.
          // Observe their errors immediately; awaiting still preserves failure.
          unawaited(future.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
          queue.add(future);
          next = last + 1;
        }
      }

      schedule();
      while (queue.isNotEmpty && !_closed && !disconnected) {
        final block = await queue.removeFirst();
        if (_closed || disconnected) break;
        await socket.addStream(
          Stream<Uint8List>.fromIterable([
            for (var offset = 0; offset < block.length; offset += 64 * 1024)
              Uint8List.sublistView(block, offset, (offset + 64 * 1024).clamp(offset, block.length)),
          ]),
        );
        schedule();
      }
      await socket.flush();
    } catch (_) {
      // Never turn a failed partial response into a successful truncated file.
      try {
        response.statusCode = 502;
        response.contentLength = 0;
      } catch (_) {
        /* Headers already sent. */
      }
    } finally {
      cancelReader();
      if (downstream != null) {
        _downstreams.remove(downstream);
        downstream.destroy();
      }
      await downstreamSubscription?.cancel();
      if (adopted) _readers.remove(reader);
      try {
        await response.close();
      } catch (_) {
        /* Consumer already disconnected. */
      }
    }
  }

  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _closed = true;
    for (final request in _requests.toList()) {
      request.abort();
    }
    _requests.clear();
    for (final reader in _readers.toList()) {
      reader.close(force: true);
    }
    _http.close(force: true);
    for (final socket in _downstreams.toList()) {
      socket.destroy();
    }
    await _server?.close(force: true);
  }
}
