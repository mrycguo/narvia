import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/connection/connection.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/models/transcode_quality_preset.dart';
import 'package:plezy/mpv/mpv.dart' show AudioTrack;
import 'package:plezy/services/fntv/fntv_api_cache.dart';
import 'package:plezy/services/fntv/fntv_client.dart';
import 'package:plezy/services/fntv/fntv_playback_preferences.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/multi_server_manager.dart';
import 'package:plezy/services/playback_source_resolver.dart';

import '../../test_helpers/prefs.dart';
import 'fntv_playback_test.dart' as fixture;

/// Real loopback HTTP origins with synthetic data and credentials.
/// These are controlled protocol tests, never real-provider account evidence.
class _Origins {
  _Origins(this.nas, this.cdn);
  final HttpServer nas;
  final HttpServer cdn;
  final bytes = List.generate(4096, (index) => index % 251);
  final plays = <Map<String, dynamic>>[];
  final cdnRequests = <Uri>[];
  int provider = 2;
  int expiry = 0;
  bool rejectCdn = false;
  bool rejectPlay = false;
  String get base => 'http://127.0.0.1:${nas.port}';
  String get cdnBase => 'http://127.0.0.1:${cdn.port}';

  static Future<_Origins> start() async {
    final origins = _Origins(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    origins.nas.listen((request) => unawaited(origins._nas(request)));
    origins.cdn.listen((request) => unawaited(origins._cdn(request)));
    return origins;
  }

  Future<void> _cdn(HttpRequest request) async {
    cdnRequests.add(request.uri);
    final headers = <String, String>{};
    request.headers.forEach((key, values) => headers[key] = values.join('; '));
    expect(jsonEncode(headers), isNot(contains('fake-nas-secret')));
    expect(request.headers.value('authx'), isNull);
    expect(request.headers.value('authorization'), isNull);
    expect(request.headers.value('cookie'), 'provider_session=grant');
    if (rejectCdn) {
      request.response.statusCode = 403;
      await request.response.close();
      return;
    }
    await _range(request);
  }

  Future<void> _range(HttpRequest request) async {
    final range = request.headers.value('range');
    if (range == null) {
      request.response.contentLength = bytes.length;
      request.response.add(bytes);
    } else {
      final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
      final start = int.parse(match.group(1)!);
      final end = int.parse(match.group(2)!);
      request.response.statusCode = 206;
      request.response.contentLength = end - start + 1;
      request.response.headers.set('content-range', 'bytes $start-$end/${bytes.length}');
      request.response.add(bytes.sublist(start, end + 1));
    }
    await request.response.close();
  }

  Future<void> _nas(HttpRequest request) async {
    expect(request.headers.value('authorization'), 'fake-nas-secret');
    final path = request.uri.path;
    if (path == '/v/api/v1/media/range/file') {
      await _range(request);
      return;
    }
    if (path.startsWith('/v/api/v1/subtitle/dl/')) {
      request.response.write('WEBVTT\n\n00:00.000 --> 00:02.000\n中文\n');
      await request.response.close();
      return;
    }
    if (path.endsWith('.m3u8')) {
      request.response.write(
        path.endsWith('master.m3u8')
            ? '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nvideo.m3u8\n'
            : '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\nsegment.ts\n#EXT-X-ENDLIST\n',
      );
      await request.response.close();
      return;
    }
    if (path.endsWith('/segment.ts')) {
      request.response.add(bytes);
      await request.response.close();
      return;
    }
    expect(request.headers.value('authx'), isNotEmpty);
    final body = request.method == 'POST'
        ? jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>
        : <String, dynamic>{};
    Object payload = <String, dynamic>{};
    var code = 0;
    if (path.endsWith('/stream/list/movie')) {
      payload = {
        'files': [fixture.file],
        'video_streams': [fixture.video],
        'audio_streams': fixture.audio,
        'subtitle_streams': fixture.subtitles,
      };
    } else if (path.endsWith('/play/info')) {
      payload = {
        'live_channels': [
          {'guid': 'live-line', 'path': '$base/hls/live/video.m3u8', 'can_play': 1},
        ],
        'media_guid': 'file',
        'audio_guid': 'audio-en',
        'subtitle_guid': '',
        'item': {'duration': 90},
      };
    } else if (path.endsWith('/stream')) {
      payload = {
        'file_stream': fixture.file,
        'video_stream': fixture.video,
        'audio_streams': fixture.audio,
        'subtitle_streams': fixture.subtitles,
        'cloud_storage_info': {'cloud_storage_type': provider},
        'header': {
          'Cookie': ['provider_session=grant', 'Trim-MC-token=fake-nas-secret'],
          'Authorization': 'fake-nas-secret',
        },
        'qualities': [
          {'resolution': '720p', 'bitrate': 2000000},
        ],
        'direct_link_qualities': [
          {'url': '$cdnBase/1080.mkv?signed=fixture', 'resolution': '1080p', 'bitrate': 8000000, 'expired_at': expiry},
          {'url': '$cdnBase/720.mkv?signed=fixture', 'resolution': '720p', 'bitrate': 2000000, 'expired_at': expiry},
        ],
      };
    } else if (path.endsWith('/play/play')) {
      plays.add(body);
      code = rejectPlay ? 9001 : 0;
      payload = {'play_link': '/hls/session/master.m3u8'};
    }
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode({'code': code, 'data': payload}));
    await request.response.close();
  }

  Future<void> close() async {
    await nas.close(force: true);
    await cdn.close(force: true);
  }
}

void main() {
  late _Origins origins;
  late FnTVClient client;
  late AppDatabase database;
  HttpOverrides? previousOverrides;

  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
    previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    origins = await _Origins.start();
    database = AppDatabase.forTesting(NativeDatabase.memory());
    FnTVApiCache.initialize(database);
    client = FnTVClient(
      connection: FnTVConnection(
        id: 'fixture/viewer',
        baseUrl: origins.base,
        serverMachineId: 'fixture',
        serverName: 'Fixture',
        userId: 'viewer',
        userName: 'Viewer',
        accessToken: 'fake-nas-secret',
        deviceId: 'fixture-device',
        createdAt: DateTime.utc(2026),
      ),
    );
  });

  tearDown(() async {
    await client.closeGracefully();
    await origins.close();
    await database.close();
    HttpOverrides.global = previousOverrides;
  });

  PlaybackInitializationOptions options({
    TranscodeQualityPreset preset = TranscodeQualityPreset.original,
    AudioTrack? audio,
  }) => PlaybackInitializationOptions(
    metadata: MediaItem.fntv(id: 'movie', kind: MediaKind.movie, serverId: client.scopedServerId),
    selectedMediaIndex: 0,
    qualityPreset: preset,
    preferredAudioTrack: audio,
  );

  test('provider routes deliver exact HTTP Range bytes and isolate NAS credentials at the CDN', () async {
    for (final provider in [1, 2, 3, 4, 5, 9001, 444]) {
      origins.provider = provider;
      final raw = await client.getPlaybackInitialization(options());
      final result = await client.protectNativePlayback(raw);
      expect(client.resourceHeadersFor(result.videoUrl!), isEmpty);
      expect(result.mediaInfo!.videoUrl, result.videoUrl);
      final track = result.mediaInfo!.subtitleTracks.single;
      final sidecar = result.subtitleSidecars.single;
      expect(track.id, raw.mediaInfo!.subtitleTracks.single.id);
      expect(track.key, sidecar.track.uri);
      expect(sidecar.sourceStreamId, track.id);
      expect(client.streamHeadersFor(track.key!), isEmpty);
      expect(await http.read(Uri.parse(track.key!)), contains('中文'));
      expect(result.playSessionId, raw.playSessionId);
      expect(result.selectedMediaSourceId, raw.selectedMediaSourceId);
      final response = await http.get(
        Uri.parse(result.videoUrl!),
        headers: {...client.resourceHeadersFor(result.videoUrl!), 'Range': 'bytes=101-333'},
      );
      expect(response.statusCode, 206, reason: 'provider $provider');
      expect(response.bodyBytes, origins.bytes.sublist(101, 334));
      expect(response.headers['content-range'], 'bytes 101-333/4096');
      await client.playback.discard(result.playSessionId!);
    }
    expect(origins.cdnRequests, isNotEmpty);
  });

  test('native HLS children are protected and stopping invalidates every playable URL', () async {
    await const FnTVPlaybackPreferences(nasProxyProviders: {2}).save(client.connection.accountScope);
    final raw = await client.getPlaybackInitialization(options());
    final original = client.playback.sessions[raw.playSessionId]!.resourceUrl;
    final result = await client.protectNativePlayback(raw);
    expect(client.streamHeadersFor(result.videoUrl!), isEmpty);
    expect(client.playback.sessions[raw.playSessionId]!.resourceUrl, original);
    final manifest = await http.read(Uri.parse(result.videoUrl!));
    final variant = manifest.split('\n').firstWhere((line) => line.startsWith('http'));
    final media = manifest.contains('#EXT-X-STREAM-INF') ? await http.read(Uri.parse(variant)) : manifest;
    final segment = media.split('\n').firstWhere((line) => line.startsWith('http'));
    expect(Uri.parse(segment).host, '127.0.0.1');
    expect(Uri.parse(segment).port, Uri.parse(result.videoUrl!).port);
    expect(await http.readBytes(Uri.parse(segment)), origins.bytes);
    await client.playback.discard(result.playSessionId!);
    await expectLater(http.get(Uri.parse(segment)), throwsException);
  });

  test('client shutdown closes IPTV native resources as well as VOD resources', () async {
    final session = (await client.liveTv.startPlayback('channel'))!;
    final url = (await session.streamUrlAt())!;
    expect(await session.streamUrlAt(), url);
    expect(client.streamHeadersFor(url), isEmpty);
    final manifest = await http.read(Uri.parse(url));
    expect(manifest, startsWith('#EXTM3U'));
    final segment = manifest.split('\n').firstWhere((line) => line.startsWith('http'));
    expect(await http.readBytes(Uri.parse(segment)), origins.bytes);
    await client.closeGracefully();
    expect(await session.streamUrlAt(), isNull);
    await expectLater(http.get(Uri.parse(segment)), throwsException);
    await expectLater(client.liveTv.startPlayback('channel'), throwsException);
  });

  test('the shared native playback resolver hands off only protected URLs and empty headers', () async {
    final manager = MultiServerManager();
    addTearDown(manager.dispose);
    manager.debugRegisterClientForTesting(client, online: true);
    final context = await PlaybackSourceResolver(
      serverManager: manager,
      database: database,
    ).resolve(options(), offlineLibraryMode: false);
    expect(context.streamHeaders, isEmpty);
    expect(context.result.videoUrl, isNot(contains('signed=fixture')));
    expect(Uri.parse(context.result.videoUrl!).host, '127.0.0.1');
    expect(await http.readBytes(Uri.parse(context.result.videoUrl!)), origins.bytes);
    expect(context.reportingClient, same(client));
    expect(client.playback.sessions[context.result.playSessionId]!.resourceUrl, contains('signed=fixture'));
  });

  test('quality and expiry use advertised indices, and explicit NAS mode recovers from CDN denial', () async {
    final selected = await client.getPlaybackInitialization(options(preset: TranscodeQualityPreset.p720_2mbps));
    expect(Uri.parse(selected.videoUrl!).path, '/720.mkv');
    await client.playback.discard(selected.playSessionId!);
    origins.expiry = 1;
    final expired = await client.getPlaybackInitialization(options());
    expect(Uri.parse(expired.videoUrl!).port, origins.nas.port);
    expect(Uri.parse(expired.videoUrl!).path, '/v/api/v1/media/range/file');
    await client.playback.discard(expired.playSessionId!);
    origins.expiry = 0;
    origins.rejectCdn = true;
    final denied = await client.getPlaybackInitialization(options());
    expect(
      (await http.get(Uri.parse(denied.videoUrl!), headers: client.resourceHeadersFor(denied.videoUrl!))).statusCode,
      403,
    );
    await client.playback.discard(denied.playSessionId!);
    await const FnTVPlaybackPreferences(nasProxyProviders: {2}).save(client.connection.accountScope);
    final recovered = await client.getPlaybackInitialization(options(preset: TranscodeQualityPreset.p720_2mbps));
    final manifest = await http.get(
      Uri.parse(recovered.videoUrl!),
      headers: client.resourceHeadersFor(recovered.videoUrl!),
    );
    expect(manifest.statusCode, 200);
    expect(manifest.body, startsWith('#EXTM3U'));
    expect(FnTVPlaybackPreferences.read(client.connection.accountScope).useNasProxy(2), isTrue);
    expect(origins.plays.last['resolution'], '720p');
    expect(origins.plays.last['bitrate'], 2000000);
  });

  test('HLS audio switching reaches the NAS and failed replacement keeps the working session', () async {
    await const FnTVPlaybackPreferences(nasProxyProviders: {2}).save(client.connection.accountScope);
    final first = await client.getPlaybackInitialization(options());
    expect(origins.plays.last['audio_guid'], 'audio-en');
    final second = await client.getPlaybackInitialization(
      options(
        audio: const AudioTrack(id: 'previous:1', language: 'zho'),
      ),
    );
    expect(origins.plays.last['audio_guid'], 'audio-zh');
    expect(client.playback.sessions, hasLength(2));
    await client.playback.discard(first.playSessionId!);
    final segmentUrl = Uri.parse(second.videoUrl!).resolve('segment.ts').toString();
    expect(
      (await http.get(Uri.parse(segmentUrl), headers: client.resourceHeadersFor(segmentUrl))).bodyBytes,
      origins.bytes,
    );
    origins.rejectPlay = true;
    await expectLater(client.getPlaybackInitialization(options()), throwsException);
    expect(client.playback.sessions.keys, [second.playSessionId]);
  });
}
