import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/models/transcode_quality_preset.dart';
import 'package:plezy/services/fntv/fntv_source_route.dart';

Map<String, dynamic> stream(int provider, {bool hls = false, int expiry = 0}) => {
  'cloud_storage_info': {'cloud_storage_type': provider},
  'header': {
    'User-Agent': ['Provider/1'],
    'Cookie': ['provider_session=grant', 'Trim-MC-token=nas-secret', 'os-access-code=nas-grant'],
    'Authorization': 'nas-secret',
  },
  'direct_link_qualities': [
    {
      'resolution': '1080p',
      'bitrate': 8000000,
      'url': 'https://cdn.test/media.${hls ? 'm3u8' : 'mkv'}?signed=value',
      'is_m3u8': hls,
      'expired_at': expiry,
    },
    {'resolution': '720p', 'bitrate': 2000000, 'url': 'https://cdn.test/720.${hls ? 'm3u8' : 'mkv'}', 'is_m3u8': hls},
  ],
};
FnTVSourceRoute route(
  int provider, {
  bool hls = false,
  int expiry = 0,
  TranscodeQualityPreset preset = TranscodeQualityPreset.original,
}) => FnTVSourceRoute.resolve(
  baseUrl: 'https://nas.test/relay',
  mediaGuid: 'file',
  stream: stream(provider, hls: hls, expiry: expiry),
  preset: preset,
  audioIndex: 2,
  nowSeconds: 100,
);

void main() {
  test('Ali, 123, STRM and progressive 115 use provider URLs without NAS credentials', () {
    for (final provider in [2, 5, 9001, 3]) {
      final result = route(provider);
      expect(result.url, 'https://cdn.test/media.mkv?signed=value');
      expect(result.headers['user-agent'], 'Provider/1');
      expect(result.headers['cookie'], 'provider_session=grant');
      expect(jsonEncode(result.headers), isNot(contains('nas-secret')));
      expect(jsonEncode(result.headers), isNot(contains('nas-grant')));
    }
  });
  test('STRM retains explicit network credentials without converting them into NAS authentication', () {
    final data = stream(9001);
    (data['direct_link_qualities'] as List).first['url'] = 'https://viewer:source-password@cdn.test/media.mkv';
    final result = FnTVSourceRoute.resolve(
      baseUrl: 'https://nas.test',
      mediaGuid: 'file',
      stream: data,
      preset: TranscodeQualityPreset.original,
    );
    expect(result.url, 'https://viewer:source-password@cdn.test/media.mkv');
    expect(result.headers.containsKey('authorization'), isFalse);
    expect(result.headers['cookie'], 'provider_session=grant');
  });

  test('115 HLS preserves signed URL query and selects audio through the NAS rewriter', () {
    final result = route(3, hls: true);
    final uri = Uri.parse(result.url);
    expect(uri.path, '/relay/v/api/v1/wp/m3u8');
    final original = Uri.parse(uri.queryParameters['originalUrl']!);
    expect(original.queryParameters, {'signed': 'value', 'audio_track': '2'});
    final providerHeaders = jsonDecode(result.headers['X-Wp-Header']!);
    expect(providerHeaders['cookie'], ['provider_session=grant']);
    expect(providerHeaders.containsKey('authorization'), isFalse);
  });
  test('Baidu, unrecognized providers and Quark HLS retain quality-index NAS routes', () {
    for (final provider in [1, 6, 7, 8, 9, 10, -1, 444, 4]) {
      final result = route(provider, hls: true);
      final uri = Uri.parse(result.url);
      expect(uri.host, 'nas.test');
      expect(uri.path, '/relay/v/api/v1/media/range/file');
      expect(uri.queryParameters['direct_link_quality_index'], '0');
      expect(result.headers.keys, ['X-Wp-Header']);
    }
  });
  test('Quark progressive uses bounded range bridge and expired CDN links return to NAS', () {
    expect(route(4).quarkRange, isTrue);
    final expired = route(4, expiry: 99);
    expect(expired.quarkRange, isFalse);
    expect(Uri.parse(expired.url).host, 'nas.test');
  });
  test('cloud preset selects the advertised quality within the requested bitrate', () {
    final result = route(2, preset: TranscodeQualityPreset.p720_2mbps);
    expect(result.qualityIndex, 1);
    expect(result.resolution, '720p');
    expect(result.bitrate, 2000000);
    expect(result.url, 'https://cdn.test/720.mkv');
  });
  test('an unavailable cloud ceiling leaves quality unresolved for NAS transcoding', () {
    final result = route(2, preset: TranscodeQualityPreset.p240_320);
    expect(result.qualityIndex, isNull);
    expect(result.url, 'https://nas.test/relay/v/api/v1/media/range/file');
    expect(result.quarkRange, isFalse);
  });
}
