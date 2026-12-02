import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/media/account_preferences.dart';
import 'package:plezy/services/fntv/fntv_account_preferences_source.dart';
import 'package:plezy/services/fntv/fntv_transport.dart';

import 'fntv_transport_test.dart' show envelope;

void main() {
  test('an absent account preference blob is an empty first-use configuration', () async {
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        expect(request.url.path, '/v/api/v1/user/getData');
        expect(jsonDecode(request.body), {'key': FnTVAccountPreferencesSource.storageKey});
        return envelope(null, code: -6);
      }),
    );
    addTearDown(transport.close);
    final preferences = await FnTVAccountPreferencesSource(transport).read();
    expect(preferences.preferredAudioLanguage, isNull);
    expect(preferences.preferredSubtitleLanguage, isNull);
    expect(preferences.subtitlePlaybackMode, isNull);
  });

  test('the first preference write creates the blob and subsequent edits preserve remote fields', () async {
    Map<String, dynamic>? stored;
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map;
        expect(body['key'], FnTVAccountPreferencesSource.storageKey);
        if (request.url.path.endsWith('/getData')) {
          return stored == null ? envelope(null, code: -6) : envelope({'value': jsonEncode(stored)});
        }
        expect(request.url.path, '/v/api/v1/user/setData');
        stored = jsonDecode(body['value'] as String) as Map<String, dynamic>;
        return envelope(true);
      }),
    );
    addTearDown(transport.close);
    final source = FnTVAccountPreferencesSource(transport);
    final first = await source.write(AccountPreferencesPatch.of(AccountPreferenceKey.preferredAudioLanguage, 'zho'));
    expect(first.preferredAudioLanguage, 'zho');
    stored!['futureServerField'] = {'keep': true};
    final second = await source.write(
      AccountPreferencesPatch.of(AccountPreferenceKey.preferredSubtitleLanguage, 'eng'),
    );
    expect(second.preferredAudioLanguage, 'zho');
    expect(second.preferredSubtitleLanguage, 'eng');
    expect(stored!['futureServerField'], {'keep': true});
  });

  test('authentication and permission errors are not mistaken for absent preferences', () async {
    for (final code in [401, 403, -1]) {
      var writes = 0;
      final transport = FnTVTransport(
        baseUrl: 'http://nas.test',
        client: MockClient((request) async {
          if (request.url.path.endsWith('/setData')) writes++;
          return envelope(null, code: code);
        }),
      );
      addTearDown(transport.close);
      final source = FnTVAccountPreferencesSource(transport);
      await expectLater(source.read(), throwsA(isA<FnTVApiException>().having((e) => e.code, 'code', code)));
      await expectLater(
        source.write(AccountPreferencesPatch.of(AccountPreferenceKey.preferredAudioLanguage, 'zho')),
        throwsA(isA<FnTVApiException>().having((e) => e.code, 'code', code)),
      );
      expect(writes, 0);
    }
  });

  test('a failed first write is propagated and can be retried', () async {
    Map<String, dynamic>? stored;
    var fail = true;
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/getData')) {
          return stored == null ? envelope(null, code: -6) : envelope({'value': jsonEncode(stored)});
        }
        if (fail) return envelope(null, code: -6);
        stored = jsonDecode((jsonDecode(request.body) as Map)['value'] as String) as Map<String, dynamic>;
        return envelope(true);
      }),
    );
    addTearDown(transport.close);
    final source = FnTVAccountPreferencesSource(transport);
    final patch = AccountPreferencesPatch.of(AccountPreferenceKey.preferredAudioLanguage, 'zho');
    await expectLater(source.write(patch), throwsA(isA<FnTVApiException>().having((e) => e.code, 'code', -6)));
    fail = false;
    expect((await source.write(patch)).preferredAudioLanguage, 'zho');
  });
}
