import '../../connection/connection.dart';
import '../../exceptions/media_server_exceptions.dart';
import '../../media/library_query.dart';
import '../../media/ids.dart';
import '../../media/media_item.dart';
import '../../media/media_library.dart';
import '../../media/media_kind.dart';
import '../../media/media_role.dart';
import '../../utils/app_logger.dart';
import '../../utils/media_server_http_client.dart';
import 'fntv_api_cache.dart';
import 'fntv_mappers.dart';
import 'fntv_transport.dart';

/// Library and hierarchy operations on the FN TV protocol. All item mapping
/// carries the immutable account scope from its authenticated connection.
class FnTVLibraryService {
  FnTVLibraryService({required this.connection, required this.transport, this.cache});
  final FnTVConnection connection;
  final FnTVTransport transport;
  final FnTVApiCache? cache;
  final Map<String, String> libraryCategories = {};
  Future<Map<String, String>>? _genreNames;

  Future<List<MediaLibrary>> fetchLibraries() async {
    final rows = rowsOf(await transport.get('/v/api/v1/mediadb/list'));
    libraryCategories
      ..clear()
      ..addEntries(rows.map((row) => MapEntry(row['guid'] as String, row['category']?.toString() ?? '')));
    return rows.map((row) => FnTVMappers.library(row, connection)).toList();
  }

  Future<Map<String, int>> fetchStatistics() async {
    final value = await transport.get('/v/api/v1/mediadb/sum');
    if (value is! Map<String, dynamic>) throw const FormatException('FN TV library statistics have an invalid shape');
    return {for (final entry in value.entries) entry.key: ?FnTVMappers.integer(entry.value)};
  }

  /// Arbitrary offset windows are assembled from fixed-size server pages.
  /// A request crossing a page boundary fetches both pages and crops once.
  Future<LibraryPage<MediaItem>> fetchPage(
    String libraryId, {
    required LibraryQuery query,
    String? parentId,
    bool favorites = false,
    AbortController? abort,
  }) async {
    if (query.offset < 0 || query.limit < 0) throw ArgumentError('FN TV page bounds must be nonnegative');
    const pageSize = 50;
    var page = query.offset ~/ pageSize + 1;
    var skip = query.offset % pageSize;
    var total = 0;
    final items = <MediaItem>[];
    final tags = _tags(query);
    if (libraryCategories[libraryId] == 'IPTV') tags['type'] = ['LiveChannel'];
    final favoriteFilter = query.filters.where((filter) => filter.field == 'favorite');
    final endpoint =
        favorites || favoriteFilter.any((filter) => filter.values.contains('1') || filter.values.contains('true'))
        ? '/v/api/v1/favorite/list'
        : '/v/api/v1/item/list';
    do {
      abort?.throwIfAborted();
      final result = await transport.post(
        endpoint,
        body: {
          'ancestor_guid': parentId == null && libraryId.isNotEmpty ? libraryId : null,
          'parent_guid': parentId,
          'exclude_grouped_video': parentId == null ? 1 : 0,
          'sort_column': query.sort?.field ?? 'create_time',
          'sort_type': query.sort?.direction == LibrarySortDirection.ascending ? 'ASC' : 'DESC',
          'page_size': pageSize,
          'page': page,
          'tags': tags,
        },
        abort: abort,
      );
      if (result is! Map<String, dynamic>) throw const FormatException('FN TV item page has an invalid shape');
      total = FnTVMappers.integer(result['total']) ?? 0;
      final rows = rowsOf(result['list']);
      for (final row in rows.skip(skip)) {
        abort?.throwIfAborted();
        if (items.length >= query.limit) break;
        final item = FnTVMappers.item(
          row,
          connection,
          libraryId: libraryId.isEmpty ? null : libraryId,
          libraryTitle: FnTVMappers.text(result['mdb_name']),
        );
        items.add(item);
        await _cache(item);
      }
      abort?.throwIfAborted();
      skip = 0;
      if (rows.isEmpty || page * pageSize >= total) break;
      page++;
    } while (items.length < query.limit);
    return LibraryPage(items: items, totalCount: total, offset: query.offset);
  }

  Future<MediaItem> fetchItem(String id, {AbortController? abort}) async {
    final value = await transport.get('/v/api/v1/item/${Uri.encodeComponent(id)}', abort: abort);
    if (value is! Map<String, dynamic>) throw const FormatException('FN TV item detail has an invalid shape');
    var item = FnTVMappers.item(value, connection);
    if (const {MediaKind.movie, MediaKind.show, MediaKind.season, MediaKind.episode}.contains(item.kind)) {
      item = await _withDetailMetadata(item, value, abort: abort);
    }
    await _cache(item);
    abort?.throwIfAborted();
    return item;
  }

  Future<Map<String, String>> genreNames() => _genreNames ??= () async {
    try {
      final rows = rowsOf(await transport.get('/v/api/v1/tag/genres'));
      return {
        for (final row in rows)
          if (row['id'] != null && FnTVMappers.text(row['value']) != null)
            '${row['id']}': FnTVMappers.text(row['value'])!,
      };
    } catch (_) {
      _genreNames = null;
      rethrow;
    }
  }();

  Future<MediaItem> _withDetailMetadata(MediaItem item, Map<String, dynamic> row, {AbortController? abort}) async {
    // Each optional section fails independently: a missing taxonomy must not
    // hide cast, and an unavailable cast endpoint must not prevent playback.
    final sections = await Future.wait([
      () async {
        try {
          final value = await transport.post(
            '/v/api/v1/person/list/${Uri.encodeComponent(item.id)}',
            body: const <String, dynamic>{},
            abort: abort,
          );
          return rowsOf(value is Map ? value['list'] : value);
        } catch (error) {
          abort?.throwIfAborted();
          appLogger.d('FN TV cast unavailable', error: error.runtimeType);
          return null;
        }
      }(),
      () async {
        try {
          return await genreNames();
        } catch (error) {
          abort?.throwIfAborted();
          appLogger.d('FN TV genres unavailable', error: error.runtimeType);
          return null;
        }
      }(),
    ]);
    abort?.throwIfAborted();
    final people = sections[0] as List<Map<String, dynamic>>?;
    final genres = sections[1] as Map<String, String>?;
    final credits = people?.toList();
    credits?.sort((a, b) => (FnTVMappers.integer(a['order']) ?? 0).compareTo(FnTVMappers.integer(b['order']) ?? 0));
    MediaItem? previous;
    if (people == null || genres == null) {
      try {
        previous = await cache?.getMetadata(ServerId(connection.scopedServerId), item.id);
      } catch (error) {
        appLogger.d('FN TV cached detail unavailable', error: error.runtimeType);
      }
    }
    abort?.throwIfAborted();
    String? name(Map<String, dynamic> person) =>
        FnTVMappers.text(person['name']) ?? FnTVMappers.text(person['original_name']);
    return item.copyWith(
      roles: credits == null
          ? previous?.roles
          : [
              for (final person in credits)
                if (person['job'] == 'Actor' && name(person) != null && FnTVMappers.text(person['person_guid']) != null)
                  MediaRole(
                    id: FnTVMappers.text(person['person_guid']),
                    tag: name(person)!,
                    role: FnTVMappers.text(person['role']),
                    thumbPath: FnTVMappers.imagePath(person['profile_path']),
                  ),
            ],
      directors: credits == null
          ? previous?.directors
          : {
              for (final person in credits)
                if (person['job'] == 'Director' && name(person) != null) name(person)!,
            }.toList(),
      writers: credits == null
          ? previous?.writers
          : {
              for (final person in credits)
                if (const {'Screenplay', 'Writer'}.contains(person['job']) && name(person) != null) name(person)!,
            }.toList(),
      genres: genres == null
          ? previous?.genres
          : [
              for (final id in row['genres'] is List ? row['genres'] as List : const [])
                if (genres['$id'] != null) genres['$id']!,
            ],
    );
  }

  Future<List<MediaItem>> fetchSeasons(String seriesId, {AbortController? abort}) async {
    final value = await transport.get('/v/api/v1/season/list/${Uri.encodeComponent(seriesId)}', abort: abort);
    final items = rowsOf(value).map((row) => FnTVMappers.item(row, connection, seriesId: seriesId)).toList();
    for (final item in items) {
      abort?.throwIfAborted();
      await _cache(item);
    }
    return items;
  }

  Future<List<MediaItem>> fetchEpisodes(
    String seasonId, {
    String? seriesId,
    String? seriesTitle,
    AbortController? abort,
  }) async {
    final value = await transport.get('/v/api/v1/episode/list/${Uri.encodeComponent(seasonId)}', abort: abort);
    final items = rowsOf(value)
        .map(
          (row) => FnTVMappers.item(row, connection, seasonId: seasonId, seriesId: seriesId, seriesTitle: seriesTitle),
        )
        .toList();
    for (final item in items) {
      abort?.throwIfAborted();
      await _cache(item);
    }
    return items;
  }

  Future<List<MediaItem>> search(String query, {AbortController? abort}) async {
    final rows = rowsOf(await transport.get('/v/api/v1/search/list', query: {'q': query}, abort: abort));
    return rows.where((row) => row['type'] != 'Person').map((row) => FnTVMappers.item(row, connection)).toList();
  }

  Future<List<MediaItem>> continueWatching({
    int? count,
    Set<String> excludedLibraryIds = const {},
    AbortController? abort,
  }) async {
    final rows = rowsOf(await transport.get('/v/api/v1/play/list', abort: abort));
    final items = rows
        .map((row) => FnTVMappers.item(row, connection))
        .where((item) => !excludedLibraryIds.contains(item.libraryId))
        .take(count ?? rows.length)
        .toList();

    // FN play/list has only posters. Resolve artwork without cast/taxonomy or
    // overwriting fresh progress with detail data. Bound fan-out to four workers
    // and share ancestor requests among episodes in this refresh.
    final details = <String, Future<MediaItem?>>{};
    Future<MediaItem?> artwork(String id) => details.putIfAbsent(id, () async {
      try {
        final cached = await cache?.getMetadata(ServerId(connection.scopedServerId), id);
        if (cached != null && cached.heroBackdropPaths.isNotEmpty) return cached;
        final value = await transport.get('/v/api/v1/item/${Uri.encodeComponent(id)}', abort: abort);
        if (value is! Map<String, dynamic>) return null;
        final item = FnTVMappers.item(value, connection);
        await _cache(item);
        return item;
      } catch (error) {
        abort?.throwIfAborted();
        appLogger.d('FN TV resume artwork unavailable', error: error.runtimeType);
        return null;
      }
    });
    var next = 0;
    await Future.wait(
      List.generate(items.length < 4 ? items.length : 4, (_) async {
        while (next < items.length) {
          abort?.throwIfAborted();
          final index = next++;
          final item = items[index];
          if (item.heroBackdropPaths.isNotEmpty) continue;
          final detail = await artwork(item.id);
          MediaItem? ancestor;
          if (item.kind == MediaKind.episode || item.kind == MediaKind.season) {
            final parentId = detail?.grandparentId ?? item.grandparentId ?? detail?.parentId ?? item.parentId;
            if (parentId != null && parentId != item.id) {
              ancestor = await artwork(parentId);
              if (ancestor?.kind == MediaKind.season &&
                  ancestor?.parentId != null &&
                  ancestor!.parentId != parentId &&
                  ancestor.parentId != item.id) {
                ancestor = await artwork(ancestor.parentId!);
              }
            }
          }
          items[index] = item.copyWith(
            thumbPath: item.thumbPath ?? detail?.thumbPath,
            artPath: detail?.artPath ?? ancestor?.artPath ?? item.thumbPath ?? detail?.thumbPath,
            backdropPaths: detail?.backdropPaths,
            grandparentArtPath: ancestor?.artPath,
            grandparentBackdropPaths: ancestor?.backdropPaths,
            grandparentThumbPath: ancestor?.thumbPath ?? detail?.grandparentThumbPath,
            grandparentId: item.grandparentId ?? (ancestor?.kind == MediaKind.show ? ancestor?.id : null),
            clearLogoPath: detail?.clearLogoPath ?? ancestor?.clearLogoPath,
          );
          if (detail != null) {
            // Artwork hydration must not roll persisted resume state back to
            // an older detail response either.
            await _cache(
              detail.copyWith(
                viewOffsetMs: item.viewOffsetMs,
                durationMs: item.durationMs ?? detail.durationMs,
                viewCount: item.viewCount,
                isFavorite: item.isFavorite,
              ),
            );
          }
        }
      }),
    );
    abort?.throwIfAborted();
    return items;
  }

  static List<Map<String, dynamic>> rowsOf(Object? value) {
    if (value == null) return const [];
    if (value is! List || value.any((row) => row is! Map<String, dynamic>)) {
      throw const FormatException('FN TV list response has an invalid shape');
    }
    return value.cast<Map<String, dynamic>>();
  }

  static Map<String, Object?> _tags(LibraryQuery query) {
    final kinds = query.includeKinds.isNotEmpty ? query.includeKinds : [if (query.kind != null) query.kind!];
    final tags = <String, Object?>{
      'type': kinds.isEmpty ? ['Movie', 'TV', 'Directory', 'Video'] : kinds.map(FnTVMappers.wireKind).toList(),
    };
    for (final filter in query.filters) {
      if (filter.values.isEmpty || filter.field == 'favorite') continue;
      if (filter.field == 'type') {
        tags['type'] = filter.values;
        continue;
      }
      if (filter.values.length != 1) throw ArgumentError('FN TV attribute filters require one value per field');
      if (filter.op != LibraryFilterOperator.is_) throw ArgumentError('Unsupported FN TV filter operator');
      final value = filter.values.single;
      switch (filter.field) {
        case 'genre':
        case 'genres':
          tags['genres'] = int.parse(value);
        case 'unwatched':
          tags['watched'] = value == '1' || value == 'true' ? '0' : '1';
        case 'resolution':
        case 'color_range':
        case 'locate':
        case 'decade':
        case 'recognition_status':
        case 'watched':
        case 'audio_type':
          tags[filter.field] = value;
        default:
          throw ArgumentError.value(filter.field, 'filter', 'Unsupported FN TV attribute filter');
      }
    }
    return tags;
  }

  Future<void> _cache(MediaItem item) async {
    final store = cache;
    if (store == null) return;
    try {
      await store.putMetadata(ServerId(connection.scopedServerId), item);
    } catch (error) {
      if (error is MediaServerHttpException && error.isCancellation) rethrow;
      appLogger.w('FN TV metadata cache write failed', error: error);
    }
  }
}
