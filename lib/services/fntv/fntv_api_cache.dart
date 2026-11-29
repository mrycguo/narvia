import 'dart:convert';

import 'package:drift/drift.dart';

import '../../database/app_database.dart';
import '../../media/ids.dart';
import '../../media/media_backend.dart';
import '../../media/media_item.dart';
import '../../utils/global_key_utils.dart';
import '../api_cache.dart';

/// FN TV caches neutral, credential-free metadata under the exact server/user
/// scope. It never resolves an ambiguous bare NAS ID to an arbitrary account.
class FnTVApiCache extends ApiCache {
  FnTVApiCache._(super.db);

  static final _singleton = ApiCacheSingleton<FnTVApiCache>(const {MediaBackend.fntv}, 'FnTVApiCache');
  static FnTVApiCache get instance => _singleton.instance;
  static void initialize(AppDatabase database) => _singleton.install(FnTVApiCache._(database));

  static String itemEndpoint(String itemId) => '/fntv/items/${Uri.encodeComponent(itemId)}';

  Future<void> putMetadata(ServerId scope, MediaItem item) async {
    if (item.backend != MediaBackend.fntv || item.serverId != scope) {
      throw ArgumentError('FN TV metadata must belong to its exact account cache scope');
    }
    final previous = await getMetadata(scope, item.id);
    // Browse rows omit optional detail sections. Preserve an already-fetched
    // cast/taxonomy when those thin rows refresh progress or artwork.
    final merged = previous == null
        ? item
        : item.copyWith(
            roles: item.roles ?? previous.roles,
            directors: item.directors ?? previous.directors,
            writers: item.writers ?? previous.writers,
            genres: item.genres ?? previous.genres,
          );
    await put(scope, itemEndpoint(item.id), {'item': merged.toJson()});
  }

  @override
  Future<MediaItem?> getMetadata(ServerId serverId, String itemId) async {
    final data = await get(serverId, itemEndpoint(itemId));
    final raw = data?['item'];
    if (raw is! Map<String, dynamic>) return null;
    try {
      final item = MediaItem.fromJson(raw);
      return item.backend == MediaBackend.fntv && item.serverId == serverId ? item : null;
    } on Object {
      return null;
    }
  }

  @override
  Future<void> pinForOffline(ServerId serverId, String itemId) => pin(serverId, itemEndpoint(itemId));

  @override
  Future<void> deleteForItem(ServerId serverId, String itemId) async {
    final key = '$serverId:${itemEndpoint(itemId)}';
    await (database.delete(database.apiCache)..where((row) => row.cacheKey.equals(key))).go();
  }

  @override
  Future<void> applyWatchState({
    required ServerId serverId,
    required String itemId,
    required bool isWatched,
    int? viewOffsetMs,
    int? lastViewedAt,
    int? viewedLeafCount,
  }) async {
    final item = await getMetadata(serverId, itemId);
    if (item == null) return;
    final updated = item
        .withWatchedFlag(isWatched)
        .copyWith(
          viewOffsetMs: viewOffsetMs ?? 0,
          lastViewedAt: lastViewedAt ?? item.lastViewedAt,
          viewedLeafCount: viewedLeafCount ?? item.withWatchedFlag(isWatched).viewedLeafCount,
        );
    await putMetadata(serverId, updated);
  }

  @override
  Future<Map<String, MediaItem>> getAllPinnedMetadata({Set<ServerId>? cacheServerIds}) async {
    final rows = await (database.select(
      database.apiCache,
    )..where((row) => row.pinned.equals(true) & row.cacheKey.like('%:/fntv/items/%'))).get();
    final items = <String, MediaItem>{};
    for (final row in rows) {
      final split = row.cacheKey.indexOf(':/fntv/items/');
      if (split < 1) continue;
      final scope = ServerId(row.cacheKey.substring(0, split));
      if (cacheServerIds != null && !cacheServerIds.contains(scope)) continue;
      try {
        final data = jsonDecode(row.data) as Map<String, dynamic>;
        final item = MediaItem.fromJson(data['item'] as Map<String, dynamic>);
        if (item.backend != MediaBackend.fntv || item.serverId != scope) continue;
        items[buildGlobalKey(scope, item.id)] = item;
      } on Object {
        // A malformed row must not hide valid media owned by another scope.
      }
    }
    return items;
  }
}
