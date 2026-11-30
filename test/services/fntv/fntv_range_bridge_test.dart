import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/services/fntv/fntv_range_bridge.dart';

void main() {
  test('range bridge serves exact bytes, suffix ranges, HEAD and invalid ranges', () async {
    final media = List.generate(1024, (index) => index % 251);
    final ranges = <(int, int)>[];
    var active = 0;
    var peak = 0;
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      try {
        expect(request.headers.value('authorization'), isNull);
        expect(request.headers.value('authx'), isNull);
        expect(request.headers.value('cookie'), 'provider_session=grant');
        final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(request.headers.value('range')!)!;
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!);
        ranges.add((start, end));
        active++;
        if (active > peak) peak = active;
        request.response.statusCode = 206;
        request.response.headers.set('content-range', 'bytes $start-$end/${media.length}');
        request.response.contentLength = end - start + 1;
        await Future<void>.delayed(const Duration(milliseconds: 3));
        request.response.add(media.sublist(start, end + 1));
        await request.response.close();
      } finally {
        active--;
      }
    });
    final bridge = FnTVRangeBridge(chunkSize: 64);
    final client = http.Client();
    addTearDown(() async {
      client.close();
      await bridge.close();
      await upstream.close(force: true);
    });
    final url = await bridge.open(Uri.parse('http://127.0.0.1:${upstream.port}/file'), {
      'Cookie': 'provider_session=grant; Trim-MC-token=nas-secret',
      'Authorization': 'nas-secret',
      'Authx': 'signature',
    });
    final response = await client.get(Uri.parse(url), headers: {'Range': 'bytes=37-462'});
    expect(response.statusCode, 206);
    expect(response.headers['content-range'], 'bytes 37-462/1024');
    expect(response.bodyBytes, media.sublist(37, 463));
    expect(ranges.every((range) => range.$2 - range.$1 + 1 <= 64), isTrue);
    expect(peak, lessThanOrEqualTo(3));
    expect((await client.get(Uri.parse(url), headers: {'Range': 'bytes=-13'})).bodyBytes, media.sublist(1011));
    final head = await client.head(Uri.parse(url));
    expect(head.statusCode, 200);
    expect(head.headers['content-length'], '1024');
    for (final range in ['bytes=2000-', 'bytes=9-2', 'bytes=0-1,3-4', 'bytes=-0']) {
      expect((await client.get(Uri.parse(url), headers: {'Range': range})).statusCode, 416);
    }
    expect((await client.get(Uri.parse(url).replace(path: '/wrong'))).statusCode, 404);
  });

  test('CDN redirect never forwards origin-specific cookies to a second origin', () async {
    final destination = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    destination.listen((request) async {
      expect(request.headers.value('cookie'), isNull);
      expect(request.headers.value('authorization'), isNull);
      final range = request.headers.value('range')!;
      final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      request.response.statusCode = 206;
      request.response.headers.set('content-range', 'bytes $start-$end/16');
      request.response.contentLength = end - start + 1;
      request.response.add(List.filled(end - start + 1, 7));
      await request.response.close();
    });
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      request.response.statusCode = 302;
      request.response.headers.set('location', 'http://127.0.0.1:${destination.port}/file');
      await request.response.close();
    });
    final bridge = FnTVRangeBridge(chunkSize: 8);
    addTearDown(() async {
      await bridge.close();
      await origin.close(force: true);
      await destination.close(force: true);
    });
    final url = await bridge.open(Uri.parse('http://127.0.0.1:${origin.port}/file'), {
      'Cookie': 'provider_session=grant',
    });
    expect((await http.get(Uri.parse(url))).bodyBytes, List.filled(16, 7));
    await bridge.close();
    await expectLater(http.get(Uri.parse(url)), throwsA(isA<http.ClientException>()));
  });
}
