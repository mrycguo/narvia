import '../../media/library_query.dart';
import '../../media/live_tv_support.dart';
import '../../media/media_source_info.dart';
import '../../models/livetv_capture_buffer.dart';
import '../../models/livetv_channel.dart';
import '../../models/livetv_program.dart';
import '../../models/transcode_quality_preset.dart';
import '../../utils/log_redaction_manager.dart';
import 'fntv_client.dart';
import 'fntv_browse_preferences.dart';
import '../../utils/app_logger.dart';
import 'fntv_mappers.dart';
import 'fntv_media_info_mapper.dart';
import 'fntv_playback_service.dart';
import 'fntv_resource_proxy.dart';

/// FN TV IPTV channels use library items and independent source GUIDs. They do
/// not expose the Plex DVR or MediaBrowser EPG/timeshift protocols.
class FnTVLiveTvSupport extends LiveTvSupport {
  FnTVLiveTvSupport(this.client);
  final FnTVClient client;
  final _sessions = <FnTVLiveSession>{};

  Future<void> close() async {
    await Future.wait(_sessions.toList().map((session) => session.discard()));
  }

  @override
  LiveTvDvrSupport? get dvr => null;
  @override
  String get favoriteStoreKey => client.connection.accountScope;
  @override
  FavoriteChannelPersistenceMode get favoritePersistenceMode => FavoriteChannelPersistenceMode.serverSlice;
  @override
  Future<String> buildFavoriteChannelSource({String? lineup}) async => 'server://${client.serverId}/fntv';
  @override
  Future<bool> isAvailable() async =>
      (await client.fetchLibraries()).any((library) => client.library.libraryCategories[library.id] == 'IPTV');

  @override
  Future<List<LiveTvChannel>> fetchChannels({String? lineup}) async {
    final result = <LiveTvChannel>[];
    final source = await buildFavoriteChannelSource();
    FnTVBrowsePreferences? preferences;
    try {
      preferences = await client.browsePreferences.read();
    } catch (error) {
      appLogger.w('FN TV IPTV preferences unavailable', error: error.runtimeType);
    }
    final sort = preferences?.sort ?? const LibrarySort(field: 'sort_title', direction: LibrarySortDirection.ascending);
    for (final library in await client.fetchLibraries()) {
      if (client.library.libraryCategories[library.id] != 'IPTV') continue;
      var offset = 0;
      while (true) {
        final page = await client.library.fetchPage(
          library.id,
          query: LibraryQuery(offset: offset, limit: 100, sort: sort),
        );
        for (final item in page.items) {
          result.add(
            LiveTvChannel(
              key: item.id,
              identifier: item.id,
              title: item.title,
              thumb: item.thumbPath,
              serverId: client.serverId,
              serverName: client.serverName,
              liveDvrKey: 'fntv',
              liveTvSourceTitle: library.title,
              favoriteSource: source,
              favoriteStoreKey: favoriteStoreKey,
            ),
          );
        }
        offset += page.items.length;
        if (page.items.isEmpty || offset >= page.totalCount) break;
      }
    }
    return result;
  }

  /// The reference client's FN TV protocol has no program-guide endpoint.
  @override
  Future<List<LiveTvProgram>> fetchSchedule({DateTime? from, DateTime? to}) async => const [];

  /// All playable lines remain selectable by GUID; an inaccessible line never
  /// prevents another line of the same channel from being used.
  Future<List<FnTVLiveSource>> sources(String channelId) async {
    final info = FnTVPlaybackService.object(
      await client.transport.post('/v/api/v1/play/info', body: {'item_guid': channelId}),
    );
    final rows = FnTVMediaInfoMapper.rows(info['live_channels']);
    final result = <FnTVLiveSource>[];
    for (final row in rows) {
      final uri = Uri.tryParse(FnTVMediaInfoMapper.string(row['path']));
      if (uri == null ||
          !uri.hasAuthority ||
          uri.host.isEmpty ||
          !const {'http', 'https', 'rtsp', 'rtmp', 'udp', 'rtp', 'tcp', 'srt'}.contains(uri.scheme)) {
        continue;
      }
      LogRedactionManager.registerCustomValue(uri.toString());
      result.add(
        FnTVLiveSource(
          guid: FnTVMediaInfoMapper.string(row['guid']),
          url: uri.toString(),
          title: FnTVMediaInfoMapper.string(row['file_name']),
          sort: FnTVMappers.integer(row['sort_num']) ?? 0,
          canPlay: (FnTVMappers.integer(row['can_play']) ?? 1) == 1,
        ),
      );
    }
    result.sort((a, b) => a.sort.compareTo(b.sort));
    return result;
  }

  @override
  Future<LiveTvPlaybackSession?> startPlayback(
    String channelKey, {
    String? dvrKey,
    TranscodeQualityPreset quality = TranscodeQualityPreset.original,
  }) => startSource(channelKey);

  Future<LiveTvPlaybackSession?> startSource(
    String channelKey, {
    String? sourceGuid,
    Set<String> excludedSources = const {},
  }) async {
    client.ensureOpen();
    final available = (await sources(
      channelKey,
    )).where((source) => source.canPlay && !excludedSources.contains(source.guid)).toList();
    final selected = sourceGuid == null
        ? available.firstOrNull
        : available.where((source) => source.guid == sourceGuid).firstOrNull;
    client.ensureOpen();
    if (selected == null) return null;
    final session = FnTVLiveSession(this, channelKey, selected, excludedSources);
    _sessions.add(session);
    return session;
  }

  @override
  Future<List<FavoriteChannel>> fetchFavoriteChannels({bool migrate = true, void Function()? checkCurrent}) async {
    final result = <FavoriteChannel>[];
    final source = await buildFavoriteChannelSource();
    for (final library in await client.fetchLibraries()) {
      checkCurrent?.call();
      if (client.library.libraryCategories[library.id] != 'IPTV') continue;
      var offset = 0;
      while (true) {
        final page = await client.library.fetchPage(
          library.id,
          query: LibraryQuery(offset: offset, limit: 100),
          favorites: true,
        );
        checkCurrent?.call();
        result.addAll(
          page.items.map(
            (item) => FavoriteChannel(source: source, id: item.id, title: item.title, thumb: item.thumbPath),
          ),
        );
        offset += page.items.length;
        if (page.items.isEmpty || offset >= page.totalCount) break;
      }
    }
    return result;
  }

  @override
  Future<void> setFavoriteChannels(List<FavoriteChannel> channels, {void Function()? checkCurrent}) async {
    final source = await buildFavoriteChannelSource();
    final old = (await fetchFavoriteChannels(checkCurrent: checkCurrent)).map((item) => item.id).toSet();
    final desired = channels.where((item) => item.source == source).map((item) => item.id).toSet();
    for (final id in old.difference(desired)) {
      checkCurrent?.call();
      await client.transport.delete('/v/api/v1/item/favorite', body: {'item_guid': id});
    }
    for (final id in desired.difference(old)) {
      checkCurrent?.call();
      await client.transport.put('/v/api/v1/item/favorite', body: {'item_guid': id});
    }
    checkCurrent?.call();
  }
}

class FnTVLiveSource {
  const FnTVLiveSource({
    required this.guid,
    required this.url,
    required this.title,
    required this.sort,
    required this.canPlay,
  });
  final String guid;
  final String url;
  final String title;
  final int sort;
  final bool canPlay;
}

class FnTVLiveSession extends LiveTvPlaybackSession implements LiveTvResourceHeaders {
  FnTVLiveSession(this.owner, this.channelId, this.source, Set<String> excluded) : _failedSources = Set.of(excluded);
  final FnTVLiveTvSupport owner;
  final String channelId;
  final FnTVLiveSource source;
  final Set<String> _failedSources;
  bool _closed = false;
  FnTVResourceProxy? _proxy;
  @override
  Map<String, String> resourceHeadersFor(String url) => owner.client.resourceHeadersFor(url);
  @override
  LiveProgramInfo get program => LiveProgramInfo.none;
  @override
  LiveTvBackgroundPolicy get backgroundPolicy => LiveTvBackgroundPolicy.stopAndExit;
  @override
  CaptureBuffer? get captureBuffer => null;
  @override
  List<MediaSubtitleTrack> get subtitleTracks => const [];
  @override
  bool get canTimeShift => false;
  @override
  Future<String?> streamUrlAt({int? offsetSeconds, MediaSubtitleTrack? subtitleTrack}) async {
    if (_closed || offsetSeconds != null || subtitleTrack != null) return null;
    final uri = Uri.parse(source.url);
    if (!const {'http', 'https'}.contains(uri.scheme)) return source.url;
    final proxy = _proxy ??= FnTVResourceProxy(
      directOrigins: {owner.client.transport.baseUri.origin},
      headersFor: (target) => owner.client.resourceHeadersFor(target.toString()),
    );
    final url = await proxy.register(uri.toString());
    return _closed ? null : url;
  }

  @override
  Future<LiveTimelineUpdate?> reportTimeline({
    required String state,
    required int positionMs,
    required int durationMs,
  }) async {
    if (_closed) return null;
    if (state == 'stopped') {
      await discard();
      return null;
    }
    await owner.client.transport.post(
      '/v/api/v1/play/record',
      body: {'item_guid': channelId, 'media_guid': source.guid, 'ts': 0},
    );
    return null;
  }

  @override
  Future<void> discard() async {
    _closed = true;
    owner._sessions.remove(this);
    await _proxy?.close();
  }

  @override
  Future<LiveTvPlaybackSession?> recover({required bool directStream, required bool directStreamAudio}) async {
    await discard();
    return owner.startSource(channelId, excludedSources: {..._failedSources, source.guid});
  }
}
