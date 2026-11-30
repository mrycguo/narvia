import 'dart:async';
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
import 'package:plezy/mpv/mpv.dart' show AudioTrack, SubtitleTrack;
import 'package:plezy/services/subtitle_preference.dart';
import 'package:plezy/media/media_server_client.dart';
import 'package:plezy/models/transcode_quality_preset.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';
import 'package:plezy/services/fntv/fntv_client.dart';
import 'package:plezy/services/playback_initialization_types.dart';

import 'package:plezy/services/fntv/fntv_playback_preferences.dart';
import 'package:plezy/services/settings_service.dart';
import '../../test_helpers/prefs.dart';

import 'fntv_library_service_test.dart' show connection;
import 'fntv_transport_test.dart' show envelope;

const file = {'guid': 'file', 'file_name': 'Movie.mkv', 'path': '/media/Movie.mkv'};
const video = {
  'guid': 'video',
  'media_guid': 'file',
  'index': 0,
  'duration': 90,
  'codec_name': 'hevc',
  'codec_type': 'video',
  'resolution_type': '1080p',
  'bps': 8000000,
};
const audio = [
  {
    'guid': 'audio-en',
    'media_guid': 'file',
    'index': 1,
    'codec_type': 'audio',
    'codec_name': 'aac',
    'language': 'eng',
    'is_default': 1,
  },
  {'guid': 'audio-zh', 'media_guid': 'file', 'index': 3, 'codec_type': 'audio', 'codec_name': 'aac', 'language': 'zho'},
];
const subtitles = [
  {
    'guid': 'subtitle-zh',
    'media_guid': 'file',
    'index': 7,
    'codec_type': 'subtitle',
    'codec_name': 'srt',
    'language': 'zho',
    'is_external': 1,
  },
];

void main() {
  late AppDatabase db;
  late FnTVClient client;
  final requests = <http.Request>[];
  int transcodeCode = 0;
  Completer<void>? playGate;
  Completer<void>? playStarted;
  bool failRecord = false;
  bool invalidMaster = false;
  int? cloudProvider;
  var colorRange = 'hdr10';
  var serverSubtitleGuid = 'subtitle-zh';
  var subtitleIsExternal = 1;
  setUp(() async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    await SettingsService.getInstance();
    colorRange = 'hdr10';
    serverSubtitleGuid = 'subtitle-zh';
    subtitleIsExternal = 1;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    FnTVApiCache.initialize(db);
    requests.clear();
    playGate = null;
    playStarted = null;
    transcodeCode = 0;
    failRecord = false;
    invalidMaster = false;
    cloudProvider = null;
    client = FnTVClient(
      connection: connection(),
      httpClient: MockClient((request) async {
        requests.add(request);
        final path = request.url.path;
        if (path.endsWith('/stream/list/movie')) {
          return envelope({
            'files': [file],
            'video_streams': [video],
            'audio_streams': audio,
            'subtitle_streams': [
              for (final row in subtitles) {...row, 'is_external': subtitleIsExternal},
            ],
          });
        }
        if (path.endsWith('/play/info')) {
          return envelope({
            'media_guid': 'file',
            'audio_guid': 'audio-en',
            'subtitle_guid': serverSubtitleGuid,
            'play_config': {'skip_opening': 5, 'skip_ending': 10},
            'item': {'duration': 90},
          });
        }
        if (path.endsWith('/stream')) {
          return envelope({
            'qualities': [
              {'resolution': '1080p', 'bitrate': 8000000},
              {'resolution': '720p', 'bitrate': 4000000},
              {'resolution': '720p', 'bitrate': 3000000},
            ],
            'file_stream': file,
            'video_stream': {...video, 'color_range_type': colorRange},
            'audio_streams': audio,
            'subtitle_streams': [
              for (final row in subtitles) {...row, 'is_external': subtitleIsExternal},
            ],
            'header': {
              'Cookie': cloudProvider == null ? ['CDN-secret'] : ['provider_session=grant', 'Trim-MC-token=test-token'],
            },
            if (cloudProvider != null) 'cloud_storage_info': {'cloud_storage_type': cloudProvider},
            if (cloudProvider != null)
              'direct_link_qualities': [
                {'url': 'https://cdn.test/movie.mp4', 'resolution': '720p', 'bitrate': 2000000},
              ],
          });
        }
        if (path.endsWith('/master.m3u8')) {
          if (invalidMaster) return http.Response('<html>gateway</html>', 200);
          return http.Response(
            subtitleIsExternal == 0 && serverSubtitleGuid.isNotEmpty
                ? '#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",LANGUAGE="zho",URI="text.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,SUBTITLES="s"\nvideo.m3u8\n'
                : '#EXTM3U\n#EXTINF:2,\n0.ts\n',
            200,
          );
        }
        if (path.endsWith('/play/play')) {
          playStarted?.complete();
          if (playGate != null) await playGate!.future;
          return envelope({'play_link': '/hls/session/master.m3u8'}, code: transcodeCode);
        }
        if (path.endsWith('/media/p') && jsonDecode(request.body)['req'] == 'media.transcodeStatis') {
          return envelope({
            'transcoded': true,
            'resolution': '720p',
            'bitrate': 2000000,
            'audio': {'encoder': 'aac', 'channels': 2},
            'video': {
              'encoder': 'hevc',
              'decodeMethod': 1,
              'encodeMethod': 2,
              'dynamicRange': 'sdr',
              'selectedGpu': 'Intel',
              'transcodingRate': '2.5',
              'droppedFrames': 3,
              'corruptedFrames': 0,
            },
            'transcodingReason': [1, 6],
          });
        }
        if (path.endsWith('/play/record') && failRecord) return http.Response('', 500);
        return envelope(<String, dynamic>{});
      }),
    );
  });
  tearDown(() async {
    await client.closeGracefully();
    await db.close();
  });
  MediaItem item() => MediaItem.fntv(id: 'movie', kind: MediaKind.movie, serverId: connection().scopedServerId);

  test('direct playback preserves actual stream indexes, GUID reports and credential-free cache', () async {
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0, selectedAudioStreamId: 3),
    );
    expect(result.videoUrl, 'http://nas.test/v/api/v1/media/range/file');
    expect(result.activeAudioStreamId, 3);
    expect(result.mediaInfo!.subtitleTracks.single.id, 7);
    expect(result.externalSubtitles.single.uri, 'http://nas.test/v/api/v1/subtitle/dl/subtitle-zh');
    await client.reportPlaybackProgress(
      itemId: 'movie',
      position: const Duration(milliseconds: 12500),
      duration: const Duration(seconds: 90),
      playSessionId: result.playSessionId,
      audioStreamIndex: 1,
      subtitleStreamIndex: 7,
    );
    final record = jsonDecode(requests.last.body) as Map;
    expect(record['audio_guid'], 'audio-en');
    expect(record['subtitle_guid'], 'subtitle-zh');
    expect(record['ts'], 12);
    final cached = await FnTVApiCache.instance.get(ServerId(connection().scopedServerId), '/fntv/streams/movie');
    expect(jsonEncode(cached), isNot(contains('CDN-secret')));
    final extras = await client.fetchPlaybackExtrasFromCacheOnly('movie');
    expect(extras!.markers.map((marker) => marker.startTimeOffset), [0, 80000]);
    expect(requests.any((request) => request.url.path.endsWith('/play/play')), isFalse);
  });

  test('an invalid HLS master quits its server session before failing', () async {
    invalidMaster = true;
    await expectLater(
      client.getPlaybackInitialization(
        PlaybackInitializationOptions(
          metadata: item(),
          selectedMediaIndex: 0,
          qualityPreset: TranscodeQualityPreset.p720_2mbps,
        ),
      ),
      throwsFormatException,
    );
    final quits = requests.where((r) => r.url.path.endsWith('/media/p') && jsonDecode(r.body)['req'] == 'media.quit');
    expect(quits, hasLength(1));
    expect(client.playback.sessions, isEmpty);
  });

  test('external players retain the original HLS master and native subtitle catalog', () async {
    subtitleIsExternal = 0;
    await const FnTVPlaybackPreferences(forceH264: true).save(connection().accountScope);
    final target = await client.resolveExternalPlayback(item());
    expect(target!.url, 'http://nas.test/hls/session/master.m3u8');
    expect(requests.where((r) => r.url.path.endsWith('/master.m3u8')), isEmpty);
  });

  test('semantic audio carry resolves the current file GUID before starting HLS', () async {
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.p720_2mbps,
        preferredAudioTrack: const AudioTrack(id: 'old-episode:1', language: 'chi', codec: 'aac'),
      ),
    );
    expect(result.activeAudioStreamId, 3);
    final play = requests.singleWhere((request) => request.url.path.endsWith('/play/play'));
    expect(jsonDecode(play.body)['audio_guid'], 'audio-zh');
  });

  test('an explicit current audio pick wins over carried semantics', () async {
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        selectedAudioStreamId: 1,
        preferredAudioTrack: const AudioTrack(id: 'old-episode:1', language: 'zho'),
      ),
    );
    expect(result.activeAudioStreamId, 1);
  });

  test('subtitle intent resolves languages and rejects a reused incompatible source index', () async {
    serverSubtitleGuid = '';
    var result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        preferredSubtitleTrack: const SubtitlePreference.intent(SubtitleIntent(language: 'chi', forced: false)),
      ),
    );
    expect(result.mediaInfo!.subtitleTracks.single.selected, isTrue);
    result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        preferredSubtitleTrack: const SubtitlePreference.track(SubtitleTrack(id: 'source:7', language: 'eng')),
      ),
    );
    expect(result.mediaInfo!.subtitleTracks.single.selected, isFalse);
  });

  test('subtitle off remains off even when the NAS remembers a subtitle GUID', () async {
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        preferredSubtitleTrack: const SubtitlePreference.off(),
      ),
    );
    expect(result.mediaInfo!.subtitleTracks.single.selected, isFalse);
    await client.reportPlaybackProgress(
      itemId: 'movie',
      position: Duration.zero,
      duration: const Duration(seconds: 90),
      playSessionId: result.playSessionId,
    );
    final record = requests.lastWhere((request) => request.url.path.endsWith('/play/record'));
    expect(jsonDecode(record.body)['subtitle_guid'], isNull);
  });

  test('embedded subtitles enter the HLS request and off removes them on reload', () async {
    subtitleIsExternal = 0;
    var result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.p720_2mbps,
      ),
    );
    var play = requests.lastWhere((request) => request.url.path.endsWith('/play/play'));
    expect(jsonDecode(play.body)['subtitle_guid'], 'subtitle-zh');
    expect(result.videoUrl, 'http://nas.test/hls/session/video.m3u8');
    expect(result.hlsTextSubtitles!.sourceStreamId, 7);
    expect(result.externalSubtitles, isEmpty);
    result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.p720_2mbps,
        preferredSubtitleTrack: const SubtitlePreference.off(),
      ),
    );
    play = requests.lastWhere((request) => request.url.path.endsWith('/play/play'));
    expect(jsonDecode(play.body)['subtitle_guid'], '');
    expect(result.mediaInfo!.subtitleTracks.single.selected, isFalse);
  });

  test('custom NAS rendition uses advertised parameters, preserves resume, and never transcodes downloads', () async {
    const quality = FnTVQuality(resolution: '720p', bitrate: 3000000);
    await const FnTVPlaybackPreferences(customQuality: quality).save(connection().accountScope);
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        startPosition: const Duration(seconds: 19),
      ),
    );
    final body = jsonDecode(requests.lastWhere((request) => request.url.path.endsWith('/play/play')).body);
    expect(body['resolution'], '720p');
    expect(body['bitrate'], 3000000);
    expect(body['startTimestamp'], 19);
    expect(result.isTranscoding, isTrue);
    expect(client.playback.sessions[result.playSessionId]!.customQuality, quality);
    expect(FnTVPlaybackPreferences.read('another-account').customQuality, isNull);
    requests.clear();
    final download = await client.resolveDownload(item());
    expect(download.videoUrl, contains('/media/range/'));
    expect(requests.any((request) => request.url.path.endsWith('/play/play')), isFalse);
  });

  test('missing exact bitrate keeps the advertised resolution, missing resolution uses NAS default', () async {
    for (final (saved, resolution, bitrate) in [
      (const FnTVQuality(resolution: '720p', bitrate: 6000000), '720p', 4000000),
      (const FnTVQuality(resolution: '2160p', bitrate: 20000000), '1080p', 8000000),
    ]) {
      await FnTVPlaybackPreferences(customQuality: saved).save(connection().accountScope);
      await client.getPlaybackInitialization(PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0));
      final body = jsonDecode(requests.lastWhere((request) => request.url.path.endsWith('/play/play')).body);
      expect(body['resolution'], resolution);
      expect(body['bitrate'], bitrate);
    }
  });

  test('refused custom quality stays explicit and clearing it restores original playback', () async {
    const preferences = FnTVPlaybackPreferences(customQuality: FnTVQuality(resolution: '720p', bitrate: 3000000));
    await preferences.save(connection().accountScope);
    transcodeCode = 8192;
    await expectLater(
      client.getPlaybackInitialization(PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0)),
      throwsException,
    );
    await preferences.withoutCustomQuality().save(connection().accountScope);
    final original = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0),
    );
    expect(original.isTranscoding, isFalse);
    expect(client.playback.sessions[original.playSessionId]!.customQuality, isNull);
  });

  test('transcoding maps Plezy resolution to FN labels and quits even when final report fails', () async {
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.p720_2mbps,
        startPosition: const Duration(seconds: 11),
      ),
    );
    final request = requests.singleWhere((request) => request.url.path.endsWith('/play/play'));
    final body = jsonDecode(request.body) as Map;
    expect(body['subtitle_guid'], '');
    expect(result.externalSubtitles, hasLength(1));
    expect(body['resolution'], '720p');
    expect(body['bitrate'], 2000000);
    expect(body['startTimestamp'], 11);
    expect(body['video_encoder'], 'hevc');
    expect(result.isTranscoding, isTrue);
    failRecord = true;
    await expectLater(
      client.reportPlaybackStopped(
        itemId: 'movie',
        position: const Duration(seconds: 15),
        playSessionId: result.playSessionId,
      ),
      throwsA(isA<Exception>()),
    );
    expect(jsonDecode(requests.last.body)['req'], 'media.quit');
    expect(client.playback.sessions, isEmpty);
  });

  test('NAS diagnostics use the active HLS link and a stable request ID', () async {
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.p720_2mbps,
      ),
    );
    final status = await client.playback.transcodeStatus(result.playSessionId!);
    await client.playback.transcodeStatus(result.playSessionId!);
    final diagnostics = requests
        .where((r) => r.url.path.endsWith('/media/p') && jsonDecode(r.body)['req'] == 'media.transcodeStatis')
        .toList();
    expect(diagnostics, hasLength(2));
    expect(jsonDecode(diagnostics.first.body), jsonDecode(diagnostics.last.body));
    expect(jsonDecode(diagnostics.first.body)['playLink'], '/hls/session/master.m3u8');
    expect(status!.transcoded, isTrue);
    expect(status.resolution, '720p');
    expect(status.bitrate, 2000000);
    expect(status.audioChannels, 2);
    expect(status.decodeMethod, 1);
    expect(status.encodeMethod, 2);
    expect(status.rate, '2.5');
    expect(status.droppedFrames, 3);
    expect(status.reasons, [1, 6]);
    await client.playback.discard(result.playSessionId!);
    final count = requests.length;
    expect(await client.playback.transcodeStatus(result.playSessionId!), isNull);
    expect(requests, hasLength(count));
  });

  test('direct playback does not request NAS transcode diagnostics', () async {
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0),
    );
    final count = requests.length;
    expect(await client.playback.transcodeStatus(result.playSessionId!), isNull);
    expect(requests, hasLength(count));
  });

  test('closing while HLS starts quits the late session and rejects new playback', () async {
    playGate = Completer<void>();
    playStarted = Completer<void>();
    final pending = client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.p720_2mbps,
      ),
    );
    final cancelled = expectLater(
      pending,
      throwsA(
        isA<MediaServerHttpException>().having((error) => error.type, 'type', MediaServerHttpErrorType.cancelled),
      ),
    );
    await playStarted!.future;
    final closing = client.closeGracefully();
    playGate!.complete();
    await cancelled;
    await closing;
    expect(client.playback.sessions, isEmpty);
    final quits = requests.where((r) => r.url.path.endsWith('/media/p') && jsonDecode(r.body)['req'] == 'media.quit');
    expect(quits, hasLength(1));
    final count = requests.length;
    await expectLater(
      client.getPlaybackInitialization(PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0)),
      throwsA(isA<MediaServerHttpException>()),
    );
    expect(requests, hasLength(count));
  });

  test('account codec and color overrides force NAS transcoding and preserve playback position', () async {
    await const FnTVPlaybackPreferences(forceH264: true, forceSdr: true).save(connection().accountScope);
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        startPosition: const Duration(seconds: 13),
      ),
    );
    final body = jsonDecode(requests.singleWhere((request) => request.url.path.endsWith('/play/play')).body) as Map;
    expect(result.isTranscoding, isTrue);
    expect(body['video_encoder'], 'h264');
    expect(body['forced_sdr'], 1);
    expect(body['startTimestamp'], 13);
    expect(FnTVPlaybackPreferences.read('another-nas/account').forceH264, isFalse);
    requests.clear();
    final download = await client.resolveDownload(item());
    expect(download.videoUrl, contains('/media/range/'));
    expect(requests.any((request) => request.url.path.endsWith('/play/play')), isFalse);
  });

  test(
    'SDR sources keep forced_sdr zero and explicit codec requirements never fall back to incompatible direct play',
    () async {
      colorRange = 'sdr';
      await const FnTVPlaybackPreferences(forceSdr: true).save(connection().accountScope);
      await client.getPlaybackInitialization(PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0));
      final body = jsonDecode(requests.singleWhere((request) => request.url.path.endsWith('/play/play')).body) as Map;
      expect(body['forced_sdr'], 0);
      transcodeCode = 8192;
      await expectLater(
        client.getPlaybackInitialization(PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0)),
        throwsException,
      );
    },
  );

  test('FN parameter refusal 8192 falls back to direct without an orphan HLS session', () async {
    transcodeCode = 8192;
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0, forceTranscode: true),
    );
    expect(result.isTranscoding, isFalse);
    expect(result.videoUrl, contains('/media/range/file'));
    await client.reportPlaybackStopped(
      itemId: 'movie',
      position: Duration.zero,
      duration: const Duration(seconds: 90),
      playSessionId: result.playSessionId,
    );
    expect(requests.any((request) => request.url.path.endsWith('/media/p')), isFalse);
    expect(client.playback.sessions, isEmpty);
  });

  test('a cloud ceiling below available qualities requests NAS transcoding', () async {
    cloudProvider = 2;
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.p240_320,
      ),
    );
    expect(result.isTranscoding, isTrue);
    final request = requests.singleWhere((request) => request.url.path.endsWith('/play/play'));
    expect(jsonDecode(request.body)['bitrate'], 320000);
    expect(jsonDecode(request.body)['resolution'], '240p');
  });

  test('unavailable NAS transcoding does not ignore an explicit quality ceiling', () async {
    cloudProvider = 2;
    transcodeCode = 8192;
    await expectLater(
      client.getPlaybackInitialization(
        PlaybackInitializationOptions(
          metadata: item(),
          selectedMediaIndex: 0,
          qualityPreset: TranscodeQualityPreset.p240_320,
        ),
      ),
      throwsException,
    );
  });

  test('NAS proxy preference is isolated by provider and downloads ignore it', () async {
    await const FnTVPlaybackPreferences(nasProxyProviders: {2}).save(connection().accountScope);
    cloudProvider = 2;
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        startPosition: const Duration(seconds: 14),
      ),
    );
    expect(result.isTranscoding, isTrue);
    final play = requests.lastWhere((request) => request.url.path.endsWith('/play/play'));
    expect(jsonDecode(play.body)['startTimestamp'], 14);
    final cached = await client.cache.get(ServerId(connection().scopedServerId), '/fntv/streams/movie');
    expect((cached as Map)['cloud_storage_type'], 2);
    expect(FnTVPlaybackPreferences.read('another-account').nasProxyProviders, isEmpty);
    cloudProvider = 5;
    final otherProvider = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0),
    );
    expect(otherProvider.isTranscoding, isFalse);
    cloudProvider = 2;
    final download = await client.resolveDownload(item());
    expect(download.videoUrl, 'https://cdn.test/movie.mp4');
  });

  test('NAS proxy refusal stays explicit and direct playback can be restored', () async {
    cloudProvider = 2;
    await const FnTVPlaybackPreferences(nasProxyProviders: {2}).save(connection().accountScope);
    transcodeCode = 8192;
    await expectLater(
      client.getPlaybackInitialization(PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0)),
      throwsException,
    );
    expect(FnTVPlaybackPreferences.read(connection().accountScope).useNasProxy(2), isTrue);
    await const FnTVPlaybackPreferences().save(connection().accountScope);
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0),
    );
    expect(result.isTranscoding, isFalse);
    expect(result.videoUrl, 'https://cdn.test/movie.mp4');
  });

  test('cloud quality uses its direct CDN source and session-scoped provider credentials', () async {
    cloudProvider = 2;
    final result = await client.getPlaybackInitialization(
      PlaybackInitializationOptions(
        metadata: item(),
        selectedMediaIndex: 0,
        qualityPreset: TranscodeQualityPreset.p720_2mbps,
      ),
    );
    expect(result.videoUrl, 'https://cdn.test/movie.mp4');
    expect(result.isTranscoding, isFalse);
    expect(requests.any((request) => request.url.path.endsWith('/play/play')), isFalse);
    expect(client.streamHeadersFor(result.videoUrl!), {'cookie': 'provider_session=grant'});
    expect(client.streamHeadersFor('https://cdn.test/another.mp4'), isEmpty);
    await client.reportPlaybackStopped(
      itemId: 'movie',
      position: Duration.zero,
      duration: const Duration(seconds: 90),
      playSessionId: result.playSessionId,
    );
    expect(client.streamHeadersFor(result.videoUrl!), isEmpty);
  });

  test('Quark downloads use the NAS proxy with nested provider headers and retain NAS authentication', () async {
    cloudProvider = 4;
    final result = await client.playback.initialize(
      PlaybackInitializationOptions(metadata: item(), selectedMediaIndex: 0),
      useRangeBridge: false,
    );
    final uri = Uri.parse(result.videoUrl!);
    expect(uri.host, 'nas.test');
    expect(uri.queryParameters['direct_link_quality_index'], '0');
    final headers = client.streamHeadersFor(result.videoUrl!);
    expect(headers['Authorization'], 'test-token');
    expect(headers['Cookie'], contains('Trim-MC-token=test-token'));
    expect(jsonDecode(headers['X-Wp-Header']!)['cookie'], ['provider_session=grant']);
  });

  test('resource headers never give NAS credentials to CDN or lookalike hosts', () {
    expect(client.streamHeaders, isEmpty);
    expect(client.streamHeadersFor('http://nas.test/v/api/v1/media/range/file')['Authorization'], 'test-token');
    for (final url in [
      'https://cdn.test/file',
      'http://nas.test.evil/file',
      'http://nas.test:8005/file',
      'https://nas.test/file',
    ]) {
      expect(client.streamHeadersFor(url), isEmpty);
    }
  });

  test('unwatch and unfavorite send signed DELETE bodies', () async {
    await client.markUnwatched(item());
    await client.setFavorite(item(), false);
    expect(requests.map((request) => request.method), ['DELETE', 'DELETE']);
    for (final request in requests) {
      expect(jsonDecode(request.body), {'item_guid': 'movie'});
      expect(request.headers['authx'], isNotEmpty);
      expect(request.url.query, isEmpty);
    }
  });
}
