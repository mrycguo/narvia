import 'dart:convert';

import '../../exceptions/media_server_exceptions.dart';
import '../../media/library_query.dart';
import 'fntv_transport.dart';

/// FN's Web-compatible browse value. Unknown fields survive an edit so a
/// newer server's settings are not erased by this client.
class FnTVBrowsePreferences {
  const FnTVBrowsePreferences(this.values);
  final Map<String, dynamic> values;

  LibrarySort? get sort {
    final field = values['sort_field'];
    if (field is! String || !const {'sort_title', 'create_time', 'release_date', 'vote_average'}.contains(field)) {
      return null;
    }
    return LibrarySort(
      field: field,
      direction: values['sort_type'] == 'DESC' ? LibrarySortDirection.descending : LibrarySortDirection.ascending,
    );
  }

  String? get viewType {
    final value = values['view_type'];
    return const {'vertical_poster', 'horizontal_poster', 'list'}.contains(value) ? value as String : null;
  }
}

/// One instance belongs to one authenticated FnTVClient; no shared user cache.
class FnTVBrowsePreferencesService {
  FnTVBrowsePreferencesService(this.transport);
  final FnTVTransport transport;
  final Map<String, Future<void>> _writes = {};

  Map<String, dynamic> _scope(String? libraryId, String? itemId) => {
    'key': libraryId == null ? 'iptv:list:setting' : 'mdb:list:setting',
    'mdb_guid': ?libraryId,
    'item_guid': ?itemId,
  };

  Future<FnTVBrowsePreferences?> read({String? libraryId, String? itemId}) async {
    try {
      final data = await transport.post('/v/api/v1/user/getData', body: _scope(libraryId, itemId));
      final raw = data is Map ? data['value'] : null;
      if (raw == null || raw == '') return null;
      final value = raw is String ? jsonDecode(raw) : null;
      if (value is! Map<String, dynamic>) throw const FormatException('FN TV browse preferences must be a JSON object');
      return FnTVBrowsePreferences(Map.unmodifiable(value));
    } on FnTVApiException catch (error) {
      if (error.code == -6) return null;
      rethrow;
    }
  }

  /// Serialize edits within a scope and merge the fresh remote value. Layout
  /// and sort changes cannot overwrite each other or another folder.
  Future<void> update({String? libraryId, String? itemId, LibrarySort? sort, String? viewType}) {
    if (viewType != null && !const {'vertical_poster', 'horizontal_poster', 'list'}.contains(viewType)) {
      return Future.error(ArgumentError.value(viewType, 'viewType'));
    }
    final scope = _scope(libraryId, itemId);
    final key = jsonEncode(scope);
    final previous = _writes[key] ?? Future<void>.value();
    final result = previous.then((_) async {
      final existing = await read(libraryId: libraryId, itemId: itemId);
      await transport.post(
        '/v/api/v1/user/setData',
        body: {
          ...scope,
          'value': jsonEncode({
            ...?existing?.values,
            if (sort != null) 'sort_field': sort.field,
            if (sort != null) 'sort_type': sort.direction == LibrarySortDirection.descending ? 'DESC' : 'ASC',
            'view_type': ?viewType,
          }),
        },
      );
    });
    // A failed edit is returned to its caller but does not poison later edits.
    final settled = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _writes[key] = settled;
    settled.then((_) {
      if (identical(_writes[key], settled)) _writes.remove(key);
    });
    return result;
  }
}
