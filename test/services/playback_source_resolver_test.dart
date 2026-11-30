import 'dart:io';
import 'package:plezy/connection/connection.dart';
import 'package:plezy/services/fntv/fntv_client.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plezy/media/ids.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/media_backend.dart';

import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/models/download_models.dart';
import 'package:plezy/models/transcode_quality_preset.dart';
import 'package:plezy/services/download_storage_service.dart';
import 'package:plezy/services/multi_server_manager.dart';
import 'package:plezy/services/playback_context.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/services/playback_source_resolver.dart';
import 'package:plezy/services/saf_storage_service.dart';
import 'package:plezy/services/settings_service.dart';
import '../test_helpers/io_fakes.dart';
import '../test_helpers/media_items.dart';
import '../test_helpers/prefs.dart';
import 'package:plezy/services/fntv/fntv_playback_preferences.dart';
import '../test_helpers/saf_fakes.dart';

class _PlaybackClient implements MediaServerClient {
  _PlaybackClient({this.clientBackend = MediaBackend.plex, PlaybackInitializationResult? result})
    : result =
          result ??
          PlaybackInitializationResult(availableVersions: const [], videoUrl: 'https://example.com/video.mp4');

  final MediaBackend clientBackend;
  final PlaybackInitializationResult result;

  @override
  ServerId get serverId => ServerId('srv');

  @override
  MediaBackend get backend => clientBackend;

  @override
  double get watchedThreshold => 0.9;

  @override
  Map<String, String> get streamHeaders => const {'X-Test': 'token'};

  @override
  void close() {}

  @override
  Future<PlaybackInitializationResult> getPlaybackInitialization(PlaybackInitializationOptions options) async => result;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FnTVPlaybackClient extends FnTVClient {
  _FnTVPlaybackClient()
    : super(
        connection: FnTVConnection(
          id: 'srv',
          baseUrl: 'https://nas.test',
          serverMachineId: 'nas',
          serverName: 'NAS',
          userId: 'viewer',
          userName: 'Viewer',
          accessToken: 'test-token',
          deviceId: 'test-device',
          createdAt: DateTime.utc(2026),
        ),
      );

  @override
  ServerId get serverId => ServerId('srv');

  @override
  Future<PlaybackInitializationResult> getPlaybackInitialization(PlaybackInitializationOptions options) async =>
      PlaybackInitializationResult(
        availableVersions: const [],
        videoUrl: 'https://nas.test/hls/video.m3u8',
        isTranscoding: true,
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('online playback uses registered client even when status is stale offline', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final manager = MultiServerManager();
    addTearDown(() async {
      manager.dispose();
      await db.close();
    });

    final client = _PlaybackClient();
    manager.debugRegisterClientForTesting(client, online: false);

    final context = await PlaybackSourceResolver(serverManager: manager, database: db).resolve(
      PlaybackInitializationOptions(
        metadata: testMediaItem(id: 'item-1', backend: MediaBackend.plex, kind: MediaKind.movie, serverId: 'srv'),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.original,
      ),
      offlineLibraryMode: false,
    );

    expect(context.result.videoUrl, 'https://example.com/video.mp4');
    expect(context.reportingClient, same(client));
    expect(context.reportingMode, PlaybackReportingMode.online);
  });

  test('offline launch cannot fall through to a live server when the download is missing', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final manager = MultiServerManager();
    addTearDown(() async {
      manager.dispose();
      await db.close();
    });
    manager.debugRegisterClientForTesting(_PlaybackClient(), online: true);
    await expectLater(
      PlaybackSourceResolver(serverManager: manager, database: db).resolve(
        PlaybackInitializationOptions(
          metadata: testMediaItem(
            id: 'missing-download',
            backend: MediaBackend.plex,
            kind: MediaKind.movie,
            serverId: 'srv',
          ),
          selectedMediaIndex: 0,
          qualityPreset: TranscodeQualityPreset.original,
        ),
        offlineLibraryMode: true,
      ),
      throwsA(
        isA<PlaybackException>().having((error) => error.reason, 'reason', PlaybackFailureReason.noPlayableSource),
      ),
    );
  });

  test('plex direct playback adds playback session header to stream headers', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final manager = MultiServerManager();
    addTearDown(() async {
      manager.dispose();
      await db.close();
    });

    final client = _PlaybackClient();
    manager.debugRegisterClientForTesting(client, online: true);

    final context = await PlaybackSourceResolver(serverManager: manager, database: db).resolve(
      PlaybackInitializationOptions(
        metadata: testMediaItem(id: 'item-1', backend: MediaBackend.plex, kind: MediaKind.movie, serverId: 'srv'),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.original,
        sessionIdentifier: 'playback-session-id',
      ),
      offlineLibraryMode: false,
    );

    expect(context.sourceKind, PlaybackSourceKind.remoteDirect);
    expect(context.streamHeaders, containsPair('X-Test', 'token'));
    expect(context.streamHeaders, containsPair('X-Plex-Session-Identifier', 'playback-session-id'));
  });

  test('non-plex direct playback does not add plex session header', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final manager = MultiServerManager();
    addTearDown(() async {
      manager.dispose();
      await db.close();
    });

    final client = _PlaybackClient(clientBackend: MediaBackend.jellyfin);
    manager.debugRegisterClientForTesting(client, online: true);

    final context = await PlaybackSourceResolver(serverManager: manager, database: db).resolve(
      PlaybackInitializationOptions(
        metadata: testMediaItem(id: 'item-1', backend: MediaBackend.jellyfin, kind: MediaKind.movie, serverId: 'srv'),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.original,
        sessionIdentifier: 'playback-session-id',
      ),
      offlineLibraryMode: false,
    );

    expect(context.sourceKind, PlaybackSourceKind.remoteDirect);
    expect(context.streamHeaders, isNot(contains('X-Plex-Session-Identifier')));
  });

  group('plex track session', () {
    Future<Map<String, String>?> trackStreamHeaders(String videoUrl) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final manager = MultiServerManager();
      addTearDown(() async {
        manager.dispose();
        await db.close();
      });
      manager.debugRegisterClientForTesting(
        _PlaybackClient(
          result: PlaybackInitializationResult(availableVersions: const [], videoUrl: videoUrl),
        ),
        online: true,
      );

      final context = await PlaybackSourceResolver(serverManager: manager, database: db).resolve(
        PlaybackInitializationOptions(
          metadata: testMediaItem(id: 'track-1', backend: MediaBackend.plex, kind: MediaKind.track, serverId: 'srv'),
          selectedMediaIndex: 0,
          qualityPreset: TranscodeQualityPreset.original,
          sessionIdentifier: 'playback-session-id',
        ),
        offlineLibraryMode: false,
      );
      return context.streamHeaders;
    }

    test('a track that names its session in the stream URL gets no session header', () async {
      // Gapless playback sends the playing track's headers with the next
      // track's request; PMS refuses a music transcode start whose header
      // names another active session with HTTP 400.
      final headers = await trackStreamHeaders(
        'https://example.com/music/:/transcode/universal/start.mp3'
        '?session=transcode-id&X-Plex-Session-Identifier=playback-session-id',
      );

      expect(headers, {'X-Test': 'token'});
    });

    test('a track whose stream URL does not name its session keeps the session header', () async {
      final headers = await trackStreamHeaders('https://example.com/library/parts/1/file.flac');

      expect(headers, containsPair('X-Plex-Session-Identifier', 'playback-session-id'));
    });
  });

  group('downloaded copy under a capped quality preset (issue #2466)', () {
    late AppDatabase db;
    late MultiServerManager manager;
    late Directory tmpRoot;
    late PathProviderPlatform previousPathProvider;

    setUp(() async {
      resetSharedPreferencesForTest();
      SettingsService.resetForTesting();
      DownloadStorageService.resetForTesting();
      // The download lives on SD-card SAF storage, as in the report.
      SafStorageService.setOpsForTesting(FakeSafStorage());
      tmpRoot = await Directory.systemTemp.createTemp('playback_source_resolver_test_');
      previousPathProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = FakePathProvider(tmpRoot);
      db = AppDatabase.forTesting(NativeDatabase.memory());
      manager = MultiServerManager()..debugRegisterClientForTesting(_PlaybackClient(), online: true);
      await db
          .into(db.downloadedMedia)
          .insert(
            DownloadedMediaCompanion.insert(
              serverId: ServerId('srv'),
              ratingKey: 'movie-1',
              globalKey: 'srv:movie-1',
              type: 'movie',
              status: DownloadStatus.completed.index,
              videoFilePath: const Value('content://sdcard/movie-1.mkv'),
            ),
          );
    });

    tearDown(() async {
      manager.dispose();
      await db.close();
      SafStorageService.setOpsForTesting(null);
      DownloadStorageService.resetForTesting();
      SettingsService.resetForTesting();
      PathProviderPlatform.instance = previousPathProvider;
      await tmpRoot.delete(recursive: true);
    });

    Future<PlaybackContext> resolveAt720p({required bool downloadOutranksQuality}) {
      return PlaybackSourceResolver(serverManager: manager, database: db).resolve(
        PlaybackInitializationOptions(
          metadata: testMediaItem(id: 'movie-1', backend: MediaBackend.plex, kind: MediaKind.movie, serverId: 'srv'),
          selectedMediaIndex: 0,
          qualityPreset: TranscodeQualityPreset.p720_2mbps,
        ),
        offlineLibraryMode: false,
        downloadOutranksQuality: downloadOutranksQuality,
      );
    }

    test('a saved default quality plays the download while the server is reachable', () async {
      final context = await resolveAt720p(downloadOutranksQuality: true);

      expect(context.sourceKind, PlaybackSourceKind.localFile);
      expect(context.result.videoUrl, 'content://sdcard/movie-1.mkv');
      expect(context.reportingMode, PlaybackReportingMode.onlineWithOfflineFallback);
    });

    test('a quality picked for this playback streams from the server', () async {
      final context = await resolveAt720p(downloadOutranksQuality: false);

      expect(context.sourceKind, PlaybackSourceKind.remoteDirect);
      expect(context.result.videoUrl, 'https://example.com/video.mp4');
    });

    test(
      'FN TV codec requirements override downloaded copies online while offline mode keeps the local file',
      () async {
        await const FnTVPlaybackPreferences(forceH264: true).save('srv');
        manager.debugRegisterClientForTesting(_PlaybackClient(clientBackend: MediaBackend.fntv), online: true);
        final resolver = PlaybackSourceResolver(serverManager: manager, database: db);
        final options = PlaybackInitializationOptions(
          metadata: testMediaItem(id: 'movie-1', backend: MediaBackend.fntv, kind: MediaKind.movie, serverId: 'srv'),
          selectedMediaIndex: 0,
        );
        final online = await resolver.resolve(options, offlineLibraryMode: false, downloadOutranksQuality: true);
        expect(online.result.videoUrl, 'https://example.com/video.mp4');
        final offline = await resolver.resolve(options, offlineLibraryMode: true);
        expect(offline.sourceKind, PlaybackSourceKind.localFile);
        expect(offline.result.videoUrl, 'content://sdcard/movie-1.mkv');
      },
    );

    test(
      'cloud NAS mode overrides a download only for that provider and preserves explicit offline playback',
      () async {
        FnTVApiCache.initialize(db);
        manager.debugRegisterClientForTesting(_FnTVPlaybackClient(), online: true);
        await const FnTVPlaybackPreferences(nasProxyProviders: {2}).save('srv');
        final cache = FnTVApiCache.instance;
        final resolver = PlaybackSourceResolver(serverManager: manager, database: db);
        final options = PlaybackInitializationOptions(
          metadata: testMediaItem(id: 'movie-1', backend: MediaBackend.fntv, kind: MediaKind.movie, serverId: 'srv'),
          selectedMediaIndex: 0,
        );
        await cache.put(ServerId('srv'), '/fntv/streams/movie-1', {'cloud_storage_type': 2});
        final online = await resolver.resolve(options, offlineLibraryMode: false);
        expect(online.sourceKind, PlaybackSourceKind.remoteTranscode);
        await cache.put(ServerId('srv'), '/fntv/streams/movie-1', {'cloud_storage_type': 5});
        final otherProvider = await resolver.resolve(options, offlineLibraryMode: false);
        expect(otherProvider.sourceKind, PlaybackSourceKind.localFile);
        await cache.put(ServerId('srv'), '/fntv/streams/movie-1', {'cloud_storage_type': 2});
        final offline = await resolver.resolve(options, offlineLibraryMode: true);
        expect(offline.sourceKind, PlaybackSourceKind.localFile);
      },
    );

    test('offline library mode plays the downloaded version even when another one is preferred', () async {
      // The server is reachable, but offline mode has nothing to stream from:
      // the version on disk beats failing, as it does with no client at all.
      final context = await PlaybackSourceResolver(serverManager: manager, database: db).resolve(
        PlaybackInitializationOptions(
          metadata: testMediaItem(id: 'movie-1', backend: MediaBackend.plex, kind: MediaKind.movie, serverId: 'srv'),
          selectedMediaIndex: 1,
          qualityPreset: TranscodeQualityPreset.original,
        ),
        offlineLibraryMode: true,
      );

      expect(context.sourceKind, PlaybackSourceKind.localFile);
      expect(context.result.videoUrl, 'content://sdcard/movie-1.mkv');
    });
  });
}
