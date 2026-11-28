import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';
import 'package:plezy/services/fntv/fntv_auth_service.dart';
import 'package:plezy/services/fntv/fntv_client.dart';
import 'package:plezy/services/playback_initialization_types.dart';

// Explicit opt-in: no CI access to a private NAS or its credentials. The test
// reads media only; creating/revoking its session is recorded by the owner's
// private workspace journal before the corresponding request.
const enabled = bool.fromEnvironment('NARVIA_FNTV_NAS_TEST');

Future<String> journal(String action, String operation, {String? id, required String state}) async {
  final script = action == 'begin'
      ? "from nas_journal import begin; import sys; print(begin(sys.argv[1], '/v/api/v1/'+sys.argv[1], 'Verify Dart FN TV client read paths', {'state':sys.argv[2]}))"
      : "from nas_journal import append; import sys; append(sys.argv[1], 'completed', sys.argv[2], '/v/api/v1/'+sys.argv[2], 'Verify Dart FN TV client read paths', {'result':sys.argv[3]})";
  final result = await Process.run(
    'python3',
    ['-c', script, ?id, operation, state],
    environment: {'PYTHONPATH': '../scripts', 'PYTHONDONTWRITEBYTECODE': '1'},
  );
  if (result.exitCode != 0) throw StateError('NAS journal could not be recorded');
  return result.stdout.toString().trim();
}

Map<String, String> credentials() {
  final file = File('../.secrets/fntv.env');
  if (file.statSync().mode & 0x3f != 0) throw StateError('Credential file must have mode 600');
  final values = <String, String>{};
  for (final raw in file.readAsLinesSync()) {
    final index = raw.indexOf('=');
    if (index < 1 || raw.trimLeft().startsWith('#')) continue;
    var value = raw.substring(index + 1).trim();
    if (value.length > 1 &&
        ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'")))) {
      value = value.substring(1, value.length - 1);
    }
    values[raw.substring(0, index).trim()] = value;
  }
  return values;
}

void main() {
  test(
    'real NAS: browse, resolve task-owned media and enumerate IPTV',
    () async {
      final values = credentials();
      final auth = FnTVAuthService();
      final login = await journal('begin', 'login', state: 'No integration test session');
      final connection = await auth.authenticateByName(
        baseUrl: values['FNTV_BASE_URL']!,
        username: values['FNTV_USERNAME']!,
        password: values['FNTV_PASSWORD']!,
        deviceId: 'narvia-protocol-acceptance',
      );
      await journal('append', 'login', id: login, state: 'Temporary session created; no media state changed');
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      FnTVApiCache.initialize(db);
      final client = FnTVClient(connection: connection);
      try {
        final libraries = await client.fetchLibraries();
        expect(libraries, isNotEmpty);
        final items = await client.searchItems('Narvia');
        expect(items, isNotEmpty);
        final playable = items
            .where(
              (item) => item.kind == MediaKind.movie || item.kind == MediaKind.episode || item.kind == MediaKind.clip,
            )
            .first;
        final detail = await client.fetchItem(playable.id);
        expect(detail, isNotNull);
        final result = await client.getPlaybackInitialization(
          PlaybackInitializationOptions(metadata: detail!, selectedMediaIndex: 0),
        );
        expect(result.videoUrl, contains('/media/range/'));
        expect(result.mediaInfo!.audioTracks, isNotEmpty);
        expect(result.isTranscoding, isFalse);
        final channels = await client.liveTv.fetchChannels();
        expect(channels, isNotEmpty);
        final sources = await client.liveTv.sources(channels.first.key);
        expect(sources, isNotEmpty);
        // Counts only: no private titles, paths, endpoint URLs or credentials.
        // ignore: avoid_print
        print(
          jsonEncode({
            'libraries': libraries.length,
            'syntheticHits': items.length,
            'audioTracks': result.mediaInfo!.audioTracks.length,
            'iptvChannels': channels.length,
            'firstChannelLines': sources.length,
          }),
        );
      } finally {
        await client.closeGracefully();
        final logout = await journal('begin', 'user/logout', state: 'Temporary test session active');
        try {
          await auth.logout(connection);
          await journal(
            'append',
            'user/logout',
            id: logout,
            state: 'Temporary session revoked; no media state changed',
          );
        } finally {
          await db.close();
        }
      }
    },
    skip: !enabled,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
