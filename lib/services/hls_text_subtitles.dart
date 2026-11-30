import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../utils/media_server_http_client.dart';

typedef HlsTextFetcher = Future<String> Function(String url, AbortController abort);

/// Separates FN TV's subtitle-bearing master from video demuxing, as the
/// reference client does. Text is fetched around the playback clock, never
/// along the video player's blocking read path.
class HlsTextSubtitles extends ValueNotifier<List<String>> {
  HlsTextSubtitles._(this.playlistUrl, this.sourceStreamId, this._fetch) : super(const []);

  final String playlistUrl;
  final int sourceStreamId;
  final HlsTextFetcher _fetch;
  var _abort = AbortController();
  final _segments = <_Segment>[];
  final _loaded = <int, List<_Cue>>{};
  Future<void>? _pending;
  bool _closed = false;
  int _positionMs = 0;
  int _lastFetchMs = -10000;
  DateTime _lastAttempt = DateTime.fromMillisecondsSinceEpoch(0);

  static Future<({String videoUrl, HlsTextSubtitles? subtitles})> resolve(
    String url,
    HlsTextFetcher fetch, {
    int? sourceStreamId,
    String? language,
  }) async {
    final abort = AbortController();
    final content = await fetch(url, abort);
    if (!content.trimLeft().startsWith('#EXTM3U')) throw const FormatException('Invalid HLS playlist');
    final lines = content.split(RegExp(r'\r?\n')).map((line) => line.trim()).toList();
    final subtitleRows = <Map<String, String>>[];
    String? videoUrl;
    var variantNext = false;
    for (final line in lines) {
      if (line.startsWith('#EXT-X-MEDIA:')) {
        final attributes = _attributes(line.substring(line.indexOf(':') + 1));
        if (attributes['TYPE'] == 'SUBTITLES' && attributes['URI']?.isNotEmpty == true) {
          subtitleRows.add(attributes);
        }
      }
      if (line.startsWith('#EXT-X-STREAM-INF:')) {
        variantNext = true;
      } else if (variantNext && line.isNotEmpty && !line.startsWith('#')) {
        videoUrl ??= Uri.parse(url).resolve(line).toString();
        variantNext = false;
      }
    }
    if (subtitleRows.isEmpty) return (videoUrl: url, subtitles: null);
    if (videoUrl == null) throw const FormatException('HLS master has no video variant');
    final selected =
        subtitleRows.where((row) => language?.isNotEmpty == true && row['LANGUAGE'] == language).firstOrNull ??
        subtitleRows.where((row) => row['DEFAULT'] == 'YES').firstOrNull ??
        subtitleRows.first;
    return (
      videoUrl: videoUrl,
      subtitles: sourceStreamId == null
          ? null
          : HlsTextSubtitles._(Uri.parse(url).resolve(selected['URI']!).toString(), sourceStreamId, fetch),
    );
  }

  static Map<String, String> _attributes(String line) => {
    for (final match in RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)').allMatches(line))
      match[1]!: match[2]!.replaceAll(RegExp(r'^"|"$'), ''),
  };

  void updatePosition(Duration position, {int delayMs = 0}) {
    if (_closed) return;
    _positionMs = position.inMilliseconds - delayMs;
    _publish();
    final now = DateTime.now();
    final seek = (_positionMs - _lastFetchMs).abs() > 3000;
    if (_pending != null) {
      if (seek) _abort.abort();
      return;
    }
    if (!seek && now.difference(_lastAttempt).inMilliseconds < 2000) return;
    if (_abort.isAborted) _abort = AbortController();
    _lastAttempt = now;
    _lastFetchMs = _positionMs;
    _pending = _loadWindow(_abort).whenComplete(() {
      _pending = null;
      if (!_closed && (_positionMs - _lastFetchMs).abs() > 3000) {
        updatePosition(Duration(milliseconds: _positionMs));
      }
    });
  }

  Future<void> _loadWindow(AbortController abort) async {
    try {
      if (_segments.isEmpty) {
        final content = await _fetch(playlistUrl, abort);
        if (_closed || abort.isAborted) return;
        var clock = 0;
        var duration = 0;
        for (final raw in content.split(RegExp(r'\r?\n'))) {
          final line = raw.trim();
          if (line.startsWith('#EXTINF:')) {
            duration = ((double.tryParse(line.substring(8).split(',').first) ?? 0) * 1000).round();
          } else if (line.isNotEmpty && !line.startsWith('#') && duration > 0) {
            _segments.add(
              _Segment(_segments.length, clock, clock + duration, Uri.parse(playlistUrl).resolve(line).toString()),
            );
            clock += duration;
            duration = 0;
          }
        }
      }
      final position = math.max(0, _positionMs);
      final targets = _segments.where((s) => s.end > position - 3000 && s.start <= position + 30000).take(32);
      for (final segment in targets) {
        if (_closed || abort.isAborted) return;
        if (_loaded.containsKey(segment.index)) continue;
        // A seek supersedes this window; let the next pass fetch its target.
        if ((_positionMs - position).abs() > 3000) break;
        try {
          final content = await _fetch(segment.url, abort);
          if (_closed || abort.isAborted) return;
          _loaded[segment.index] = _parseCues(content, segment.start);
          _publish();
        } catch (_) {
          // A subtitle segment is best-effort and cannot block video. Uncached
          // failures are retried by the next bounded playback-window refresh.
        }
      }
      _loaded.removeWhere((index, _) => (_segments[index].start - _positionMs).abs() > 120000);
    } catch (_) {
      // Session teardown aborts requests; transient playlist failures retry.
    }
  }

  void _publish() {
    if (_closed) return;
    final cues =
        _loaded.values.expand((cues) => cues).where((cue) => cue.start <= _positionMs && cue.end > _positionMs).toList()
          ..sort((a, b) => a.start.compareTo(b.start));
    final text = cues.map((cue) => cue.text).toSet().toList(growable: false);
    if (!listEquals(value, text)) value = List.unmodifiable(text);
  }

  static int? _timestamp(String raw) {
    final parts = raw.trim().replaceAll(',', '.').split(':');
    if (parts.length < 2 || parts.length > 3) return null;
    final values = parts.map(double.tryParse).toList();
    if (values.any((value) => value == null || !value.isFinite || value < 0)) return null;
    var seconds = 0.0;
    for (final value in values) {
      seconds = seconds * 60 + value!;
    }
    return (seconds * 1000).round();
  }

  static List<_Cue> _parseCues(String content, int segmentStart) {
    final lines = content.split(RegExp(r'\r?\n'));
    final local = RegExp(r'LOCAL:([^,\s]+)').firstMatch(content);
    final localMs = _timestamp(local?[1] ?? '') ?? 0;
    int normalize(int time) =>
        time >= math.max(0, segmentStart - 5000) ? time : segmentStart + math.max(0, time - localMs);
    final cues = <_Cue>[];
    for (var i = 0; i < lines.length; i++) {
      final timing = lines[i].split('-->');
      if (timing.length != 2) continue;
      final start = _timestamp(timing[0]);
      final end = _timestamp(timing[1].trim().split(RegExp(r'\s+')).first);
      if (start == null || end == null || end <= start) continue;
      final text = <String>[];
      while (++i < lines.length && lines[i].trim().isNotEmpty) {
        text.add(
          lines[i]
              .replaceAll(RegExp(r'<[^>]*>'), '')
              .replaceAll('&lt;', '<')
              .replaceAll('&gt;', '>')
              .replaceAll('&nbsp;', ' ')
              .replaceAll('&amp;', '&'),
        );
      }
      final joined = text.join('\n').trim();
      if (joined.isNotEmpty) cues.add(_Cue(normalize(start), normalize(end), joined));
    }
    return cues;
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _abort.abort();
    _loaded.clear();
    _segments.clear();
    super.dispose();
  }
}

class _Segment {
  const _Segment(this.index, this.start, this.end, this.url);
  final int index;
  final int start;
  final int end;
  final String url;
}

class _Cue {
  const _Cue(this.start, this.end, this.text);
  final int start;
  final int end;
  final String text;
}
