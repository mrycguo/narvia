import '../../media/media_file_info.dart';
import '../../media/media_part.dart';
import '../../media/media_source_info.dart';
import '../../media/media_stream.dart';
import '../../media/media_version.dart';
import 'fntv_mappers.dart';

abstract final class FnTVMediaInfoMapper {
  static List<Map<String, dynamic>> rows(Object? value) {
    if (value == null) return const [];
    if (value is! List || value.any((row) => row is! Map<String, dynamic>)) {
      throw const FormatException('Invalid FN TV stream list');
    }
    return value.cast<Map<String, dynamic>>();
  }

  static int number(Object? value) => FnTVMappers.integer(value) ?? 0;
  static String string(Object? value) => FnTVMappers.text(value) ?? '';

  static List<MediaVersion> versions(Map<String, dynamic> data) {
    final videos = rows(data['video_streams']);
    final audios = rows(data['audio_streams']);
    final subtitles = rows(data['subtitle_streams']);
    return [for (final file in rows(data['files'])) _version(file, videos, audios, subtitles)];
  }

  static MediaVersion _version(
    Map<String, dynamic> file,
    List<Map<String, dynamic>> videos,
    List<Map<String, dynamic>> audios,
    List<Map<String, dynamic>> subtitles,
  ) {
    final id = string(file['guid']);
    final video = videos.where((row) => row['media_guid'] == id).firstOrNull ?? const <String, dynamic>{};
    final durationMs = number(video['duration']) * 1000;
    final path = string(file['path']);
    final extension = path.contains('.') ? path.split('.').last.toLowerCase() : null;
    final streams = <MediaStream>[
      for (final row in [...videos, ...audios, ...subtitles])
        if (row['media_guid'] == id)
          MediaStream(
            id: string(row['guid']),
            index: number(row['index']),
            kind: switch (row['codec_type']) {
              'video' => MediaStreamKind.video,
              'audio' => MediaStreamKind.audio,
              'subtitle' => MediaStreamKind.subtitle,
              _ => MediaStreamKind.unknown,
            },
            codec: FnTVMappers.text(row['codec_name']),
            language: FnTVMappers.text(row['language']),
            title: FnTVMappers.text(row['title']),
            channels: FnTVMappers.integer(row['channels']),
            isDefault: number(row['is_default']) == 1,
            forced: number(row['forced']) == 1,
            hdr: string(row['color_range_type']).isNotEmpty && string(row['color_range_type']).toLowerCase() != 'sdr',
            dolbyVision: number(row['dv_profile']) > 0,
            dolbyVisionProfile: FnTVMappers.integer(row['dv_profile']),
            sidecarPath: number(row['is_external']) == 1
                ? '/v/api/v1/subtitle/dl/${Uri.encodeComponent(string(row['guid']))}'
                : null,
          ),
    ];
    return MediaVersion(
      id: id,
      name: FnTVMappers.text(file['file_name']),
      width: FnTVMappers.integer(video['width']),
      height: FnTVMappers.integer(video['height']),
      videoResolution: FnTVMappers.text(video['resolution_type']),
      videoCodec: FnTVMappers.text(video['codec_name']),
      bitrate: bitrateKbpsFromBps(FnTVMappers.integer(video['bps'])),
      container: extension,
      parts: [
        MediaPart(
          id: id,
          file: path.isEmpty ? null : path,
          sizeBytes: FnTVMappers.integer(file['size']),
          container: extension,
          durationMs: durationMs > 0 ? durationMs : null,
          accessible: file['can_play'] != 0,
          streamPath: '/v/api/v1/media/range/${Uri.encodeComponent(id)}',
          streams: streams,
        ),
      ],
    );
  }

  static MediaSourceInfo source(
    Map<String, dynamic> stream, {
    required String videoUrl,
    required String baseUrl,
    String? audioGuid,
    String? subtitleGuid,
    int mediaIndex = 0,
  }) {
    final file = stream['file_stream'] as Map<String, dynamic>? ?? const {};
    return MediaSourceInfo(
      videoUrl: videoUrl,
      mediaSourceId: string(file['guid']),
      mediaIndex: mediaIndex,
      chapters: const [],
      audioTracks: [
        for (final row in rows(stream['audio_streams']))
          MediaAudioTrack(
            id: number(row['index']),
            index: number(row['index']),
            codec: FnTVMappers.text(row['codec_name']),
            language: FnTVMappers.text(row['language']),
            languageCode: FnTVMappers.text(row['language']),
            title: FnTVMappers.text(row['title']),
            channels: FnTVMappers.integer(row['channels']),
            selected: row['guid'] == audioGuid,
            isDefault: number(row['is_default']) == 1,
          ),
      ],
      subtitleTracks: [
        for (final row in rows(stream['subtitle_streams']))
          MediaSubtitleTrack(
            id: number(row['index']),
            index: number(row['index']),
            codec: FnTVMappers.text(row['codec_name']),
            language: FnTVMappers.text(row['language']),
            languageCode: FnTVMappers.text(row['language']),
            title: FnTVMappers.text(row['title']),
            selected: row['guid'] == subtitleGuid,
            forced: number(row['forced']) == 1,
            external: number(row['is_external']) == 1,
            key: number(row['is_external']) == 1
                ? '${baseUrl.replaceFirst(RegExp(r"/+$"), "")}/v/api/v1/subtitle/dl/${Uri.encodeComponent(string(row['guid']))}'
                : null,
          ),
      ],
    );
  }

  static MediaFileInfo fileInfo(List<MediaVersion> versions) => MediaFileInfo(
    versions: [
      for (final version in versions)
        MediaFileVersion(
          id: version.id,
          title: version.name,
          container: version.container,
          bitrateKbps: version.bitrate,
          width: version.width,
          height: version.height,
          videoCodec: version.videoCodec,
          videoResolutionLabel: version.videoResolution,
          parts: [
            for (final part in version.parts)
              MediaFilePart(
                id: part.id,
                filePath: part.file,
                fileSize: part.sizeBytes,
                durationMs: part.durationMs,
                container: part.container,
                accessible: part.accessible,
                streamKey: part.streamPath,
              ),
          ],
        ),
    ],
  );
}
