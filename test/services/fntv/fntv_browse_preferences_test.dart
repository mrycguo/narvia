import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/media/library_query.dart';
import 'package:plezy/services/fntv/fntv_browse_preferences.dart';
import 'package:plezy/services/fntv/fntv_transport.dart';

import 'fntv_transport_test.dart' show envelope;

void main() {
  test('missing server values use defaults and scopes match the FN Web protocol', () async {
    final bodies = <Map>[];
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        bodies.add(jsonDecode(request.body) as Map);
        return envelope(null, code: -6);
      }),
    );
    addTearDown(transport.close);
    final preferences = FnTVBrowsePreferencesService(transport);
    expect(await preferences.read(libraryId: 'library', itemId: 'fv_folder'), isNull);
    expect(await preferences.read(), isNull);
    expect(bodies, [
      {'key': 'mdb:list:setting', 'mdb_guid': 'library', 'item_guid': 'fv_folder'},
      {'key': 'iptv:list:setting'},
    ]);
  });

  test('concurrent sort and layout edits preserve remote fields and stay within their folder', () async {
    final stored = <String, Map<String, dynamic>>{
      'fv_a': {
        'sort_field': 'create_time',
        'sort_type': 'DESC',
        'view_type': 'vertical_poster',
        'new_server_field': {'v': 1},
      },
      'fv_b': {'sort_field': 'release_date', 'sort_type': 'DESC', 'view_type': 'horizontal_poster'},
    };
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        expect(body['key'], 'mdb:list:setting');
        expect(body['mdb_guid'], 'library');
        final item = body['item_guid'] as String;
        if (request.url.path.endsWith('/getData')) return envelope({'value': jsonEncode(stored[item])});
        stored[item] = jsonDecode(body['value'] as String) as Map<String, dynamic>;
        return envelope(true);
      }),
    );
    addTearDown(transport.close);
    final preferences = FnTVBrowsePreferencesService(transport);
    await Future.wait([
      preferences.update(
        libraryId: 'library',
        itemId: 'fv_a',
        sort: const LibrarySort(field: 'sort_title', direction: LibrarySortDirection.ascending),
      ),
      preferences.update(libraryId: 'library', itemId: 'fv_a', viewType: 'list'),
      preferences.update(libraryId: 'library', itemId: 'fv_b', viewType: 'vertical_poster'),
    ]);
    final first = (await preferences.read(libraryId: 'library', itemId: 'fv_a'))!;
    expect(first.sort!.field, 'sort_title');
    expect(first.sort!.direction, LibrarySortDirection.ascending);
    expect(first.viewType, 'list');
    expect(first.values['new_server_field'], {'v': 1});
    expect(stored['fv_b']!['sort_field'], 'release_date');
    expect(stored['fv_b']!['view_type'], 'vertical_poster');
  });

  test('a rejected write remains an error and does not prevent a later retry', () async {
    var fail = true;
    var writes = 0;
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/getData')) return envelope({'value': '{}'});
        writes++;
        return envelope(true, code: fail ? 403 : 0);
      }),
    );
    addTearDown(transport.close);
    final preferences = FnTVBrowsePreferencesService(transport);
    await expectLater(preferences.update(libraryId: 'library', viewType: 'list'), throwsA(isA<FnTVApiException>()));
    fail = false;
    await preferences.update(libraryId: 'library', viewType: 'list');
    expect(writes, 2);
  });
}
