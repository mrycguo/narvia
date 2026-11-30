import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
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

  test('refresh, reidentification and both removal modes use their distinct FN protocol bodies', () async {
    final requests = <http.Request>[];
    final client = FnTVClient(
      connection: connection(),
      httpClient: MockClient((request) async {
        requests.add(request);
        return envelope(<String, dynamic>{});
      }),
    );
    addTearDown(client.closeGracefully);
    final directory = MediaItem.fntv(
      id: 'directory',
      kind: MediaKind.folder,
      serverId: connection().scopedServerId,
      raw: {'fntvType': 'Directory'},
    );
    await client.refreshItem(directory.id);
    await client.reidentifyItem(directory);
    await client.removeItem('retained-files', deleteFile: false);
    await client.removeItem('task-owned-files', deleteFile: true);
    expect(requests.map((request) => (request.method, request.url.path)), [
      ('POST', '/v/api/v1/item/refresh'),
      ('POST', '/v/api/v1/scrap/rescrap'),
      ('DELETE', '/v/api/v1/item/retained-files'),
      ('DELETE', '/v/api/v1/item/task-owned-files'),
    ]);
    expect(requests.map((request) => jsonDecode(request.body)), [
      {'item_guid': 'directory'},
      {'item_guid': 'directory', 'type': 'Directory'},
      {'delete_file': 0},
      {'delete_file': 1},
    ]);
    expect(requests.every((request) => request.url.query.isEmpty), isTrue);
    expect(connection().isAdministrator, isFalse);
  });

  test('server refusal keeps cached metadata and is not reported as a successful deletion', () async {
    final client = FnTVClient(
      connection: connection(),
      httpClient: MockClient((request) async => http.Response('', 403)),
    );
    addTearDown(client.closeGracefully);
    final item = MediaItem.fntv(
      id: 'protected',
      kind: MediaKind.movie,
      title: 'Retained',
      serverId: connection().scopedServerId,
    );
    final scope = ServerId(connection().scopedServerId);
    await client.cache.putMetadata(scope, item);
    await expectLater(client.removeItem(item.id, deleteFile: true), throwsA(isA<MediaServerAuthException>()));
    expect((await client.cache.getMetadata(scope, item.id))?.title, 'Retained');
  });
}
