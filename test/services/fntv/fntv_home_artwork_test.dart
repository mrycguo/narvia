import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';
import 'package:plezy/services/fntv/fntv_client.dart';
import 'package:plezy/services/fntv/fntv_library_service.dart';
import 'package:plezy/services/fntv/fntv_mappers.dart';
import 'package:plezy/services/fntv/fntv_transport.dart';
import 'package:plezy/services/settings_service.dart';

import 'fntv_library_service_test.dart' show connection;
import 'fntv_transport_test.dart' show envelope;

void main() {
  late AppDatabase db;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    FnTVApiCache.initialize(db);
  });
  tearDown(() => db.close());

  test('resume artwork uses detail backdrops without replacing current progress', () async {
    final paths = <String>[];
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        paths.add(request.url.path);
        if (request.url.path.endsWith('/play/list')) {
          return envelope([
            {
              'guid': 'movie',
              'type': 'Movie',
              'title': 'Current title',
              'poster': '/poster.jpg',
              'ts': 19,
              'duration': 100,
              'is_favorite': 1,
            },
          ]);
        }
        return envelope({
          'guid': 'movie',
          'type': 'Movie',
          'title': 'Detail title',
          'backdrops': '["/backdrop.jpg"]',
          'watched_ts': 2,
          'duration': 80,
        });
      }),
    );
    addTearDown(transport.close);
    final service = FnTVLibraryService(connection: connection(), transport: transport, cache: FnTVApiCache.instance);
    final item = (await service.continueWatching()).single;
    expect(item.heroArtCandidates(containerAspectRatio: 16 / 9), ['/v/api/v1/sys/img/backdrop.jpg']);
    expect(item.thumbPath, '/v/api/v1/sys/img/poster.jpg');
    expect(item.title, 'Current title');
    expect(item.viewOffsetMs, 19000);
    expect(item.durationMs, 100000);
    expect(item.isFavorite, isTrue);
    final persisted = await FnTVApiCache.instance.getMetadata(ServerId(connection().scopedServerId), 'movie');
    expect(persisted!.viewOffsetMs, 19000);
    expect(persisted.durationMs, 100000);
    expect(persisted.isFavorite, isTrue);
    expect(paths, ['/v/api/v1/play/list', '/v/api/v1/item/movie']);
    await service.continueWatching();
    expect(paths.where((path) => path.endsWith('/item/movie')), hasLength(1));
  });

  test('episodes inherit series artwork and deduplicate shared season and series reads', () async {
    final calls = <String, int>{};
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        final id = request.url.pathSegments.last;
        calls.update(id, (value) => value + 1, ifAbsent: () => 1);
        if (id == 'list') {
          return envelope([
            for (final id in ['e1', 'e2'])
              {'guid': id, 'type': 'Episode', 'parent_guid': 'season', 'poster': '/episode.jpg', 'ts': 12},
          ]);
        }
        return envelope(switch (id) {
          'season' => {'guid': id, 'type': 'Season', 'parent_guid': 'show'},
          'show' => {'guid': id, 'type': 'TV', 'backdrops': '["/series.jpg"]', 'posters': '["/series-poster.jpg"]'},
          _ => {'guid': id, 'type': 'Episode', 'parent_guid': 'season'},
        });
      }),
    );
    addTearDown(transport.close);
    final items = await FnTVLibraryService(connection: connection(), transport: transport).continueWatching();
    expect(items.map((item) => item.id), ['e1', 'e2']);
    for (final item in items) {
      expect(item.grandparentId, 'show');
      expect(item.heroArtCandidates(containerAspectRatio: 16 / 9).first, '/v/api/v1/sys/img/series.jpg');
      expect(item.posterThumb(mode: EpisodePosterMode.seriesPoster), '/v/api/v1/sys/img/series-poster.jpg');
      expect(item.viewOffsetMs, 12000);
    }
    expect(calls['season'], 1);
    expect(calls['show'], 1);
  });

  test('unavailable detail falls back to the poster without dropping resume entries', () async {
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/play/list')) {
          return envelope([
            {'guid': 'movie', 'type': 'Movie', 'poster': '/poster.jpg', 'ts': 8},
          ]);
        }
        return envelope(<String, dynamic>{}, code: 500);
      }),
    );
    addTearDown(transport.close);
    final item = (await FnTVLibraryService(connection: connection(), transport: transport).continueWatching()).single;
    expect(item.viewOffsetMs, 8000);
    expect(item.heroArtCandidates(containerAspectRatio: 16 / 9), ['/v/api/v1/sys/img/poster.jpg']);
  });

  test('resume hydration is scoped to requested rows and has at most four concurrent reads', () async {
    var active = 0, peak = 0;
    final fetched = <String>[];
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/play/list')) {
          return envelope([
            for (var i = 0; i < 10; i++) {'guid': '$i', 'type': 'Movie', 'ancestor_guid': i == 0 ? 'hidden' : 'movies'},
          ]);
        }
        final id = request.url.pathSegments.last;
        fetched.add(id);
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 10));
        active--;
        return envelope({'guid': id, 'type': 'Movie', 'backdrops': '["/bg.jpg"]'});
      }),
    );
    addTearDown(transport.close);
    final items = await FnTVLibraryService(
      connection: connection(),
      transport: transport,
    ).continueWatching(count: 6, excludedLibraryIds: {'hidden'});
    expect(items.map((item) => item.id), ['1', '2', '3', '4', '5', '6']);
    expect(fetched.toSet(), {'1', '2', '3', '4', '5', '6'});
    expect(peak, inInclusiveRange(2, 4));
  });

  test('movie and TV shelves keep portrait intent without reclassifying unrecognized videos', () async {
    final client = FnTVClient(
      connection: connection(),
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/mediadb/list')) {
          return envelope([
            {'guid': 'movies', 'title': 'Movies', 'category': 'Movie'},
            {'guid': 'shows', 'title': 'Shows', 'category': 'TV'},
            {'guid': 'other', 'title': 'Other', 'category': 'Others'},
          ]);
        }
        final library = (jsonDecode(request.body) as Map)['ancestor_guid'];
        return envelope({
          'total': 2,
          'list': [
            {'guid': 'recognized', 'type': library == 'shows' ? 'TV' : 'Movie'},
            {'guid': 'unrecognized', 'type': 'Video'},
          ],
        });
      }),
    );
    addTearDown(client.closeGracefully);
    final hubs = await client.fetchGlobalHubs(includePlaybackHubs: false);
    expect(hubs[0].cardShapeOverride, CardShape.poster);
    expect(hubs[1].cardShapeOverride, CardShape.poster);
    expect(hubs[2].cardShapeOverride, isNull);
    expect(hubs[0].items.last.kind, MediaKind.clip);
    expect(hubs[0].copyWith(items: hubs[0].items.reversed.toList()).cardShapeOverride, CardShape.poster);
    expect((await client.fetchMoreHubItems(hubs.first.id)).map((item) => item.id), ['recognized', 'unrecognized']);
  });

  test('account-scoped cached artwork is reused without leaking another account image', () async {
    final own = connection();
    final other = own.copyWith(id: 'fntv-nas/other', userId: 'other');
    await FnTVApiCache.instance.putMetadata(
      ServerId(other.scopedServerId),
      FnTVMappers.item({'guid': 'movie', 'type': 'Movie', 'backdrops': '["/other.jpg"]'}, other),
    );
    final cached = FnTVMappers.item({'guid': 'movie', 'type': 'Movie', 'backdrops': '["/own.jpg"]'}, own);
    await FnTVApiCache.instance.putMetadata(ServerId(own.scopedServerId), cached);
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        expect(request.url.path, '/v/api/v1/play/list');
        return envelope([
          {'guid': 'movie', 'type': 'Movie', 'ts': 9},
        ]);
      }),
    );
    addTearDown(transport.close);
    final item = (await FnTVLibraryService(
      connection: own,
      transport: transport,
      cache: FnTVApiCache.instance,
    ).continueWatching()).single;
    expect(item.artPath, '/v/api/v1/sys/img/own.jpg');
    expect(item.viewOffsetMs, 9000);
  });
}
