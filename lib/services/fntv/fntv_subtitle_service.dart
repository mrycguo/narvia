import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;

import '../../media/external_subtitle_support.dart';
import '../../utils/media_server_http_client.dart';
import 'fntv_library_service.dart';
import 'fntv_media_info_mapper.dart';
import 'fntv_playback_service.dart';
import 'fntv_transport.dart';

class FnTVNasEntry {
  const FnTVNasEntry({required this.path, required this.name, required this.isDirectory});
  final String path;
  final String name;
  final bool isDirectory;
}

class FnTVSubtitleService implements ExternalSubtitleSupport {
  FnTVSubtitleService({
    required this.transport,
    required this.mediaGuidForItem,
    Map<String, Map<String, dynamic>>? attached,
  }) : lastAttachedByMedia = attached ?? {};
  FnTVSubtitleService forMedia(String mediaGuid) => FnTVSubtitleService(
    transport: transport,
    mediaGuidForItem: (_) async => mediaGuid,
    attached: lastAttachedByMedia,
  );
  final FnTVTransport transport;
  final Future<String> Function(String itemId) mediaGuidForItem;
  final Map<String, Map<String, dynamic>> lastAttachedByMedia;
  static const extensions = {'ass', 'srt', 'vtt', 'sub', 'ssa', 'sup'};

  @override
  Future<List<ExternalSubtitleHit>> searchSubtitles(String itemId, {required String language, String? title}) async {
    final media = await mediaGuidForItem(itemId);
    final response = FnTVPlaybackService.object(
      await transport.post('/v/api/v1/subtitle/search', body: {'lan': language, 'media_guid': media}),
    );
    final rows = FnTVMediaInfoMapper.rows(response['subtitles']);
    final result = <ExternalSubtitleHit>[];
    for (final (index, row) in rows.indexed) {
      final name = FnTVMediaInfoMapper.string(row['filename']);
      if (title != null && title.isNotEmpty && !name.toLowerCase().contains(title.toLowerCase())) continue;
      final trim = FnTVMediaInfoMapper.string(row['trim_id']);
      if (trim.isEmpty) continue;
      result.add(
        ExternalSubtitleHit(
          id: index,
          key: base64UrlEncode(utf8.encode(jsonEncode([media, trim]))),
          title: name,
          displayTitle: name,
          codec: FnTVMediaInfoMapper.string(row['format']),
          language: language,
          languageCode: language,
          providerTitle: FnTVMediaInfoMapper.string(row['source'] ?? row['Source']),
          downloaded: FnTVMediaInfoMapper.number(row['download']) == 1,
        ),
      );
    }
    return result;
  }

  @override
  Future<bool> downloadSubtitle(
    String itemId, {
    required String key,
    required String codec,
    required String language,
    required bool hearingImpaired,
    required bool forced,
    required String providerTitle,
  }) async {
    final decoded = jsonDecode(utf8.decode(base64Url.decode(key)));
    if (decoded is! List || decoded.length != 2 || decoded.any((value) => value is! String || value.isEmpty)) {
      throw const FormatException('Invalid FN TV subtitle selection');
    }
    if (await mediaGuidForItem(itemId) != decoded[0]) throw StateError('The selected FN TV media version has changed');
    await download(mediaGuid: decoded[0] as String, trimId: decoded[1] as String);
    return true;
  }

  Future<Map<String, dynamic>> download({required String mediaGuid, required String trimId}) async {
    final attached = FnTVPlaybackService.object(
      await transport.post(
        '/v/api/v1/subtitle/download',
        body: {'media_guid': mediaGuid, 'trim_id': trimId, 'sync_download': 1},
      ),
    );
    lastAttachedByMedia[mediaGuid] = attached;
    return attached;
  }

  Future<void> downloadSimilar({required String mediaGuid, required String subtitleGuid}) async {
    await transport.post(
      '/v/api/v1/subtitle/predownload',
      body: {'media_guid': mediaGuid, 'subtitle_guid': subtitleGuid},
    );
  }

  Future<void> deleteExternal(String subtitleGuid) async {
    await transport.delete('/v/api/v1/subtitle/del', body: {'subtitle_guid': subtitleGuid});
  }

  Future<List<FnTVNasEntry>> authorizedDirectories() async {
    final response = FnTVPlaybackService.object(await transport.get('/v/api/v1/server/getAppAuthorizedDir'));
    return [
      for (final row in FnTVLibraryService.rowsOf(response['authDirList']))
        if (row['path'] is String && path.posix.isAbsolute(row['path'] as String))
          FnTVNasEntry(
            path: path.posix.normalize(row['path'] as String),
            name: FnTVMediaInfoMapper.string(row['comment']).isNotEmpty
                ? row['comment'] as String
                : row['path'] as String,
            isDirectory: true,
          ),
    ];
  }

  static bool _within(String root, String file) => root == file || path.posix.isWithin(root, file);
  Future<void> _requireAuthorized(List<String> paths) async {
    final roots = await authorizedDirectories();
    if (paths.any(
      (file) => !path.posix.isAbsolute(file) || !roots.any((root) => _within(root.path, path.posix.normalize(file))),
    )) {
      throw ArgumentError('The selected path is outside FN TV authorized directories');
    }
  }

  Future<List<FnTVNasEntry>> listDirectory(String directory, {AbortController? abort}) async {
    final parent = path.posix.normalize(directory);
    await _requireAuthorized([parent]);
    final response = await transport.post('/v/api/v1/server/path', body: {'path': parent}, abort: abort);
    final result = <FnTVNasEntry>[];
    for (final row in FnTVLibraryService.rowsOf(response)) {
      final name = FnTVMediaInfoMapper.string(row['filename']);
      if (name.isEmpty || name == '.' || name == '..') continue;
      final file = path.posix.normalize(path.posix.join(parent, name));
      if (!_within(parent, file)) continue;
      final directory = row['is_dir'] == true || row['is_dir'] == 1 || row['isDir'] == true;
      if (directory || extensions.contains(path.posix.extension(name).replaceFirst('.', '').toLowerCase())) {
        result.add(FnTVNasEntry(path: file, name: path.posix.basename(file), isDirectory: directory));
      }
    }
    result.sort(
      (a, b) => a.isDirectory != b.isDirectory
          ? a.isDirectory
                ? -1
                : 1
          : a.name.compareTo(b.name),
    );
    return result;
  }

  Future<Map<String, dynamic>> associateFiles({required String mediaGuid, required List<String> files}) async {
    if (files.isEmpty ||
        files.length > 20 ||
        files.any((file) => !extensions.contains(path.posix.extension(file).replaceFirst('.', '').toLowerCase()))) {
      throw ArgumentError('Select between one and twenty subtitle files');
    }
    await _requireAuthorized(files);
    final attached = FnTVPlaybackService.object(
      await transport.put('/v/api/v1/subtitle/mark', body: {'media_guid': mediaGuid, 'filepaths': files}),
    );
    lastAttachedByMedia[mediaGuid] = attached;
    return attached;
  }

  Future<Map<String, dynamic>> upload({
    required String mediaGuid,
    required String filename,
    required Stream<List<int>> bytes,
    required int length,
    AbortController? abort,
  }) async {
    if (length <= 0 || !extensions.contains(path.extension(filename).replaceFirst('.', '').toLowerCase())) {
      throw ArgumentError('Select a supported subtitle file');
    }
    final file = http.MultipartFile('file', bytes, length, filename: path.basename(filename));
    final attached = FnTVPlaybackService.object(
      await transport.upload('/v/api/v1/subtitle/upload/${Uri.encodeComponent(mediaGuid)}', file: file, abort: abort),
    );
    lastAttachedByMedia[mediaGuid] = attached;
    return attached;
  }
}
