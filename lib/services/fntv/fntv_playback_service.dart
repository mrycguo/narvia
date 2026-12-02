import 'dart:async';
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
import '../hls_text_subtitles.dart';
import '../subtitle_preference.dart';
import '../track_selection_service.dart';
import 'fntv_api_cache.dart';
import 'fntv_playback_preferences.dart';
import 'fntv_media_info_mapper.dart';
import 'fntv_transport.dart';
import 'fntv_source_route.dart';
import 'fntv_transcode_status.dart';
import 'fntv_range_bridge.dart';
import 'fntv_resource_proxy.dart';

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
    this.customQuality,
    this.hlsTextSubtitles,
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
  FnTVResourceProxy? nativeProxy;
  final int directLinkAudioIndex;
  final FnTVQuality? customQuality;
  final HlsTextSubtitles? hlsTextSubtitles;
  final String statusRequestId = const Uuid().v4();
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
  final Set<Future<void>> _initializations = {};
  bool _closed = false;
  Future<void>? _closeFuture;

  void _ensureOpen() {
    if (_closed) {
      throw MediaServerHttpException(type: MediaServerHttpErrorType.cancelled, message: 'FN TV playback closed');
    }
  }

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
    bool resolveHlsText = true,
  }) {
    final result = _initialize(
      options,
      useRangeBridge: useRangeBridge,
      honorPlaybackPreferences: honorPlaybackPreferences,
      resolveHlsText: resolveHlsText,
    );
    // Observe both outcomes without altering the caller's original result.
    final settled = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _initializations.add(settled);
    unawaited(settled.then((_) => _initializations.remove(settled)));
    return result;
  }

  Future<PlaybackInitializationResult> _initialize(
    PlaybackInitializationOptions options, {
    required bool useRangeBridge,
    required bool honorPlaybackPreferences,
    required bool resolveHlsText,
  }) async {
    _ensureOpen();
    final available = await versions(options.metadata.id);
    _ensureOpen();
    final selected =
        options.selectedMediaSourceId ??
        (options.selectedMediaIndex > 0 && options.selectedMediaIndex < available.length
            ? available[options.selectedMediaIndex].id
            : null);
    final playInfo = object(
      await transport.post('/v/api/v1/play/info', body: {'item_guid': options.metadata.id, 'media_guid': ?selected}),
    );
    _ensureOpen();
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
    _ensureOpen();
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
    final catalog = FnTVMediaInfoMapper.source(stream, videoUrl: '', baseUrl: connection.baseUrl);
    var audioGuid = FnTVMediaInfoMapper.string(playInfo['audio_guid']);
    final requestedAudioIndex =
        options.selectedAudioStreamId ??
        (options.preferredAudioTrack == null
            ? null
            : findSourceAudioTrackForIntent(options.preferredAudioTrack!, catalog.audioTracks)?.id);
    if (requestedAudioIndex != null) {
      final requested = audio.where((row) => row['index'] == requestedAudioIndex).firstOrNull;
      if (requested != null) audioGuid = FnTVMediaInfoMapper.string(requested['guid']);
    }
    if (!audio.any((row) => row['guid'] == audioGuid)) {
      audioGuid = FnTVMediaInfoMapper.string(
        (audio.where((row) => row['is_default'] == 1).firstOrNull ?? audio.firstOrNull)?['guid'],
      );
    }
    var subtitleGuid = FnTVMediaInfoMapper.string(playInfo['subtitle_guid']);
    if (!subtitles.any((row) => row['guid'] == subtitleGuid)) subtitleGuid = '';
    final subtitlePreference = options.preferredSubtitleTrack;
    if (subtitlePreference is SubtitleOffPreference) {
      subtitleGuid = '';
    } else {
      final intent = switch (subtitlePreference) {
        SubtitleIntentPreference(:final intent) => intent,
        SubtitleTrackPreference(:final track) => SubtitleIntent.fromTrack(track),
        _ => null,
      };
      int? subtitleIndex;
      if (intent != null) {
        subtitleIndex = findSourceTrackForIntent(intent, catalog.subtitleTracks)?.id;
      }
      if (subtitleIndex == null && subtitlePreference is SubtitleTrackPreference) {
        final track = subtitlePreference.track;
        if (track.id.startsWith('source:')) {
          final explicit = int.tryParse(track.id.substring('source:'.length));
          final row = catalog.subtitleTracks.where((row) => row.id == explicit).firstOrNull;
          // A source id only settles a semantic tie when the chosen row passes
          // the same language/forced gates. Raw native ids are never reused.
          if (row != null &&
              (intent == null || findSourceTrackForIntent(intent, [row]) != null) &&
              !catalog.subtitleTracks.any(
                (other) =>
                    other.id != row.id &&
                    intent != null &&
                    findSourceTrackForIntent(intent, [row, other])?.id == other.id,
              )) {
            subtitleIndex = explicit;
          }
        }
      }
      if (subtitleIndex != null) {
        subtitleGuid = FnTVMediaInfoMapper.string(
          subtitles.where((row) => row['index'] == subtitleIndex).firstOrNull?['guid'],
        );
      }
    }
    final preferences = honorPlaybackPreferences
        ? FnTVPlaybackPreferences.read(connection.accountScope)
        : const FnTVPlaybackPreferences();
    final customQuality = FnTVQuality.resolve(preferences.customQuality, FnTVQuality.available(stream));
    final cloud = stream['cloud_storage_info'];
    final provider = cloud is Map ? FnTVMediaInfoMapper.number(cloud['cloud_storage_type']) : null;
    final nasProxy = preferences.useNasProxy(provider);
    final route = nasProxy || customQuality != null
        ? FnTVSourceRoute(url: absolute('/v/api/v1/media/range/${Uri.encodeComponent(mediaGuid)}'))
        : FnTVSourceRoute.resolve(
            baseUrl: connection.baseUrl,
            mediaGuid: mediaGuid,
            stream: stream,
            preset: options.qualityPreset,
            audioIndex: audio.any((row) => row['index'] == requestedAudioIndex)
                ? requestedAudioIndex
                : playInfo['direct_link_audio_index'] == null
                ? null
                : FnTVMediaInfoMapper.number(playInfo['direct_link_audio_index']),
          );
    final transcode =
        options.forceTranscode ||
        preferences.forceH264 ||
        preferences.forceSdr ||
        nasProxy ||
        customQuality != null ||
        (route.qualityIndex == null && !options.qualityPreset.isOriginal);
    final sourceResolution = FnTVMediaInfoMapper.string(video['resolution_type']);
    final resolution =
        customQuality?.resolution ??
        (options.qualityPreset.resolutionHeight == null
            ? sourceResolution
            : '${options.qualityPreset.resolutionHeight}p');
    final bitrate =
        customQuality?.bitrate ??
        (options.qualityPreset.videoBitrateKbps == null
            ? FnTVMediaInfoMapper.number(video['bps'])
            : options.qualityPreset.videoBitrateKbps! * 1000);
    final selectedSubtitle = subtitles.where((row) => row['guid'] == subtitleGuid).firstOrNull;
    // Embedded captions have to enter the server rendition (HLS text track or
    // bitmap burn-in). Real external files remain native sidecars.
    final renditionSubtitleGuid =
        selectedSubtitle != null && FnTVMediaInfoMapper.number(selectedSubtitle['is_external']) != 1
        ? subtitleGuid
        : '';
    String? playLink;
    HlsTextSubtitles? hlsTextSubtitles;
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
              'subtitle_guid': renditionSubtitleGuid,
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
        if (resolveHlsText) {
          try {
            final resolved = await HlsTextSubtitles.resolve(
              url,
              (url, abort) async => utf8.decode(await transport.getBytes(url, abort: abort, maxBytes: 1024 * 1024)),
              sourceStreamId: renditionSubtitleGuid.isEmpty
                  ? null
                  : FnTVMediaInfoMapper.number(selectedSubtitle?['index']),
              language: selectedSubtitle?['language'] as String?,
            );
            url = resolved.videoUrl;
            hlsTextSubtitles = resolved.subtitles;
          } catch (_) {
            try {
              await transport.post(
                '/v/api/v1/media/p',
                body: {'req': 'media.quit', 'reqid': const Uuid().v4(), 'playLink': playLink},
              );
            } catch (error) {
              appLogger.w('FN TV failed HLS initialization cleanup unavailable', error: error.runtimeType);
            }
            rethrow;
          }
        }
      } on FnTVApiException catch (error) {
        if (error.code != 8192 ||
            preferences.forceH264 ||
            preferences.forceSdr ||
            nasProxy ||
            customQuality != null ||
            !options.qualityPreset.isOriginal) {
          rethrow;
        }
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
      customQuality: customQuality,
      hlsTextSubtitles: hlsTextSubtitles,
      recordLink: playLink ?? const Uuid().v4(),
      resolution: playLink == null ? route.resolution ?? sourceResolution : resolution,
      bitrate: playLink == null ? route.bitrate ?? FnTVMediaInfoMapper.number(video['bps']) : bitrate,
      duration: FnTVMediaInfoMapper.number(video['duration']),
    );
    sessions[id] = session;
    if (_closed) {
      try {
        await discard(id);
      } finally {
        _ensureOpen();
      }
    }
    try {
      await cache.put(ServerId(connection.scopedServerId), '/fntv/streams/${options.metadata.id}', {
        'file_stream': file,
        'cloud_storage_type': ?provider,
        'video_stream': video,
        'audio_streams': audio,
        'subtitle_streams': subtitles,
      });
      await _cacheExtras(options.metadata.id, playInfo);
    } catch (error) {
      appLogger.w('FN TV playback metadata cache unavailable', error: error.runtimeType);
    }
    if (_closed) {
      try {
        await discard(id);
      } finally {
        _ensureOpen();
      }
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
      hlsTextSubtitles: hlsTextSubtitles,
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

  Future<FnTVTranscodeStatus?> transcodeStatus(String id) async {
    final session = sessions[id];
    if (session == null || session.stopped || session.playLink == null) return null;
    final data = object(
      await transport.post(
        '/v/api/v1/media/p',
        body: {'req': 'media.transcodeStatis', 'reqid': session.statusRequestId, 'playLink': session.playLink},
      ),
    );
    if (session.stopped || !identical(sessions[id], session)) return null;
    return FnTVTranscodeStatus.fromJson(data);
  }

  Future<void> discard(String id) async {
    final session = sessions[id];
    if (session == null || session.stopped) return;
    session.stopped = true;
    session.hlsTextSubtitles?.dispose();
    try {
      if (session.playLink != null) {
        await transport.post(
          '/v/api/v1/media/p',
          body: {'req': 'media.quit', 'reqid': const Uuid().v4(), 'playLink': session.playLink},
        );
      }
    } finally {
      try {
        await Future.wait([
          if (session.bridge != null) session.bridge!.close(),
          if (session.nativeProxy != null) session.nativeProxy!.close(),
        ]);
      } finally {
        sessions.remove(id);
      }
    }
  }

  /// Native libmpv follows redirects with global headers, so it receives only
  /// opaque local URLs. Reporting and recovery retain the original source.
  Future<String> protectNativeResource(String id, String url) async {
    _ensureOpen();
    final session = sessions[id];
    if (session == null || session.stopped) {
      throw MediaServerHttpException(type: MediaServerHttpErrorType.cancelled, message: 'FN TV playback stopped');
    }
    final uri = Uri.tryParse(url);
    if (uri == null || !const {'http', 'https'}.contains(uri.scheme)) return url;
    if (session.bridge != null && url == session.resourceUrl) return url;
    final proxy = session.nativeProxy ??= FnTVResourceProxy(
      directOrigins: {transport.baseUri.origin},
      headersFor: (target) {
        if (target.userInfo.isNotEmpty) return const {};
        if (target.origin == transport.baseUri.origin) {
          return {...transport.resourceHeaders, 'X-Wp-Header': ?session.resourceHeaders['X-Wp-Header']};
        }
        if (target.origin == Uri.parse(session.resourceUrl).origin) return session.resourceHeaders;
        return const {};
      },
    );
    final protected = await proxy.register(uri.toString());
    if (_closed || session.stopped || !identical(sessions[id], session)) {
      await proxy.close();
      throw MediaServerHttpException(type: MediaServerHttpErrorType.cancelled, message: 'FN TV playback stopped');
    }
    return protected;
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

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closed = true;
    // A late /play/play response still owns a NAS session that must be quit
    // before the transport is released by FnTVClient.closeGracefully.
    await Future.wait(_initializations.toList());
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
