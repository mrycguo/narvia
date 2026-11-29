import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

import '../../connection/connection.dart';
import '../../exceptions/media_server_exceptions.dart';
import '../../media/ids.dart';
import '../../media/media_source_info.dart';
import '../../media/media_version.dart';
import '../../mpv/mpv.dart' show SubtitleTrack;
import '../../utils/app_logger.dart';
import '../../utils/log_redaction_manager.dart';
import '../playback_initialization_types.dart';
import '../subtitle_preference.dart';
import 'fntv_api_cache.dart';
import 'fntv_playback_preferences.dart';
import 'fntv_media_info_mapper.dart';
import 'fntv_transport.dart';
import 'fntv_source_route.dart';
import 'fntv_range_bridge.dart';

class FnTVPlaybackSession {
  FnTVPlaybackSession({
    required this.id,
    required this.itemId,
    required this.mediaGuid,
    required this.videoGuid,
    required this.audioGuid,
    required this.subtitleGuid,
    required this.stream,
    required this.recordLink,
    required this.resolution,
    required this.bitrate,
    required this.duration,
    this.playLink,
    required this.resourceUrl,
    this.resourceHeaders = const {},
    this.bridge,
    this.directLinkAudioIndex = -1,
  });
  final String id;
  final String itemId;
  final String mediaGuid;
  final String videoGuid;
  String audioGuid;
  String subtitleGuid;
  final Map<String, dynamic> stream;
  final String recordLink;
  final String resolution;
  final int bitrate;
  final int duration;
  final String? playLink;
  final String resourceUrl;
  final Map<String, String> resourceHeaders;
  final FnTVRangeBridge? bridge;
  final int directLinkAudioIndex;
  bool stopped = false;
}

class FnTVSkipConfig {
  const FnTVSkipConfig({required this.guid, required this.openingSeconds, required this.endingSeconds});
  final String guid;
  final int openingSeconds;
  final int endingSeconds;
}

class FnTVPlaybackService {
  FnTVPlaybackService({required this.connection, required this.transport, required this.cache});
  final FnTVConnection connection;
  final FnTVTransport transport;
  final FnTVApiCache cache;
  final Map<String, FnTVPlaybackSession> sessions = {};

  String absolute(String path) =>
      '${connection.baseUrl.replaceFirst(RegExp(r"/+$"), "")}/${path.replaceFirst(RegExp(r"^/+"), "")}';
  static Map<String, dynamic> object(Object? value) {
    if (value is Map<String, dynamic>) return value;
    throw const FormatException('FN TV playback returned invalid data');
  }

  Future<List<MediaVersion>> versions(String itemId) async {
    final data = object(await transport.get('/v/api/v1/stream/list/${Uri.encodeComponent(itemId)}'));
    await cache.put(ServerId(connection.scopedServerId), '/fntv/stream-list/$itemId', data);
    return FnTVMediaInfoMapper.versions(data);
  }

  Future<PlaybackInitializationResult> initialize(
    PlaybackInitializationOptions options, {
    bool useRangeBridge = true,
    bool honorPlaybackPreferences = true,
  }) async {
    final available = await versions(options.metadata.id);
    final selected =
        options.selectedMediaSourceId ??
        (options.selectedMediaIndex > 0 && options.selectedMediaIndex < available.length
            ? available[options.selectedMediaIndex].id
            : null);
    final playInfo = object(
      await transport.post('/v/api/v1/play/info', body: {'item_guid': options.metadata.id, 'media_guid': ?selected}),
    );
    final mediaGuid = FnTVMediaInfoMapper.string(playInfo['media_guid']);
    if (mediaGuid.isEmpty) throw const FormatException('FN TV did not resolve a media file');
    final stream = object(
      await transport.post(
        '/v/api/v1/stream',
        body: {
          'media_guid': mediaGuid,
          'ip': md5.convert(utf8.encode(connection.accessToken)).toString(),
          'level': 1,
          'header': {
            'User-Agent': ['Mozilla/5.0'],
          },
        },
      ),
    );
    final item = playInfo['item'] is Map<String, dynamic>
        ? playInfo['item'] as Map<String, dynamic>
        : <String, dynamic>{};
    final video = stream['video_stream'] is Map<String, dynamic>
        ? object(stream['video_stream'])
        : <String, dynamic>{'guid': playInfo['video_guid'], 'duration': item['duration']};
    final file = stream['file_stream'] is Map<String, dynamic>
        ? object(stream['file_stream'])
        : <String, dynamic>{'guid': mediaGuid};
    stream['file_stream'] = file;
    stream['video_stream'] = video;
    final audio = FnTVMediaInfoMapper.rows(stream['audio_streams']);
    final subtitles = FnTVMediaInfoMapper.rows(stream['subtitle_streams']);
    var audioGuid = FnTVMediaInfoMapper.string(playInfo['audio_guid']);
    if (options.selectedAudioStreamId case final index?) {
      audioGuid = FnTVMediaInfoMapper.string(audio.where((row) => row['index'] == index).firstOrNull?['guid']);
    }
    if (!audio.any((row) => row['guid'] == audioGuid)) {
      audioGuid = FnTVMediaInfoMapper.string(
        (audio.where((row) => row['is_default'] == 1).firstOrNull ?? audio.firstOrNull)?['guid'],
      );
    }
    var subtitleGuid = FnTVMediaInfoMapper.string(playInfo['subtitle_guid']);
    if (options.preferredSubtitleTrack is SubtitleOffPreference) subtitleGuid = '';
    final cloudQualities = FnTVMediaInfoMapper.rows(stream['direct_link_qualities']);
    final hasCloudQuality = stream['cloud_storage_info'] is Map && cloudQualities.isNotEmpty;
    final preferences = honorPlaybackPreferences
        ? FnTVPlaybackPreferences.read(connection.accountScope)
        : const FnTVPlaybackPreferences();
    final transcode =
        options.forceTranscode ||
        preferences.forceH264 ||
        preferences.forceSdr ||
        (!hasCloudQuality && !options.qualityPreset.isOriginal);
    final route = FnTVSourceRoute.resolve(
      baseUrl: connection.baseUrl,
      mediaGuid: mediaGuid,
      stream: stream,
      preset: options.qualityPreset,
      audioIndex: options.selectedAudioStreamId ?? FnTVMediaInfoMapper.number(playInfo['direct_link_audio_index']),
    );
    final sourceResolution = FnTVMediaInfoMapper.string(video['resolution_type']);
    final resolution = options.qualityPreset.resolutionHeight == null
        ? sourceResolution
        : '${options.qualityPreset.resolutionHeight}p';
    final bitrate = options.qualityPreset.videoBitrateKbps == null
        ? FnTVMediaInfoMapper.number(video['bps'])
        : options.qualityPreset.videoBitrateKbps! * 1000;
    String? playLink;
    var url = route.url;
    if (transcode) {
      final codec = FnTVMediaInfoMapper.string(video['codec_name']).toLowerCase();
      final encoder =
          options.forceTranscode ||
              preferences.forceH264 ||
              FnTVMediaInfoMapper.string(video['profile']).toLowerCase() == 'rext'
          ? 'h264'
          : const {'hevc', 'av1', 'vp8', 'vp9'}.contains(codec)
          ? 'hevc'
          : 'h264';
      try {
        final result = object(
          await transport.post(
            '/v/api/v1/play/play',
            body: {
              'media_guid': mediaGuid,
              'video_guid': video['guid'],
              'video_encoder': encoder,
              'resolution': resolution,
              'bitrate': bitrate,
              'startTimestamp': options.startPosition?.inSeconds ?? 0,
              'audio_encoder': 'aac',
              'audio_guid': audioGuid,
              'subtitle_guid': '',
              'channels': 2,
              'forced_sdr':
                  preferences.forceSdr && FnTVMediaInfoMapper.string(video['color_range_type']).toLowerCase() != 'sdr'
                  ? 1
                  : 0,
            },
          ),
        );
        playLink = FnTVMediaInfoMapper.string(result['play_link']);
        if (playLink.isEmpty) throw const FormatException('FN TV returned an empty transcode link');
        url = Uri.tryParse(playLink)?.hasScheme == true ? playLink : absolute(playLink);
      } on FnTVApiException catch (error) {
        if (error.code != 8192 || preferences.forceH264 || preferences.forceSdr) rethrow;
      }
    }
    FnTVRangeBridge? bridge;
    var routeHeaders = route.headers;
    if (playLink == null && route.quarkRange) {
      if (useRangeBridge) {
        bridge = FnTVRangeBridge();
        url = await bridge.open(Uri.parse(route.url), route.headers);
      } else {
        url = Uri.parse(
          absolute('/v/api/v1/media/range/${Uri.encodeComponent(mediaGuid)}'),
        ).replace(queryParameters: {'direct_link_quality_index': '${route.qualityIndex}'}).toString();
        routeHeaders = FnTVSourceRoute.nasProxyHeaders(
          stream['header'] is Map ? Map<String, dynamic>.from(stream['header'] as Map) : const {},
        );
      }
    }
    LogRedactionManager.registerCustomValue(route.url);
    for (final entry in route.headers.entries) {
      if (entry.key.toLowerCase() == 'cookie') LogRedactionManager.registerCustomValue(entry.value);
    }
    final id = const Uuid().v4();
    final index = available.indexWhere((version) => version.id == mediaGuid);
    final session = FnTVPlaybackSession(
      id: id,
      itemId: options.metadata.id,
      mediaGuid: mediaGuid,
      videoGuid: FnTVMediaInfoMapper.string(video['guid']),
      audioGuid: audioGuid,
      subtitleGuid: subtitleGuid,
      stream: stream,
      playLink: playLink,
      resourceUrl: url,
      resourceHeaders: bridge != null || playLink != null ? const {} : routeHeaders,
      bridge: bridge,
      directLinkAudioIndex: route.audioIndex ?? -1,
      recordLink: playLink ?? const Uuid().v4(),
      resolution: playLink == null ? route.resolution ?? sourceResolution : resolution,
      bitrate: playLink == null ? route.bitrate ?? FnTVMediaInfoMapper.number(video['bps']) : bitrate,
      duration: FnTVMediaInfoMapper.number(video['duration']),
    );
    sessions[id] = session;
    try {
      await cache.put(ServerId(connection.scopedServerId), '/fntv/streams/${options.metadata.id}', {
        'file_stream': file,
        'video_stream': video,
        'audio_streams': audio,
        'subtitle_streams': subtitles,
      });
      await _cacheExtras(options.metadata.id, playInfo);
    } catch (error) {
      appLogger.w('FN TV playback metadata cache unavailable', error: error.runtimeType);
    }
    final info = FnTVMediaInfoMapper.source(
      stream,
      videoUrl: url,
      baseUrl: connection.baseUrl,
      audioGuid: audioGuid,
      subtitleGuid: subtitleGuid,
      mediaIndex: index < 0 ? 0 : index,
    );
    return PlaybackInitializationResult(
      availableVersions: available,
      videoUrl: url,
      mediaInfo: info,
      playSessionId: id,
      playMethod: playLink == null ? 'DirectPlay' : 'Transcode',
      isTranscoding: playLink != null,
      selectedMediaIndex: index < 0 ? 0 : index,
      selectedMediaSourceId: mediaGuid,
      activeAudioStreamId: info.audioTracks.where((track) => track.selected).firstOrNull?.id,
      subtitleSidecars: [
        for (final track in info.subtitleTracks)
          if (track.external && track.key != null)
            PlaybackSubtitleSidecar(
              sourceStreamId: track.id,
              track: SubtitleTrack.uri(
                track.key!,
                title: track.title,
                language: track.language,
                codec: track.codec,
                isForced: track.forced,
              ),
            ),
      ],
    );
  }

  Future<void> report({
    required String itemId,
    required Duration position,
    Duration? duration,
    String? sessionId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    bool stopped = false,
  }) async {
    final session = sessionId == null
        ? sessions.values.where((value) => value.itemId == itemId && !value.stopped).lastOrNull
        : sessions[sessionId];
    if (session == null || session.stopped) return;
    if (audioStreamIndex != null) {
      final row = FnTVMediaInfoMapper.rows(
        session.stream['audio_streams'],
      ).where((row) => row['index'] == audioStreamIndex).firstOrNull;
      if (row != null) session.audioGuid = FnTVMediaInfoMapper.string(row['guid']);
    }
    if (subtitleStreamIndex != null) {
      final row = FnTVMediaInfoMapper.rows(
        session.stream['subtitle_streams'],
      ).where((row) => row['index'] == subtitleStreamIndex).firstOrNull;
      session.subtitleGuid = row == null ? '' : FnTVMediaInfoMapper.string(row['guid']);
    }
    try {
      await transport.post(
        '/v/api/v1/play/record',
        body: {
          'item_guid': session.itemId,
          'media_guid': session.mediaGuid,
          'video_guid': session.videoGuid,
          'audio_guid': session.audioGuid,
          'subtitle_guid': session.subtitleGuid.isEmpty ? null : session.subtitleGuid,
          'resolution': session.resolution,
          'bitrate': session.bitrate,
          'ts': position.inSeconds,
          'duration': duration?.inSeconds ?? session.duration,
          'play_link': session.recordLink,
          'device_id': connection.deviceId,
          'direct_link_audio_index': session.directLinkAudioIndex,
          'lan': 'zh-CN',
          'device_name': 'Narvia',
        },
      );
    } finally {
      if (stopped) await discard(session.id);
    }
  }

  Future<void> discard(String id) async {
    final session = sessions[id];
    if (session == null || session.stopped) return;
    session.stopped = true;
    try {
      if (session.playLink != null) {
        await transport.post(
          '/v/api/v1/media/p',
          body: {'req': 'media.quit', 'reqid': const Uuid().v4(), 'playLink': session.playLink},
        );
      }
    } finally {
      try {
        await session.bridge?.close();
      } finally {
        sessions.remove(id);
      }
    }
  }

  Map<String, String> resourceHeadersFor(String url) {
    return sessions.values
            .where((session) => !session.stopped && session.resourceUrl == url)
            .lastOrNull
            ?.resourceHeaders ??
        const {};
  }

  Future<MediaSourceInfo?> cachedSource(String itemId, {int mediaIndex = 0}) async {
    final data = await cache.get(ServerId(connection.scopedServerId), '/fntv/streams/$itemId');
    if (data == null) return null;
    final file = object(data['file_stream']);
    return FnTVMediaInfoMapper.source(
      data,
      baseUrl: connection.baseUrl,
      mediaIndex: mediaIndex,
      videoUrl: absolute('/v/api/v1/media/range/${Uri.encodeComponent(FnTVMediaInfoMapper.string(file['guid']))}'),
    );
  }

  Future<FnTVSkipConfig?> skipConfig(String itemId) async {
    final info = object(await transport.post('/v/api/v1/play/info', body: {'item_guid': itemId}));
    await _cacheExtras(itemId, info);
    final config = info['play_config'] is Map<String, dynamic>
        ? object(info['play_config'])
        : const <String, dynamic>{};
    // FN TV stores episode skip settings on the returned parent/config GUID.
    // Saving against the episode GUID loses the settings on the next episode.
    final guid = FnTVMediaInfoMapper.string(config['guid']).trim();
    final parentGuid = FnTVMediaInfoMapper.string(info['parent_guid']).trim();
    final target = guid.isNotEmpty ? guid : parentGuid;
    if (target.isEmpty) return null;
    return FnTVSkipConfig(
      guid: target,
      openingSeconds: FnTVMediaInfoMapper.number(config['skip_opening']).clamp(0, 600),
      endingSeconds: FnTVMediaInfoMapper.number(config['skip_ending']).clamp(0, 600),
    );
  }

  Future<void> saveSkipConfig(String itemId, FnTVSkipConfig config) async {
    if (config.guid.trim().isEmpty ||
        config.openingSeconds < 0 ||
        config.openingSeconds > 600 ||
        config.endingSeconds < 0 ||
        config.endingSeconds > 600) {
      throw ArgumentError('Invalid FN TV skip configuration');
    }
    await transport.post(
      '/v/api/v1/play/setConfigByItem',
      body: {'guid': config.guid, 'skip_opening': config.openingSeconds, 'skip_ending': config.endingSeconds},
    );
    final scope = ServerId(connection.scopedServerId);
    final previous = await cache.get(scope, '/fntv/skip/$itemId') ?? const <String, dynamic>{};
    await cache.put(scope, '/fntv/skip/$itemId', {
      ...previous,
      'guid': config.guid,
      'opening': config.openingSeconds,
      'ending': config.endingSeconds,
    });
  }

  Future<PlaybackExtras> extras(String id, {bool cacheOnly = false}) async {
    final scope = ServerId(connection.scopedServerId);
    if (!cacheOnly) {
      final info = object(await transport.post('/v/api/v1/play/info', body: {'item_guid': id}));
      await _cacheExtras(id, info);
    }
    final data = await cache.get(scope, '/fntv/skip/$id');
    if (data == null) return PlaybackExtras(chapters: const [], markers: const []);
    return extrasFromData(data);
  }

  static PlaybackExtras extrasFromData(Map<String, dynamic> data) {
    final opening = FnTVMediaInfoMapper.number(data['opening']) * 1000;
    final ending = FnTVMediaInfoMapper.number(data['ending']) * 1000;
    final duration = FnTVMediaInfoMapper.number(data['duration']) * 1000;
    return PlaybackExtras(
      chapters: const [],
      markers: [
        if (opening > 0) MediaMarker(id: 1, type: 'intro', startTimeOffset: 0, endTimeOffset: opening),
        if (ending > 0 && duration > ending)
          MediaMarker(id: 2, type: 'credits', startTimeOffset: duration - ending, endTimeOffset: duration),
      ],
    );
  }

  Future<void> _cacheExtras(String id, Map<String, dynamic> playInfo) async {
    final config = playInfo['play_config'] as Map<String, dynamic>? ?? const {};
    final item = playInfo['item'] as Map<String, dynamic>? ?? const {};
    await cache.put(ServerId(connection.scopedServerId), '/fntv/skip/$id', {
      'guid': config['guid'] ?? playInfo['parent_guid'],
      'opening': config['skip_opening'],
      'ending': config['skip_ending'],
      'duration': item['duration'],
    });
  }

  Future<void> close() async {
    Object? failure;
    for (final id in sessions.keys.toList()) {
      try {
        await discard(id);
      } catch (error) {
        failure ??= error;
      }
    }
    if (failure != null) throw failure;
  }
}
