import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:plezy/connection/connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';
import 'package:plezy/services/fntv/fntv_auth_service.dart';
import 'package:plezy/services/fntv/fntv_client.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/services/fntv/fntv_playback_preferences.dart';
import 'package:plezy/services/subtitle_preference.dart';
import 'package:plezy/mpv/mpv.dart' show SubtitleTrack;
import '../../test_helpers/prefs.dart';
import '../../../scripts/narvia/acceptance_journal.dart';

// Explicit opt-in: no CI access to a private NAS or its credentials. The test
// does not write watch state; authentication and optional task-owned HLS
// sessions are recorded by the owner's
// private workspace journal before the corresponding request.
const enabled = bool.fromEnvironment('NARVIA_FNTV_NAS_TEST');
const syntheticItemId = String.fromEnvironment('NARVIA_FNTV_SAMPLE_ID');
const verifyHls = bool.fromEnvironment('NARVIA_FNTV_NAS_HLS_TEST');

Future<String> journal(String action, String operation, {String? id, required String state}) =>
    writeNasAcceptanceRecord(
      workspace: Directory('..').absolute.path,
      phase: action == 'begin'
          ? 'prepared'
          : action == 'failed'
          ? 'failed'
          : 'completed',
      operation: operation,
      target: '/v/api/v1/$operation; exact synthetic sample item=$syntheticItemId',
      state: state,
      id: id,
    );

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
      expect(
        RegExp(r'^[a-f0-9]{32}$').hasMatch(syntheticItemId),
        isTrue,
        reason: 'Pass the exact task-owned fixture as NARVIA_FNTV_SAMPLE_ID',
      );
      resetSharedPreferencesForTest();
      // This explicitly opted-in test uses real HTTP, while keeping preferences
      // in memory. The widget binding's default HTTP stub would return 400.
      final previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previousOverrides);
      final values = credentials();
      final auth = FnTVAuthService();
      final login = await journal('begin', 'login', state: 'No integration test session');
      late final FnTVConnection connection;
      try {
        connection = await auth.authenticateByName(
          baseUrl: values['FNTV_BASE_URL']!,
          username: values['FNTV_USERNAME']!,
          password: values['FNTV_PASSWORD']!,
          deviceId: 'narvia-protocol-acceptance',
        );
      } catch (error) {
        await journal('failed', 'login', id: login, state: 'Authentication failed: ${error.runtimeType}');
        rethrow;
      }
      await journal('append', 'login', id: login, state: 'Temporary session created; no media state changed');
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      FnTVApiCache.initialize(db);
      final client = FnTVClient(connection: connection);
      try {
        final libraries = await client.fetchLibraries();
        expect(libraries, isNotEmpty);
        for (final library in libraries) {
          await client.browsePreferences.read(libraryId: library.id);
        }
        final items = await client.searchItems('Narvia');
        expect(items, isNotEmpty);
        final playable = items.firstWhere((item) => item.id == syntheticItemId);
        expect([MediaKind.movie, MediaKind.episode, MediaKind.clip], contains(playable.kind));
        final detail = await client.fetchItem(playable.id);
        expect(detail, isNotNull);
        final result = await client.getPlaybackInitialization(
          PlaybackInitializationOptions(metadata: detail!, selectedMediaIndex: 0),
        );
        expect(result.videoUrl, contains('/media/range/'));
        expect(result.mediaInfo!.audioTracks, isNotEmpty);
        expect(result.isTranscoding, isFalse);
        if (verifyHls) {
          final file = result.availableVersions
              .firstWhere((version) => version.id == result.selectedMediaSourceId)
              .parts
              .single
              .file;
          expect(file, '/vol1/@team/媒体中心/影视库/movie/Narvia Acceptance Samples/Narvia.Protocol.Sample.2026.mkv');
          final embedded = result.mediaInfo!.subtitleTracks.where((track) => !track.external).first;
          await const FnTVPlaybackPreferences(forceH264: true).save(connection.accountScope);
          final opening = await journal(
            'begin',
            'play/play',
            state: 'Create temporary HLS for verified task-owned fixture; no progress write',
          );
          String? sessionId;
          try {
            final hls = await client.getPlaybackInitialization(
              PlaybackInitializationOptions(
                metadata: detail,
                selectedMediaIndex: result.selectedMediaIndex,
                selectedMediaSourceId: result.selectedMediaSourceId,
                preferredSubtitleTrack: SubtitlePreference.track(
                  SubtitleTrack(id: 'source:${embedded.id}', language: embedded.language),
                ),
              ),
            );
            sessionId = hls.playSessionId;
            await journal('append', 'play/play', id: opening, state: 'Temporary HLS session created');
            expect(hls.isTranscoding, isTrue);
            final uri = Uri.parse(hls.videoUrl!);
            final origin = Uri.parse(connection.baseUrl);
            expect(uri.origin, origin.origin);
            final httpClient = http.Client();
            try {
              final request = http.Request('GET', uri)..followRedirects = false;
              request.headers.addAll(client.resourceHeadersFor(uri.toString()));
              final response = await httpClient.send(request);
              expect(response.statusCode, 200);
              final manifest = utf8.decode(await response.stream.toBytes());
              expect(manifest, startsWith('#EXTM3U'));
              final status = await client.playback.transcodeStatus(sessionId!);
              expect(status, isNotNull);
              // ignore: avoid_print
              print(
                jsonEncode({
                  'syntheticHls': true,
                  'transcodeStatusRead': true,
                  'embeddedSubtitleRequested': true,
                  'subtitleRendition': manifest.contains('TYPE=SUBTITLES'),
                }),
              );
            } finally {
              httpClient.close();
            }
          } catch (error) {
            if (sessionId == null) {
              await journal('failed', 'play/play', id: opening, state: 'Negotiation failed: ${error.runtimeType}');
            }
            rethrow;
          } finally {
            if (sessionId != null) {
              final closing = await journal('begin', 'media/p', state: 'Release temporary task-owned HLS session');
              try {
                await client.playback.discard(sessionId);
                await journal('append', 'media/p', id: closing, state: 'Temporary HLS session released');
              } catch (error) {
                await journal('failed', 'media/p', id: closing, state: 'Session cleanup failed: ${error.runtimeType}');
                rethrow;
              }
            }
            await const FnTVPlaybackPreferences().save(connection.accountScope);
          }
        }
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
        } catch (error) {
          await journal('failed', 'user/logout', id: logout, state: 'Logout failed: ${error.runtimeType}');
          rethrow;
        } finally {
          await db.close();
        }
      }
    },
    skip: !enabled,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
