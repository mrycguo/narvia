import 'dart:convert';

import '../../exceptions/media_server_exceptions.dart';
import '../../models/transcode_quality_preset.dart';
import 'fntv_media_info_mapper.dart';

/// A session-only route. CDN URLs and provider credentials never enter the
/// persistent media cache or the reusable NAS transport's default headers.
class FnTVSourceRoute {
  const FnTVSourceRoute({
    required this.url,
    this.headers = const {},
    this.qualityIndex,
    this.audioIndex,
    this.quarkRange = false,
    this.resolution,
    this.bitrate,
  });
  final String url;
  final Map<String, String> headers;
  final int? qualityIndex;
  final int? audioIndex;
  final bool quarkRange;
  final String? resolution;
  final int? bitrate;

  static FnTVSourceRoute resolve({
    required String baseUrl,
    required String mediaGuid,
    required Map<String, dynamic> stream,
    required TranscodeQualityPreset preset,
    int? audioIndex,
    int? nowSeconds,
  }) {
    final base = baseUrl.replaceFirst(RegExp(r'/+$'), '');
    final range = '$base/v/api/v1/media/range/${Uri.encodeComponent(mediaGuid)}';
    final cloud = stream['cloud_storage_info'];
    final qualities = FnTVMediaInfoMapper.rows(stream['direct_link_qualities']);
    if (cloud is! Map || qualities.isEmpty) return FnTVSourceRoute(url: range);
    final provider = FnTVMediaInfoMapper.number(cloud['cloud_storage_type']);
    var index = 0;
    if (!preset.isOriginal) {
      final candidates =
          qualities.indexed.where((entry) {
            final bitrate = FnTVMediaInfoMapper.number(entry.$2['bitrate']);
            final height = _height(entry.$2['resolution']);
            return bitrate > 0 &&
                bitrate <= preset.videoBitrateKbps! * 1000 &&
                height != null &&
                height <= preset.resolutionHeight!;
          }).toList()..sort(
            (a, b) =>
                FnTVMediaInfoMapper.number(b.$2['bitrate']).compareTo(FnTVMediaInfoMapper.number(a.$2['bitrate'])),
          );
      // No advertised cloud version meets the requested ceiling: let the NAS
      // transcode instead of silently selecting the first (higher) quality.
      if (candidates.isEmpty) return FnTVSourceRoute(url: range);
      index = candidates.first.$1;
    }
    final quality = qualities[index];
    final raw = FnTVMediaInfoMapper.string(quality['url']);
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        (uri.userInfo.isNotEmpty && provider != 9001) ||
        !const {'http', 'https'}.contains(uri.scheme)) {
      throw const MediaServerUrlException('FN TV cloud media has no usable playback URL');
    }
    final expires = FnTVMediaInfoMapper.number(quality['expired_at']);
    final expired = expires > 0 && expires <= (nowSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000);
    final hls = quality['is_m3u8'] == true || quality['is_m3u8'] == 1 || uri.path.toLowerCase().endsWith('.m3u8');
    final rawHeaders = stream['header'] is Map
        ? Map<String, dynamic>.from(stream['header'] as Map)
        : <String, dynamic>{};
    final cdnHeaders = providerHeaders(rawHeaders);
    final nasHeaders = nasProxyHeaders(rawHeaders);
    var url = Uri.parse(range).replace(queryParameters: {'direct_link_quality_index': '$index'}).toString();
    var headers = nasHeaders;
    var quarkRange = false;
    if (!expired) {
      // Ali, 123 and STRM are already resolved by the NAS. 115 uses the NAS
      // playlist rewriter for HLS, carrying the selected audio-track index.
      if (const {2, 5, 9001}.contains(provider) || (provider == 3 && !hls)) {
        url = uri.toString();
        headers = cdnHeaders;
      } else if (provider == 3) {
        final original = audioIndex == null || audioIndex < 0
            ? uri
            : uri.replace(queryParameters: {...uri.queryParameters, 'audio_track': '$audioIndex'});
        url = Uri.parse(
          '$base/v/api/v1/wp/m3u8',
        ).replace(queryParameters: {'originalUrl': original.toString()}).toString();
      } else if (provider == 4 && !hls) {
        // The local range bridge consumes this flag, keeping its provider
        // request headers separate from NAS API credentials.
        url = uri.toString();
        headers = cdnHeaders;
        quarkRange = true;
      }
    }
    return FnTVSourceRoute(
      url: url,
      headers: headers,
      qualityIndex: index,
      audioIndex: audioIndex,
      quarkRange: quarkRange,
      resolution: FnTVMediaInfoMapper.string(quality['resolution']),
      bitrate: FnTVMediaInfoMapper.number(quality['bitrate']),
    );
  }

  static Map<String, String> nasProxyHeaders(Map<String, dynamic> raw) {
    final normalized = providerHeaders(raw);
    if (normalized.isEmpty) return const {};
    final safe = <String, Object>{};
    for (final entry in normalized.entries) {
      final original = raw.entries.where((row) => row.key.trim().toLowerCase() == entry.key).firstOrNull?.value;
      safe[entry.key] = original is Iterable ? [entry.value] : entry.value;
    }
    return {'X-Wp-Header': jsonEncode(safe)};
  }

  static int? _height(Object? value) => int.tryParse(RegExp(r'(\d{3,4})[pP]').firstMatch('$value')?.group(1) ?? '');

  static Map<String, String> providerHeaders(Map<String, dynamic> raw) {
    const excluded = {
      'authorization',
      'authx',
      'signx',
      'x-wp-header',
      'host',
      'connection',
      'content-length',
      'range',
      'if-range',
      'accept-encoding',
      'transfer-encoding',
      'proxy-authenticate',
      'proxy-authorization',
      'upgrade',
      'te',
      'trailer',
      'keep-alive',
    };
    final result = <String, String>{};
    for (final entry in raw.entries) {
      final name = entry.key.trim().toLowerCase();
      if (excluded.contains(name) ||
          name.startsWith('x-trim-') ||
          name.startsWith('x-fn-') ||
          name.startsWith('x-nas-') ||
          !RegExp(r"^[!#$%&'*+.^_`|~0-9a-z-]+$").hasMatch(name)) {
        continue;
      }
      final values = entry.value is Iterable ? entry.value as Iterable : [entry.value];
      var text = values
          .where((value) => value != null)
          .map((value) => '$value'.trim())
          .where((value) => value.isNotEmpty)
          .join(name == 'cookie' ? '; ' : ', ');
      if (text.contains('\r') || text.contains('\n')) continue;
      if (name == 'cookie') {
        text = text
            .split(';')
            .where(
              (cookie) => !const {
                'trim-mc-token',
                'mode',
                'os-access-code',
              }.contains(cookie.split('=').first.trim().toLowerCase()),
            )
            .join(';')
            .trim();
      }
      if (text.isNotEmpty) {
        result.update(name, (previous) => '$previous${name == 'cookie' ? '; ' : ', '}$text', ifAbsent: () => text);
      }
    }
    return Map.unmodifiable(result);
  }
}
