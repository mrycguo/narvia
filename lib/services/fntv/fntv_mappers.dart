import 'dart:convert';

import '../../connection/connection.dart';
import '../../media/media_backend.dart';
import '../../media/media_item.dart';
import '../../media/media_kind.dart';
import '../../media/media_library.dart';

/// Maps only persistent metadata. Playback URLs, cookies and token-bearing
/// server responses never enter a MediaItem's raw cache payload.
abstract final class FnTVMappers {
  static int? integer(Object? value) => value is num ? value.toInt() : int.tryParse(value?.toString() ?? '');
  static String? text(Object? value) => value is String && value.trim().isNotEmpty ? value.trim() : null;

  static MediaKind kind(Object? value) => switch (value) {
    'Movie' => MediaKind.movie,
    'TV' => MediaKind.show,
    'Season' => MediaKind.season,
    'Episode' => MediaKind.episode,
    'Directory' => MediaKind.folder,
    'Video' || 'LiveChannel' => MediaKind.clip,
    _ => MediaKind.unknown,
  };

  static String wireKind(MediaKind value) => switch (value) {
    MediaKind.movie => 'Movie',
    MediaKind.show => 'TV',
    MediaKind.season => 'Season',
    MediaKind.episode => 'Episode',
    MediaKind.folder => 'Directory',
    MediaKind.clip => 'Video',
    _ => throw ArgumentError.value(value, 'kind', 'FN TV does not expose this media kind'),
  };

  static String? imagePath(Object? value) {
    if (value is List) {
      for (final entry in value) {
        final image = imagePath(entry);
        if (image != null) return image;
      }
      return null;
    }
    var path = text(value);
    if (path == null) return null;
    if (path.startsWith('[')) {
      try {
        return imagePath(jsonDecode(path));
      } on FormatException {
        return null;
      }
    }
    final uri = Uri.tryParse(path);
    if (uri == null || uri.userInfo.isNotEmpty) return null;
    const credentials = {'token', 'access_token', 'api_key', 'authorization', 'cookie', 'signature', 'sign', 'expires'};
    if (uri.queryParameters.keys.any((key) => credentials.contains(key.toLowerCase()))) return null;
    if (uri.hasScheme) return const {'http', 'https'}.contains(uri.scheme) ? path : null;
    if (path.startsWith('v/api/v1/sys/img')) path = '/$path';
    if (path.startsWith('/v/api/v1/sys/img')) return path;
    return '/v/api/v1/sys/img${path.startsWith('/') ? path : '/$path'}';
  }

  static MediaLibrary library(Map<String, dynamic> row, FnTVConnection connection) {
    final id = text(row['guid']);
    if (id == null) throw const FormatException('FN TV library has no GUID');
    final category = text(row['category']);
    final libraryKind = switch (category) {
      'Movie' => MediaKind.movie,
      'TV' => MediaKind.show,
      _ => MediaKind.unknown,
    };
    return MediaLibrary(
      id: id,
      backend: MediaBackend.fntv,
      title: text(row['title']) ?? id,
      kind: libraryKind,
      defaultBrowseKinds: category == 'IPTV' ? const [MediaKind.clip] : const [],
      serverId: connection.scopedServerId,
      serverName: connection.serverName,
    );
  }

  static MediaItem item(
    Map<String, dynamic> row,
    FnTVConnection connection, {
    String? libraryId,
    String? libraryTitle,
    String? seriesId,
    String? seriesTitle,
    String? seasonId,
  }) {
    final id = text(row['guid']);
    if (id == null) throw const FormatException('FN TV media item has no GUID');
    final itemKind = kind(row['type']);
    final date = text(row['release_date']) ?? text(row['air_date']) ?? text(row['first_air_date']);
    final year = date != null && date.length >= 4 ? int.tryParse(date.substring(0, 4)) : null;
    final posters = row['poster_list'];
    final poster =
        imagePath(row['poster']) ??
        imagePath(row['posters']) ??
        (posters is List && posters.isNotEmpty ? imagePath(posters.first) : null);
    final watched = integer(row['is_watched'] ?? row['watched']) ?? 0;
    final duration = integer(row['duration']);
    final position = integer(row['ts'] ?? row['watched_ts']);
    return MediaItem.fntv(
      id: id,
      guid: text(row['trim_id']),
      kind: itemKind,
      title: text(row['title']) ?? text(row['file_name']) ?? text(row['base_name']) ?? id,
      titleSort: text(row['sort_title']),
      originalTitle: text(row['original_title']),
      summary: text(row['overview']),
      year: year,
      originallyAvailableAt: date,
      contentRating: text(row['content_ratings']),
      thumbPath: poster,
      artPath: imagePath(row['backdrops']),
      clearLogoPath: imagePath(row['logos']),
      durationMs: duration == null ? null : duration * 1000,
      viewOffsetMs: position == null ? null : position * 1000,
      viewCount: watched == 1 ? 1 : 0,
      isFavorite: integer(row['is_favorite']) == 1,
      rating: double.tryParse(row['vote_average']?.toString() ?? ''),
      parentId: itemKind == MediaKind.episode ? seasonId ?? text(row['parent_guid']) : text(row['parent_guid']),
      parentTitle: text(row['parent_title']),
      grandparentId: itemKind == MediaKind.episode ? seriesId ?? text(row['grand_guid']) : null,
      grandparentTitle: itemKind == MediaKind.episode ? seriesTitle ?? text(row['tv_title']) : null,
      parentIndex: itemKind == MediaKind.episode ? integer(row['season_number']) : null,
      index: switch (itemKind) {
        MediaKind.season => integer(row['season_number']),
        MediaKind.episode => integer(row['episode_number']),
        _ => null,
      },
      leafCount: itemKind.usesLeafWatchCounts
          ? integer(row['local_number_of_episodes'] ?? row['number_of_item'])
          : null,
      childCount: itemKind == MediaKind.show
          ? integer(row['local_number_of_seasons'])
          : integer(row['local_number_of_episodes'] ?? row['number_of_item']),
      libraryId: libraryId ?? text(row['ancestor_guid']),
      libraryTitle: libraryTitle ?? text(row['ancestor_name']),
      serverId: connection.scopedServerId,
      serverName: connection.serverName,
      raw: {
        'fntvType': row['type'],
        for (final key in [
          'imdb_id',
          'tmdb_id',
          'douban_id',
          'trim_id',
          'play_item_guid',
          'can_play',
          'ancestor_category',
          'genres',
        ])
          if (row[key] is String || row[key] is num || row[key] is bool) key: row[key],
        if (row['genres'] is List) 'genres': (row['genres'] as List).whereType<num>().map((id) => id.toInt()).toList(),
      },
    );
  }
}
