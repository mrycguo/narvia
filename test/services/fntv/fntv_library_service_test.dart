import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/connection/connection.dart';
import 'package:plezy/media/library_query.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/fntv/fntv_library_service.dart';
import 'package:plezy/services/fntv/fntv_mappers.dart';
import 'package:plezy/services/fntv/fntv_transport.dart';

import 'fntv_transport_test.dart' show envelope;

FnTVConnection connection() => FnTVConnection(
  id: 'fntv-nas/viewer',
  baseUrl: 'http://nas.test',
  serverMachineId: 'nas',
  serverName: 'NAS',
  userId: 'viewer',
  userName: 'Viewer',
  accessToken: 'test-token',
  deviceId: 'test-device',
  createdAt: DateTime.utc(2026),
);

void main() {
  test('offset windows crossing server page boundaries contain exactly the requested items', () async {
    final pages = <int>[];
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final page = body['page'] as int;
        pages.add(page);
        expect(body['ancestor_guid'], 'movies');
        expect(body['parent_guid'], isNull);
        expect(body['exclude_grouped_video'], 1);
        expect(body['sort_column'], 'sort_title');
        expect(body['sort_type'], 'ASC');
        return envelope({
          'total': 125,
          'list': [
            for (var i = (page - 1) * 50; i < page * 50 && i < 125; i++)
              {'guid': '$i', 'title': 'Movie $i', 'type': 'Movie'},
          ],
        });
      }),
    );
    addTearDown(transport.close);
    final library = FnTVLibraryService(connection: connection(), transport: transport);
    final result = await library.fetchPage(
      'movies',
      query: const LibraryQuery(
        offset: 47,
        limit: 8,
        sort: LibrarySort(field: 'sort_title', direction: LibrarySortDirection.ascending),
      ),
    );
    expect(pages, [1, 2]);
    expect(result.items.map((item) => item.id), ['47', '48', '49', '50', '51', '52', '53', '54']);
    expect(result.totalCount, 125);
    expect(result.offset, 47);
    expect(
      result.items.every((item) => item.backend == MediaBackend.fntv && item.serverId == connection().scopedServerId),
      isTrue,
    );
  });

  test('IPTV libraries keep their channel type instead of becoming ordinary videos', () async {
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/mediadb/list')) {
          return envelope([
            {'guid': 'live', 'title': 'Live TV', 'category': 'IPTV'},
          ]);
        }
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect((body['tags'] as Map)['type'], ['LiveChannel']);
        return envelope({
          'total': 1,
          'list': [
            {'guid': 'channel-1', 'title': 'Channel', 'type': 'LiveChannel'},
          ],
        });
      }),
    );
    addTearDown(transport.close);
    final library = FnTVLibraryService(connection: connection(), transport: transport);
    final libraries = await library.fetchLibraries();
    expect(libraries.single.defaultBrowseKinds, [MediaKind.clip]);
    final page = await library.fetchPage('live', query: const LibraryQuery(kind: MediaKind.clip));
    expect(page.items.single.raw?['fntvType'], 'LiveChannel');
  });

  test('folder requests preserve parent semantics and grouping mode', () async {
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['parent_guid'], 'fv_folder');
        expect(body['ancestor_guid'], isNull);
        expect(body['exclude_grouped_video'], 0);
        return envelope({'total': 0, 'list': []});
      }),
    );
    addTearDown(transport.close);
    final library = FnTVLibraryService(connection: connection(), transport: transport);
    expect((await library.fetchPage('library', parentId: 'fv_folder', query: const LibraryQuery())).items, isEmpty);
  });

  test('metadata converts seconds and keeps only credential-free persistent fields', () {
    final item = FnTVMappers.item(
      {
        'guid': 'episode-1',
        'title': 'Episode',
        'type': 'Episode',
        'duration': 42,
        'ts': 7,
        'is_watched': 0,
        'is_favorite': 1,
        'season_number': 2,
        'episode_number': 3,
        'token': 'must-not-cache',
        'play_link': 'https://cdn.test/movie?token=must-not-cache',
        'poster': '/posters/cover.jpg',
      },
      connection(),
      seasonId: 'season-2',
      seriesId: 'show',
    );
    expect(item.durationMs, 42000);
    expect(item.viewOffsetMs, 7000);
    expect(item.parentId, 'season-2');
    expect(item.grandparentId, 'show');
    expect(item.index, 3);
    expect(item.isFavorite, isTrue);
    expect(item.thumbPath, '/v/api/v1/sys/img/posters/cover.jpg');
    expect(jsonEncode(item.toJson()).contains('must-not-cache'), isFalse);
    expect(FnTVMappers.imagePath('https://cdn.test/img?token=secret'), isNull);
    expect(FnTVMappers.imagePath('["/first.jpg","/second.jpg"]'), '/v/api/v1/sys/img/first.jpg');
  });
}
