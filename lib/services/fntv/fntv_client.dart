import 'dart:async';

import 'package:http/http.dart' as http;

import '../../connection/connection.dart';
import '../../exceptions/media_server_exceptions.dart';
import '../../i18n/strings.g.dart';
import '../../media/artist_discography.dart';
import '../../media/download_resolution.dart';
import '../../media/external_subtitle_support.dart';
import '../../media/ids.dart';
import '../../media/library_filter_result.dart';
import '../../media/library_genre.dart';
import '../../media/library_query.dart';
import '../../media/lyrics.dart';
import '../../media/media_backend.dart';
import '../../media/media_file_info.dart';
import '../../media/media_filter.dart';
import '../../media/media_hub.dart';
import '../../media/media_item.dart';
import '../../media/media_kind.dart';
import '../../media/media_library.dart';
import '../../media/media_person.dart';
import '../../media/media_playlist.dart';
import '../../media/media_server_client.dart';
import '../../media/media_sort.dart';
import '../../media/media_source_info.dart';
import '../../media/playback_report_metadata.dart';
import '../../media/server_capabilities.dart';
import '../../utils/app_logger.dart';
import '../../utils/external_ids.dart';
import '../../utils/media_server_http_client.dart';
import '../playback_initialization_types.dart';
import '../scrub_preview_source.dart';
import 'fntv_api_cache.dart';
import 'fntv_browse_preferences.dart';
import 'fntv_library_service.dart';
import 'fntv_live_tv_support.dart';
import 'fntv_mappers.dart';
import 'fntv_media_info_mapper.dart';
import 'fntv_playback_service.dart';
import 'fntv_transport.dart';
import 'fntv_subtitle_service.dart';

/// Dedicated FN TV backend. Its public server identity includes the account,
/// so two accounts on one NAS cannot replace each other's registered client.
class FnTVClient extends MediaServerClient
    implements
        ScopedMediaServerClient,
        GracefullyCloseable,
        SeasonEpisodePagingClient,
        ResourceScopedMediaServerClient,
        ExternalSubtitleSupport {
  FnTVClient({required this.connection, http.Client? httpClient, FnTVApiCache? apiCache})
    : cache = apiCache ?? FnTVApiCache.instance,
      transport = FnTVTransport(
        baseUrl: connection.baseUrl,
        token: connection.accessToken,
        cookie: connection.cookie,
        client: httpClient,
      ) {
    browsePreferences = FnTVBrowsePreferencesService(transport);
    library = FnTVLibraryService(connection: connection, transport: transport, cache: cache);
    playback = FnTVPlaybackService(connection: connection, transport: transport, cache: cache);
    liveTv = FnTVLiveTvSupport(this);
    subtitles = FnTVSubtitleService(transport: transport, mediaGuidForItem: mediaGuidForItem);
  }

  final FnTVConnection connection;
  final FnTVTransport transport;
  @override
  final FnTVApiCache cache;
  late final FnTVLibraryService library;
  late final FnTVBrowsePreferencesService browsePreferences;
  late final FnTVPlaybackService playback;
  late final FnTVSubtitleService subtitles;
  @override
  late final FnTVLiveTvSupport liveTv;
  bool _offline = false;
  bool _closed = false;
  Future<void>? _closeFuture;
  @override
  final Object authenticationSessionId = Object();

  @override
  ServerId get serverId => ServerId(connection.scopedServerId);
  @override
  String get scopedServerId => connection.scopedServerId;
  @override
  String get serverName => connection.serverName;
  @override
  MediaBackend get backend => MediaBackend.fntv;
  @override
  ServerCapabilities get capabilities => ServerCapabilities.fntv;
  @override
  bool get isOfflineMode => _offline;
  @override
  void setOfflineMode(bool offline) => _offline = offline;

  void ensureOpen() {
    if (_closed) {
      throw MediaServerHttpException(type: MediaServerHttpErrorType.cancelled, message: 'FN TV client closed');
    }
  }

  @override
  Future<HealthStatus> checkHealth() async {
    if (_closed) return HealthStatus.offline;
    try {
      final user = FnTVPlaybackService.object(await transport.get('/v/api/v1/user/info'));
      if (user['guid'] != connection.userId) return HealthStatus.authError;
      final config = FnTVPlaybackService.object(await transport.get('/v/api/v1/sys/config'));
      if (config['server_guid'] != connection.serverMachineId) return HealthStatus.accessDenied;
      ensureOpen();
      return HealthStatus.online;
    } on MediaServerAuthException catch (error) {
      return error.statusCode == 403 ? HealthStatus.accessDenied : HealthStatus.authError;
    } catch (_) {
      return HealthStatus.offline;
    }
  }

  @override
  Future<String?> getMachineIdentifier() async => connection.serverMachineId;

  @override
  Future<List<MediaLibrary>> fetchLibraries() => library.fetchLibraries();

  @override
  Future<LibraryPage<MediaItem>> fetchLibraryPagedContent(
    String libraryId, {
    required LibraryQuery query,
    MediaKind? libraryKind,
    AbortController? abort,
  }) => library.fetchPage(libraryId, query: query, abort: abort);

  @override
  Future<MediaItem?> fetchItem(String id) async {
    if (isOfflineMode) return cache.getMetadata(serverId, id);
    try {
      return await library.fetchItem(id);
    } on MediaServerHttpException catch (error) {
      if (error.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<({MediaItem? item, MediaItem? onDeckEpisode})> fetchItemWithOnDeck(
    String id, {
    void Function(MediaItem item)? onItemReady,
  }) async {
    final item = await fetchItem(id);
    if (item != null) onItemReady?.call(item);
    if (item?.kind != MediaKind.show && item?.kind != MediaKind.season) return (item: item, onDeckEpisode: null);
    final info = FnTVPlaybackService.object(await transport.post('/v/api/v1/play/info', body: {'item_guid': id}));
    final playing = info['item'];
    return (item: item, onDeckEpisode: playing is Map<String, dynamic> ? FnTVMappers.item(playing, connection) : null);
  }

  @override
  Future<List<MediaItem>> fetchChildren(String parentId) async {
    final parent = await fetchItem(parentId);
    return switch (parent?.kind) {
      MediaKind.show => library.fetchSeasons(parentId),
      MediaKind.season => library.fetchEpisodes(parentId, seriesId: parent?.parentId, seriesTitle: parent?.parentTitle),
      _ => fetchFolderChildren(parent ?? MediaItem.fntv(id: parentId, kind: MediaKind.folder)),
    };
  }

  @override
  Future<List<MediaItem>> fetchLibraryFolders(String libraryId, {void Function(List<MediaItem>)? onPage}) => drainPages(
    (start, size) => library.fetchPage(
      libraryId,
      query: LibraryQuery(offset: start, limit: size),
    ),
    pageSize: 100,
    onPage: onPage,
  );

  @override
  Future<List<MediaItem>> fetchFolderChildren(
    MediaItem folder, {
    String? libraryId,
    String? libraryTitle,
    void Function(List<MediaItem>)? onPage,
  }) async {
    final scope = libraryId ?? folder.libraryId;
    FnTVBrowsePreferences? preferences;
    if (scope != null && scope.isNotEmpty) {
      try {
        preferences = await browsePreferences.read(libraryId: scope, itemId: folder.id);
      } catch (error) {
        appLogger.w('FN TV folder preferences unavailable', error: error.runtimeType);
      }
    }
    return drainPages(
      (start, size) => library.fetchPage(
        scope ?? '',
        parentId: folder.id,
        query: LibraryQuery(offset: start, limit: size, sort: preferences?.sort),
      ),
      pageSize: 100,
      onPage: onPage,
    );
  }

  @override
  Future<LibraryPage<MediaItem>> fetchChildrenPage(
    String parentId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async {
    abort?.throwIfAborted();
    return _slice(await fetchChildren(parentId), start, size, abort: abort);
  }

  @override
  Future<LibraryPage<MediaItem>> fetchPlayableDescendantsPage(
    String parentId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async => _slice(await fetchPlayableDescendants(parentId), start, size, abort: abort);

  @override
  Future<List<MediaItem>> fetchPlayableDescendants(String parentId) async {
    final children = await fetchChildren(parentId);
    final items = <MediaItem>[];
    for (final child in children) {
      if (child.kind.isPlayable) {
        items.add(child);
      } else {
        items.addAll(await fetchPlayableDescendants(child.id));
      }
    }
    return items;
  }

  @override
  Future<List<MediaItem>?> fetchClientSideEpisodeQueue(String seriesId) => fetchPlayableDescendants(seriesId);

  @override
  Future<LibraryPage<MediaItem>> fetchSeasonEpisodesPage(
    String seriesId,
    String seasonId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async => _slice(
    await library.fetchEpisodes(seasonId, seriesId: seriesId, abort: abort),
    start,
    size,
    abort: abort,
  );

  static LibraryPage<T> _slice<T>(List<T> items, int? start, int? size, {AbortController? abort}) {
    abort?.throwIfAborted();
    final offset = start ?? 0;
    return LibraryPage(
      items: items.skip(offset).take(size ?? items.length).toList(),
      totalCount: items.length,
      offset: offset,
    );
  }

  @override
  Future<List<MediaItem>> searchItems(
    String query, {
    int limit = 100,
    AbortController? abort,
    Set<String> excludedLibraryIds = const {},
  }) async => (await library.search(
    query,
    abort: abort,
  )).where((item) => !excludedLibraryIds.contains(item.libraryId)).take(limit).toList();

  @override
  Future<List<MediaPerson>> searchPeople(
    String query, {
    int limit = defaultPeopleSearchLimit,
    AbortController? abort,
    Set<String> excludedLibraryIds = const {},
  }) async {
    final rows = FnTVLibraryService.rowsOf(
      await transport.get('/v/api/v1/search/list', query: {'q': query}, abort: abort),
    );
    return [
      for (final row in rows)
        if (row['type'] == 'Person')
          MediaPerson(
            id: FnTVMediaInfoMapper.string(row['guid']),
            name: FnTVMediaInfoMapper.string(row['title'] ?? row['name']),
            backend: backend,
            serverId: serverId,
            serverName: serverName,
            thumbPath: FnTVMappers.imagePath(row['poster']),
          ),
    ].take(limit).toList();
  }

  @override
  Future<List<MediaItem>> fetchContinueWatching({int? count = 20, Set<String> excludedLibraryIds = const {}}) async =>
      library.continueWatching(count: count, excludedLibraryIds: excludedLibraryIds);

  @override
  Future<List<MediaHub>> fetchGlobalHubs({
    int limit = defaultHubPreviewLimit,
    bool includePlaybackHubs = true,
    HubFetchDiagnostics? diagnostics,
  }) async {
    final hubs = <MediaHub>[];
    if (includePlaybackHubs) {
      final recent = await fetchContinueWatching(count: limit);
      if (recent.isNotEmpty) {
        hubs.add(
          MediaHub(
            id: 'home.continue',
            identifier: 'home.continue',
            title: t.discover.continueWatching,
            type: 'mixed',
            items: recent,
            size: recent.length,
            serverId: serverId,
            serverName: serverName,
          ),
        );
      }
    }
    for (final section in await fetchLibraries()) {
      if (library.libraryCategories[section.id] == 'IPTV') continue;
      hubs.addAll(
        await fetchLibraryHubs(section.id, libraryName: section.title, limit: limit, includePlaybackHubs: false),
      );
    }
    return hubs;
  }

  @override
  Future<List<MediaHub>> fetchLibraryHubs(
    String libraryId, {
    required String libraryName,
    int limit = defaultHubPreviewLimit,
    bool includePlaybackHubs = true,
    MediaKind? libraryKind,
    HubFetchDiagnostics? diagnostics,
  }) async {
    final page = await library.fetchPage(libraryId, query: LibraryQuery(limit: limit));
    final category = library.libraryCategories[libraryId];
    final posterShelf =
        libraryKind == MediaKind.movie || libraryKind == MediaKind.show || category == 'Movie' || category == 'TV';
    return [
      MediaHub(
        id: 'fntv.latest/$libraryId',
        title: libraryName,
        type: 'mixed',
        cardShapeOverride: posterShelf ? CardShape.poster : null,
        items: page.items,
        size: page.totalCount,
        more: page.totalCount > page.items.length,
        libraryId: libraryId,
        serverId: serverId,
        serverName: serverName,
      ),
    ];
  }

  @override
  Future<List<MediaItem>> fetchMoreHubItems(String hubId, {int? limit}) async =>
      (await fetchMoreHubItemsPage(hubId, size: limit ?? 100)).items;

  @override
  Future<LibraryPage<MediaItem>> fetchMoreHubItemsPage(
    String hubId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async {
    if (hubId == 'home.continue') return _slice(await fetchContinueWatching(count: null), start, size, abort: abort);
    final libraryId = hubId.substring('fntv.latest/'.length);
    return library.fetchPage(
      libraryId,
      query: LibraryQuery(offset: start ?? 0, limit: size ?? 100),
      abort: abort,
    );
  }

  @override
  Future<MediaPersonDetails> fetchPersonDetails(String personId, {AbortController? abort}) async {
    final row = FnTVPlaybackService.object(
      await transport.get('/v/api/v1/person/${Uri.encodeComponent(personId)}', abort: abort),
    );
    return MediaPersonDetails(biography: FnTVMappers.text(row['biography']));
  }

  @override
  Future<LibraryPage<MediaItem>> fetchPersonMediaPage(
    String personId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async {
    final all = <MediaItem>[];
    for (final job in ['Actor', 'Director', 'Screenplay']) {
      var page = 1;
      while (true) {
        final result = await transport.post(
          '/v/api/v1/person/item/list',
          body: {
            'person_guid': personId,
            'page': page,
            'page_size': 100,
            'job': job,
            'sort_column': 'update_time',
            'sort_type': 'desc',
          },
          abort: abort,
        );
        final rows = result is Map<String, dynamic>
            ? FnTVLibraryService.rowsOf(result['list'])
            : FnTVLibraryService.rowsOf(result);
        all.addAll(rows.map((row) => FnTVMappers.item(row, connection)));
        if (rows.length < 100) break;
        page++;
      }
    }
    final unique = {for (final item in all) item.id: item}.values.toList();
    return _slice(unique, start, size, abort: abort);
  }

  @override
  Future<void> markWatched(MediaItem item) async {
    await transport.post('/v/api/v1/item/watched', body: {'item_guid': item.id});
    await cache.applyWatchState(serverId: serverId, itemId: item.id, isWatched: true);
  }

  @override
  Future<void> markUnwatched(MediaItem item) async {
    await transport.delete('/v/api/v1/item/watched', body: {'item_guid': item.id});
    await cache.applyWatchState(serverId: serverId, itemId: item.id, isWatched: false);
  }

  @override
  Future<void> setFavorite(MediaItem item, bool isFavorite) async {
    if (isFavorite) {
      await transport.put('/v/api/v1/item/favorite', body: {'item_guid': item.id});
    } else {
      await transport.delete('/v/api/v1/item/favorite', body: {'item_guid': item.id});
    }
    final cached = await cache.getMetadata(serverId, item.id);
    if (cached != null) await cache.putMetadata(serverId, cached.copyWith(isFavorite: isFavorite));
  }

  @override
  Future<void> removeFromContinueWatching(MediaItem item) async =>
      transport.delete('/v/api/v1/play/record', body: {'item_guid': item.id});

  Future<void> refreshItem(String id) async => transport.post('/v/api/v1/item/refresh', body: {'item_guid': id});
  Future<void> reidentifyItem(MediaItem item) async {
    final type = item.raw?['fntvType'] as String? ?? FnTVMappers.wireKind(item.kind);
    await transport.post('/v/api/v1/scrap/rescrap', body: {'item_guid': item.id, 'type': type});
    await cache.deleteForItem(serverId, item.id);
  }

  Future<void> removeItem(String id, {required bool deleteFile}) async {
    await transport.delete('/v/api/v1/item/${Uri.encodeComponent(id)}', body: {'delete_file': deleteFile ? 1 : 0});
    await cache.deleteForItem(serverId, id);
  }

  @override
  Future<bool> deleteMediaItem(MediaItem item) async {
    await removeItem(item.id, deleteFile: true);
    return true;
  }

  @override
  Future<void> refreshLibraryMetadata(String libraryId) => refreshItem(libraryId);
  @override
  Future<void> scanLibrary(String libraryId) => refreshItem(libraryId);

  @override
  Future<MediaFileInfo?> getFileInfo(MediaItem item) async =>
      FnTVMediaInfoMapper.fileInfo(await playback.versions(item.id));

  @override
  String thumbnailUrl(String? path, {int? width, int? height, bool cover = true}) {
    final image = FnTVMappers.imagePath(path);
    if (image == null) return '';
    final uri = Uri.parse(image);
    final absolute = uri.hasScheme ? uri : Uri.parse(playback.absolute(image));
    return absolute
        .replace(queryParameters: {...absolute.queryParameters, if (width != null) 'w': '$width'})
        .toString();
  }

  @override
  String externalImageUrl(String url, {int? width, int? height, bool cover = true}) =>
      thumbnailUrl(url, width: width, height: height, cover: cover);

  /// Old call sites receive no credentials; resource-aware callers below
  /// obtain NAS credentials only for the NAS origin.
  @override
  Map<String, String> get streamHeaders => const {};
  @override
  Map<String, String> resourceHeadersFor(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !const {'http', 'https'}.contains(uri.scheme)) return const {};
    final scoped = playback.resourceHeadersFor(url);
    if (uri.userInfo.isNotEmpty) return scoped;
    return uri.origin == transport.baseUri.origin
        ? {...transport.resourceHeaders, 'X-Wp-Header': ?scoped['X-Wp-Header']}
        : scoped;
  }

  @override
  Future<ExternalIds> fetchExternalIds(String itemId) async {
    final item = await fetchItem(itemId);
    return ExternalIds(imdb: item?.raw?['imdb_id'] as String?, tmdb: FnTVMappers.integer(item?.raw?['tmdb_id']));
  }

  @override
  Future<List<MediaItem>?> findByExternalIds(
    ExternalIds ids, {
    required MediaKind kind,
    List<String> titles = const [],
    int? year,
    String? plexGuid,
    ExternalSeasonRef? season,
  }) async {
    final matches = <String, MediaItem>{};
    for (final title in titles) {
      for (final item in await searchItems(title)) {
        if (item.kind != kind) continue;
        final detail = await fetchItem(item.id);
        if (detail != null && ids.intersects(await fetchExternalIds(detail.id))) matches[detail.id] = detail;
      }
    }
    return matches.values.toList();
  }

  Future<String> mediaGuidForItem(String id) async {
    final active = playback.sessions.values.where((session) => session.itemId == id && !session.stopped).lastOrNull;
    if (active != null) return active.mediaGuid;
    final info = FnTVPlaybackService.object(await transport.post('/v/api/v1/play/info', body: {'item_guid': id}));
    final media = FnTVMediaInfoMapper.string(info['media_guid']);
    if (media.isEmpty) throw const FormatException('FN TV did not resolve a media file');
    return media;
  }

  Future<MediaSubtitleTrack?> lastAttachedSubtitle(String itemId) async {
    final media = await mediaGuidForItem(itemId);
    final row = subtitles.lastAttachedByMedia[media];
    if (row == null || FnTVMappers.integer(row['index']) == null) return null;
    final track = FnTVMediaInfoMapper.source(
      {
        'file_stream': {'guid': media},
        'subtitle_streams': [row],
      },
      videoUrl: '',
      baseUrl: connection.baseUrl,
    ).subtitleTracks.single;
    final active = playback.sessions.values.where((session) => session.itemId == itemId && !session.stopped).lastOrNull;
    return active == null || track.key == null
        ? track
        : track.withResourceKey(await playback.protectNativeResource(active.id, track.key!));
  }

  /// Adapt only native playback resources; protocol negotiation, downloads and
  /// progress reporting continue to use their authoritative source identities.
  Future<PlaybackInitializationResult> protectNativePlayback(PlaybackInitializationResult result) async {
    final id = result.playSessionId;
    if (id == null || result.videoUrl == null || result.usesLocalMedia) return result;
    try {
      final video = await playback.protectNativeResource(id, result.videoUrl!);
      final tracks = <MediaSubtitleTrack>[];
      for (final track in result.mediaInfo?.subtitleTracks ?? <MediaSubtitleTrack>[]) {
        tracks.add(
          track.key == null ? track : track.withResourceKey(await playback.protectNativeResource(id, track.key!)),
        );
      }
      final sidecars = <PlaybackSubtitleSidecar>[];
      for (final sidecar in result.subtitleSidecars) {
        final uri = sidecar.track.uri;
        final protected = uri == null ? null : await playback.protectNativeResource(id, uri);
        sidecars.add(
          PlaybackSubtitleSidecar(
            sourceStreamId: sidecar.sourceStreamId,
            preload: sidecar.preload,
            track: protected == null
                ? sidecar.track
                : sidecar.track.copyWith(uri: protected, id: 'external:$protected'),
          ),
        );
      }
      return PlaybackInitializationResult(
        availableVersions: result.availableVersions,
        videoUrl: video,
        mediaInfo: result.mediaInfo?.copyWith(videoUrl: video, subtitleTracks: tracks),
        subtitleSidecars: sidecars,
        hlsTextSubtitles: result.hlsTextSubtitles,
        isOffline: result.isOffline,
        isTranscoding: result.isTranscoding,
        fallbackReason: result.fallbackReason,
        activeAudioStreamId: result.activeAudioStreamId,
        playSessionId: id,
        playMethod: result.playMethod,
        selectedMediaIndex: result.selectedMediaIndex,
        selectedMediaSourceId: result.selectedMediaSourceId,
      );
    } catch (_) {
      await playback.discard(id);
      rethrow;
    }
  }

  @override
  Future<List<ExternalSubtitleHit>> searchSubtitles(String itemId, {required String language, String? title}) =>
      subtitles.searchSubtitles(itemId, language: language, title: title);
  @override
  Future<bool> downloadSubtitle(
    String itemId, {
    required String key,
    required String codec,
    required String language,
    required bool hearingImpaired,
    required bool forced,
    required String providerTitle,
  }) => subtitles.downloadSubtitle(
    itemId,
    key: key,
    codec: codec,
    language: language,
    hearingImpaired: hearingImpaired,
    forced: forced,
    providerTitle: providerTitle,
  );

  @override
  Future<PlaybackInitializationResult> getPlaybackInitialization(PlaybackInitializationOptions options) =>
      playback.initialize(options);
  @override
  Future<PlaybackExtras> fetchPlaybackExtras(
    String itemId, {
    String? introPattern,
    String? creditsPattern,
    bool forceChapterFallback = false,
    bool forceRefresh = false,
  }) => playback.extras(itemId);
  @override
  Future<PlaybackExtras?> fetchPlaybackExtrasFromCacheOnly(
    String itemId, {
    String? introPattern,
    String? creditsPattern,
    bool forceChapterFallback = false,
  }) => playback.extras(itemId, cacheOnly: true);
  @override
  Future<MediaSourceInfo?> fetchCachedMediaSourceInfo(
    String itemId, {
    int mediaIndex = 0,
    String? mediaSourceId,
    String? preferredVersionSignature,
  }) => playback.cachedSource(itemId, mediaIndex: mediaIndex);
  @override
  Future<ScrubPreviewSource?> createScrubPreviewSource({
    required MediaItem item,
    required MediaSourceInfo mediaSource,
  }) async => null;
  @override
  double get watchedThreshold => 1;
  @override
  bool get marksWatchedOnPlaybackStopped => true;

  @override
  Future<void> reportPlaybackStarted({
    required String itemId,
    required Duration position,
    Duration? duration,
    String? playSessionId,
    String? playMethod,
    String? liveStreamId,
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) => playback.report(
    itemId: itemId,
    position: position,
    duration: duration,
    sessionId: playSessionId,
    audioStreamIndex: audioStreamIndex,
    subtitleStreamIndex: subtitleStreamIndex,
  );
  @override
  Future<void> reportPlaybackProgress({
    required String itemId,
    required Duration position,
    required Duration duration,
    bool isPaused = false,
    String? playSessionId,
    String? playMethod,
    String? liveStreamId,
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) => playback.report(
    itemId: itemId,
    position: position,
    duration: duration,
    sessionId: playSessionId,
    audioStreamIndex: audioStreamIndex,
    subtitleStreamIndex: subtitleStreamIndex,
  );
  @override
  Future<void> reportPlaybackStopped({
    required String itemId,
    required Duration position,
    Duration? duration,
    String? playSessionId,
    String? liveStreamId,
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    PlaybackReportMetadata report = const PlaybackReportMetadata.live(),
  }) => playback.report(
    itemId: itemId,
    position: position,
    duration: duration,
    sessionId: playSessionId,
    audioStreamIndex: audioStreamIndex,
    subtitleStreamIndex: subtitleStreamIndex,
    stopped: true,
  );

  @override
  Future<DownloadResolution> resolveDownload(MediaItem item, {int mediaIndex = 0, String? mediaSourceId}) async {
    final result = await playback.initialize(
      PlaybackInitializationOptions(
        metadata: item,
        selectedMediaIndex: mediaIndex,
        selectedMediaSourceId: mediaSourceId,
      ),
      useRangeBridge: false,
      honorPlaybackPreferences: false,
    );
    return DownloadResolution(
      videoUrl: result.videoUrl,
      mediaSourceId: result.selectedMediaSourceId,
      externalSubtitles: [
        for (final track in result.mediaInfo?.subtitleTracks ?? <MediaSubtitleTrack>[])
          if (track.external && track.key != null)
            DownloadSubtitleSpec(
              id: track.id,
              url: track.key!,
              headers: resourceHeadersFor(track.key!),
              codec: track.codec,
              language: track.language,
              forced: track.forced,
            ),
      ],
    );
  }

  @override
  Future<MediaItem> stampLibrary(MediaItem item) async =>
      item.libraryId == null ? await fetchItem(item.id) ?? item : item;
  @override
  List<DownloadArtworkSpec> resolveDownloadArtwork(MediaItem item) => [
    for (final path in [item.thumbPath, item.artPath, item.clearLogoPath])
      if (path != null && path.isNotEmpty)
        DownloadArtworkSpec(localKey: path, url: thumbnailUrl(path), headers: resourceHeadersFor(thumbnailUrl(path))),
  ];
  @override
  Future<ExternalPlaybackTarget?> resolveExternalPlayback(
    MediaItem item, {
    int mediaIndex = 0,
    String? mediaSourceId,
    Duration? position,
  }) async {
    final result = await playback.initialize(
      PlaybackInitializationOptions(
        metadata: item,
        selectedMediaIndex: mediaIndex,
        selectedMediaSourceId: mediaSourceId,
        startPosition: position,
      ),
      resolveHlsText: false,
    );
    return result.videoUrl == null
        ? null
        : ExternalPlaybackTarget(url: result.videoUrl!, subtitles: result.externalSubtitles);
  }

  @override
  Future<LibraryFilterResult> fetchLibraryFiltersWithValues(String libraryId, {MediaKind? libraryKind}) async {
    final tags = FnTVPlaybackService.object(await transport.get('/v/api/v1/tag/list'));
    final genreNames = await library.genreNames();
    final values = <String, List<MediaFilterValue>>{};
    final fields = <String, (String, String)>{
      'genre': ('genres', t.libraries.filterCategories.genre),
      'resolution': ('resolutions', t.fntv.filters.resolution),
      'color_range': ('color_range', t.fntv.filters.dynamicRange),
      'audio_type': ('audio_type', t.fntv.filters.audio),
      'locate': ('locate', t.fntv.filters.region),
      'decade': ('decades', t.fntv.filters.decade),
      'recognition_status': ('recognition_status', t.fntv.filters.recognition),
    };
    final filters = <MediaFilter>[];
    for (final entry in fields.entries) {
      final raw = tags[entry.value.$1];
      if (raw is! List) continue;
      values[entry.key] = [
        for (final value in raw)
          MediaFilterValue(key: '$value', title: entry.key == 'genre' ? genreNames['$value'] ?? '$value' : '$value'),
      ];
      filters.add(
        MediaFilter(
          filter: entry.key,
          filterType: MediaFilterType.tag,
          key: entry.key,
          title: entry.value.$2,
          type: 'filter',
          operators: const [LibraryFilterOperator.is_],
          allowMultipleValues: false,
        ),
      );
    }
    values['watched'] = [
      MediaFilterValue(key: '0', title: t.fntv.filters.unwatched),
      MediaFilterValue(key: '1', title: t.fntv.filters.watched),
    ];
    filters.add(
      MediaFilter(
        filter: 'watched',
        filterType: MediaFilterType.tag,
        key: 'watched',
        title: t.fntv.filters.watched,
        type: 'filter',
        operators: const [LibraryFilterOperator.is_],
        allowMultipleValues: false,
      ),
    );
    return LibraryFilterResult(filters: filters, cachedValues: values);
  }

  @override
  Future<List<MediaSort>> fetchSortOptions(String libraryId, {String? libraryType}) async => [
    MediaSort(key: 'sort_title', title: t.fntv.sort.title),
    MediaSort(key: 'create_time', title: t.fntv.sort.added),
    MediaSort(key: 'release_date', title: t.fntv.sort.year),
    MediaSort(key: 'vote_average', title: t.fntv.sort.rating),
  ];
  @override
  Future<List<LibraryGenre>> fetchLibraryGenres(String libraryId, {required MediaKind libraryKind}) async {
    final filters = await fetchLibraryFiltersWithValues(libraryId, libraryKind: libraryKind);
    return [
      for (final value in filters.cachedValues['genre'] ?? <MediaFilterValue>[])
        LibraryGenre(title: value.title, filterValue: value.key),
    ];
  }

  // FN TV has no music, server playlists, editable collections or numeric
  // personal ratings. These neutral surfaces retain their true empty/unsupported
  // semantics instead of issuing MediaBrowser/Plex requests to an FN server.
  @override
  Future<List<MediaItem>> fetchArtistAlbums(MediaItem artist) async => const [];
  @override
  Future<List<ArtistDiscographyGroup>> fetchArtistDiscography(MediaItem artist) async => const [];
  @override
  Future<List<MediaItem>> fetchAlbumTracks(String albumId) async => const [];
  @override
  Future<List<MediaItem>> fetchInstantMix(String itemId, {int limit = 100}) async => const [];
  @override
  Future<Lyrics?> fetchLyrics(MediaItem track) async => null;
  @override
  Future<List<MediaHub>> fetchRelatedHubs(String id, {int count = 10}) async => const [];
  @override
  Future<List<MediaItem>> fetchExtras(String id) async => const [];
  @override
  Future<void> rate(MediaItem item, double rating) async =>
      throw UnsupportedError('FN TV has no numeric personal ratings');
  @override
  Future<LibraryPage<MediaPlaylist>> fetchPlaylistsPage({
    String playlistType = 'video',
    bool? smart,
    int? start,
    int? size,
    AbortController? abort,
  }) async => LibraryPage(items: const [], totalCount: 0);
  @override
  Future<MediaPlaylist?> fetchPlaylistMetadata(String id) async => null;
  @override
  Future<LibraryPage<MediaItem>> fetchPlaylistPage(String id, {int? start, int? size, AbortController? abort}) async =>
      LibraryPage(items: const [], totalCount: 0);
  @override
  Future<MediaPlaylist?> createPlaylist({required String title, required List<MediaItem> items}) async =>
      throw UnsupportedError('FN TV has no server playlists');
  @override
  Future<bool> addToPlaylist({required String playlistId, required List<MediaItem> items}) async =>
      throw UnsupportedError('FN TV has no server playlists');
  @override
  Future<bool> deletePlaylist(MediaPlaylist playlist) async => throw UnsupportedError('FN TV has no server playlists');
  @override
  Future<bool> movePlaylistItem({
    required String playlistId,
    required MediaItem item,
    required int newIndex,
    required MediaItem? afterItem,
  }) async => throw UnsupportedError('FN TV has no server playlists');
  @override
  Future<bool> removeFromPlaylist({required String playlistId, required MediaItem item}) async =>
      throw UnsupportedError('FN TV has no server playlists');
  @override
  Future<LibraryPage<MediaItem>> fetchCollectionsPage(
    String libraryId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async => LibraryPage(items: const [], totalCount: 0);
  @override
  Future<LibraryPage<MediaItem>> fetchCollectionPage(
    String collectionId, {
    int? start,
    int? size,
    AbortController? abort,
    String? libraryId,
    String? libraryTitle,
  }) async => LibraryPage(items: const [], totalCount: 0);
  @override
  Future<List<CollectionMembership>> fetchCollectionMemberships(Set<String> itemIds, {AbortController? abort}) async =>
      const [];
  @override
  Future<String?> createCollection({
    required String libraryId,
    required String title,
    required List<MediaItem> items,
    MediaKind? itemKind,
  }) async => throw UnsupportedError('FN TV has no editable collections');
  @override
  Future<bool> addToCollection({required String collectionId, required List<MediaItem> items}) async =>
      throw UnsupportedError('FN TV has no editable collections');
  @override
  Future<bool> removeFromCollection({required String collectionId, required MediaItem item}) async =>
      throw UnsupportedError('FN TV has no editable collections');
  @override
  Future<bool> deleteCollection(MediaItem collection) async =>
      throw UnsupportedError('FN TV has no editable collections');

  @override
  Future<void> closeGracefully({Duration drainTimeout = const Duration(seconds: 2)}) {
    _closed = true;
    return _closeFuture ??= Future.wait([
      playback.close(),
      liveTv.close(),
    ]).then<void>((_) {}).whenComplete(transport.close).timeout(drainTimeout, onTimeout: transport.close);
  }

  @override
  void close() =>
      unawaited(closeGracefully().catchError((Object error) => appLogger.w('FN TV cleanup failed', error: error)));
}
