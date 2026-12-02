import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';
import 'package:plezy/services/fntv/fntv_client.dart';

import 'fntv_library_service_test.dart' show connection;
import 'fntv_transport_test.dart' show envelope;

void main() {
  late AppDatabase db;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    FnTVApiCache.initialize(db);
  });
  tearDown(() async => db.close());

  test('IPTV recovery advances through playable lines and reports the selected source GUID', () async {
    final records = <Map<String, dynamic>>[];
    final client = FnTVClient(
      connection: connection(),
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/play/record')) {
          records.add(jsonDecode(request.body) as Map<String, dynamic>);
          return envelope(<String, dynamic>{});
        }
        return envelope({
          'live_channels': [
            {'guid': 'unavailable', 'path': 'https://live.test/unavailable', 'can_play': 0, 'sort_num': 0},
            {'guid': 'line-a', 'path': 'https://live.test/a', 'can_play': 1, 'sort_num': 1},
            {'guid': 'line-b', 'path': 'rtsp://viewer:line-password@live.test/b', 'can_play': 1, 'sort_num': 2},
            {'guid': 'unsafe', 'path': 'file:///private/local-file', 'can_play': 1, 'sort_num': 3},
          ],
        });
      }),
    );
    addTearDown(client.closeGracefully);
    final picked = (await client.liveTv.startSource('channel', sourceGuid: 'line-b'))!;
    expect(await picked.streamUrlAt(), 'rtsp://viewer:line-password@live.test/b');
    await picked.discard();
    expect(await picked.streamUrlAt(), isNull);
    expect(await client.liveTv.startSource('channel', sourceGuid: 'unavailable'), isNull);
    final first = (await client.liveTv.startPlayback('channel'))!;
    final protected = Uri.parse((await first.streamUrlAt())!);
    expect(protected.host, '127.0.0.1');
    expect(protected.toString(), isNot(contains('live.test')));
    expect(client.streamHeadersFor(protected.toString()), isEmpty);
    final second = (await first.recover(directStream: false, directStreamAudio: false))!;
    expect(await first.streamUrlAt(), isNull);
    expect(await second.streamUrlAt(), 'rtsp://viewer:line-password@live.test/b');
    await second.reportTimeline(state: 'playing', positionMs: 5000, durationMs: 0);
    expect(records.single, {'item_guid': 'channel', 'media_guid': 'line-b', 'ts': 0});
    expect(await second.recover(directStream: false, directStreamAudio: false), isNull);
    expect(await client.liveTv.startSource('channel', sourceGuid: 'missing'), isNull);
    expect(client.streamHeadersFor('rtsp://viewer:line-password@live.test/b'), isEmpty);
  });
}
