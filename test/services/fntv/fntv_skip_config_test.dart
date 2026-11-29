import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';
import 'package:plezy/services/fntv/fntv_client.dart';
import 'package:plezy/services/fntv/fntv_playback_service.dart';

import 'fntv_library_service_test.dart' show connection;
import 'fntv_transport_test.dart' show envelope;

void main() {
  late AppDatabase db;
  late FnTVClient client;
  final saves = <Map<String, dynamic>>[];
  String? configGuid;
  String? parentGuid;
  var rejectSave = false;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    FnTVApiCache.initialize(db);
    configGuid = 'season-config';
    parentGuid = 'show-parent';
    rejectSave = false;
    saves.clear();
    client = FnTVClient(
      connection: connection(),
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/play/info')) {
          return envelope({
            'parent_guid': parentGuid,
            'play_config': {'guid': configGuid, 'skip_opening': 20, 'skip_ending': 30},
            'item': {'duration': 1000},
          });
        }
        expect(request.url.path, '/v/api/v1/play/setConfigByItem');
        saves.add(jsonDecode(request.body) as Map<String, dynamic>);
        return envelope(<String, dynamic>{}, code: rejectSave ? 500 : 0);
      }),
    );
  });
  tearDown(() async {
    await client.closeGracefully();
    await db.close();
  });

  test('saves on the server configuration GUID and updates cached playback markers', () async {
    final original = (await client.playback.skipConfig('episode'))!;
    expect(original.guid, 'season-config');
    await client.playback.saveSkipConfig(
      'episode',
      FnTVSkipConfig(guid: original.guid, openingSeconds: 45, endingSeconds: 60),
    );
    expect(saves.single, {'guid': 'season-config', 'skip_opening': 45, 'skip_ending': 60});
    final extras = await client.playback.extras('episode', cacheOnly: true);
    expect(extras.markers[0].endTimeOffset, 45000);
    expect(extras.markers[1].startTimeOffset, 940000);
  });

  test('uses the returned parent GUID when no configuration exists, never the episode GUID', () async {
    configGuid = null;
    expect((await client.playback.skipConfig('episode'))!.guid, 'show-parent');
    parentGuid = null;
    expect(await client.playback.skipConfig('episode'), isNull);
    expect(saves, isEmpty);
  });

  test('a refused save preserves the previous timings and invalid values send no request', () async {
    await client.playback.skipConfig('episode');
    rejectSave = true;
    await expectLater(
      client.playback.saveSkipConfig(
        'episode',
        const FnTVSkipConfig(guid: 'season-config', openingSeconds: 50, endingSeconds: 55),
      ),
      throwsException,
    );
    final extras = await client.playback.extras('episode', cacheOnly: true);
    expect(extras.markers[0].endTimeOffset, 20000);
    expect(extras.markers[1].startTimeOffset, 970000);
    await expectLater(
      client.playback.saveSkipConfig(
        'episode',
        const FnTVSkipConfig(guid: 'season-config', openingSeconds: 601, endingSeconds: 0),
      ),
      throwsArgumentError,
    );
    expect(saves, hasLength(1));
  });
}
