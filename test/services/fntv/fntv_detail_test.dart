import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/library_query.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';
import 'package:plezy/services/fntv/fntv_client.dart';

import 'fntv_library_service_test.dart' show connection;
import 'fntv_transport_test.dart' show envelope;

void main() {
  late AppDatabase db;
  late FnTVClient client;
  final jobs = <String>[];
  var refuseCast = false;
  var emptyCast = false;
  var genreCalls = 0;
  const movie = {
    'guid': 'movie',
    'type': 'Movie',
    'title': 'Movie',
    'genres': [18, 28],
  };

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    FnTVApiCache.initialize(db);
    refuseCast = false;
    emptyCast = false;
    genreCalls = 0;
    jobs.clear();
    client = FnTVClient(
      connection: connection(),
      httpClient: MockClient((request) async {
        if (request.url.path.endsWith('/item/movie')) return envelope(movie);
        if (request.url.path.endsWith('/tag/genres')) {
          genreCalls++;
          return envelope([
            {'id': 18, 'value': 'Drama'},
            {'id': 28, 'value': 'Action'},
          ]);
        }
        if (request.url.path.endsWith('/person/list/movie')) {
          if (refuseCast) return envelope(<String, dynamic>{}, code: 500);
          return envelope({
            'list': emptyCast
                ? []
                : [
                    {'person_guid': 'actor-b', 'name': 'Actor B', 'job': 'Actor', 'order': 2},
                    {'person_guid': 'director', 'name': 'Director', 'job': 'Director', 'order': 0},
                    {
                      'person_guid': 'actor-a',
                      'name': 'Actor A',
                      'job': 'Actor',
                      'role': 'Lead',
                      'order': 1,
                      'profile_path': '/people/actor-a.jpg',
                    },
                    {'person_guid': 'writer', 'name': 'Writer', 'job': 'Screenplay', 'order': 0},
                  ],
          });
        }
        if (request.url.path.endsWith('/person/item/list')) {
          final job = jsonDecode(request.body)['job'] as String;
          jobs.add(job);
          return envelope({
            'list': job == 'Screenplay' ? [movie] : [],
            'total': job == 'Screenplay' ? 1 : 0,
          });
        }
        if (request.url.path.endsWith('/item/list')) {
          return envelope({
            'list': [movie],
            'total': 1,
          });
        }
        throw StateError('Unexpected detail request');
      }),
    );
  });
  tearDown(() async {
    await client.closeGracefully();
    await db.close();
  });

  test('detail credits keep actor order, role identity, artwork and separate crew lists', () async {
    final item = (await client.fetchItem('movie'))!;
    expect(item.roles!.map((person) => person.id), ['actor-a', 'actor-b']);
    expect(item.roles!.first.role, 'Lead');
    expect(item.roles!.first.thumbPath, '/v/api/v1/sys/img/people/actor-a.jpg');
    expect(item.directors, ['Director']);
    expect(item.writers, ['Writer']);
    expect(item.genres, ['Drama', 'Action']);
    await client.library.fetchPage('library', query: const LibraryQuery(limit: 50));
    final cached = (await client.cache.getMetadata(ServerId(connection().scopedServerId), 'movie'))!;
    expect(cached.roles!.map((person) => person.id), ['actor-a', 'actor-b']);
    expect(cached.genres, ['Drama', 'Action']);
    await client.fetchItem('movie');
    expect(genreCalls, 1);
  });

  test('cast failure preserves the playable detail and successful empty credits clear stale cached cast', () async {
    await client.fetchItem('movie');
    refuseCast = true;
    final item = (await client.fetchItem('movie'))!;
    expect(item.title, 'Movie');
    expect(item.roles, hasLength(2));
    expect(item.genres, ['Drama', 'Action']);
    expect((await client.cache.getMetadata(ServerId(connection().scopedServerId), 'movie'))!.roles, hasLength(2));
    refuseCast = false;
    emptyCast = true;
    await client.fetchItem('movie');
    expect((await client.cache.getMetadata(ServerId(connection().scopedServerId), 'movie'))!.roles, isEmpty);
  });

  test('person filmography queries the FN TV Screenplay job and includes its works', () async {
    final page = await client.fetchPersonMediaPage('person');
    expect(jobs, ['Actor', 'Director', 'Screenplay']);
    expect(page.items.single.id, 'movie');
  });
}
