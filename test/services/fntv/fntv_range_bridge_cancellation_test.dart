import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/services/fntv/fntv_range_bridge.dart';

void main() {
  test('disconnecting a reader promptly cancels its stalled prefetch without closing the bridge', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <Socket>{};
    final started = Completer<void>();
    final cancelled = Completer<void>();
    var requested = 0;
    var disconnected = 0;
    upstream.listen((request) async {
      final range = request.headers.value('range')!;
      if (range == 'bytes=0-0') {
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes 0-0/4096');
        request.response.contentLength = 1;
        request.response.add([1]);
        await request.response.close();
        return;
      }
      requested++;
      final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
      final first = int.parse(match.group(1)!);
      final last = int.parse(match.group(2)!);
      request.response.statusCode = 206;
      request.response.headers.set('content-range', 'bytes $first-$last/4096');
      request.response.contentLength = last - first + 1;
      if (first >= 2048) {
        request.response.add(List.filled(last - first + 1, 7));
        await request.response.close();
        return;
      }
      final socket = await request.response.detachSocket(writeHeaders: true);
      sockets.add(socket);
      socket.listen(
        (_) {},
        onDone: () {
          sockets.remove(socket);
          disconnected++;
          if (disconnected == 3 && !cancelled.isCompleted) cancelled.complete();
        },
      );
      if (requested == 3 && !started.isCompleted) started.complete();
    });
    final bridge = FnTVRangeBridge(chunkSize: 64);
    final downstream = HttpClient();
    addTearDown(() async {
      downstream.close(force: true);
      await bridge.close();
      for (final socket in sockets.toList()) {
        socket.destroy();
      }
      await upstream.close(force: true);
    });
    final url = await bridge.open(Uri.parse('http://127.0.0.1:${upstream.port}/file'), {});
    final request = await downstream.getUrl(Uri.parse(url));
    final response = request.close().then<HttpClientResponse?>(
      (value) => value,
      onError: (Object _, StackTrace _) => null,
    );
    await started.future.timeout(const Duration(seconds: 5));
    expect(requested, 3, reason: 'the stalled reader must not schedule beyond its prefetch bound');
    downstream.close(force: true);
    await cancelled.future.timeout(const Duration(seconds: 2));
    expect(requested, 3, reason: 'cancelled readers must not request more chunks');
    await response;
    final other = await http.get(Uri.parse(url), headers: {'Range': 'bytes=2048-2055'});
    expect(other.statusCode, 206);
    expect(other.bodyBytes, List.filled(8, 7), reason: 'another reader on the same bridge remains usable');
  });

  test('an invalid producer body fails instead of becoming a successful truncated range', () async {
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      final range = request.headers.value('range')!;
      final probe = range == 'bytes=0-0';
      final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
      final first = int.parse(match.group(1)!);
      final last = int.parse(match.group(2)!);
      request.response.statusCode = 206;
      request.response.headers.set('content-range', 'bytes $first-$last/1024');
      final length = probe ? 1 : last - first;
      request.response.contentLength = length;
      request.response.add(List.filled(length, 1));
      await request.response.close();
    });
    final bridge = FnTVRangeBridge(chunkSize: 64);
    addTearDown(() async {
      await bridge.close();
      await upstream.close(force: true);
    });
    final url = await bridge.open(Uri.parse('http://127.0.0.1:${upstream.port}/file'), {});
    await expectLater(http.get(Uri.parse(url), headers: {'Range': 'bytes=0-63'}), throwsA(isA<http.ClientException>()));
  });
}
