import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/hls_text_subtitles.dart';
import 'package:plezy/utils/media_server_http_client.dart';

const master =
    '#EXTM3U\n'
    '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="中文, 简体",LANGUAGE="zho",DEFAULT=YES,URI="text/index.m3u8"\n'
    '#EXT-X-STREAM-INF:BANDWIDTH=2000000,SUBTITLES="subs"\n'
    '\n# variant comment\nvideo/index.m3u8\n';

Future<void> settle() async {
  for (var i = 0; i < 40; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test('subtitle master separates relative video and subtitle URIs', () async {
    final result = await HlsTextSubtitles.resolve(
      'http://nas.test/hls/master.m3u8',
      (_, _) async => master,
      sourceStreamId: 7,
      language: 'zho',
    );
    expect(result.videoUrl, 'http://nas.test/hls/video/index.m3u8');
    expect(result.subtitles!.playlistUrl, 'http://nas.test/hls/text/index.m3u8');
    expect(result.subtitles!.sourceStreamId, 7);
    result.subtitles!.dispose();
  });

  test('off strips subtitle masters; media playlists retain their URL; invalid data fails clearly', () async {
    final off = await HlsTextSubtitles.resolve('http://nas.test/master.m3u8', (_, _) async => master);
    expect(off.videoUrl, 'http://nas.test/video/index.m3u8');
    expect(off.subtitles, isNull);
    final plain = await HlsTextSubtitles.resolve(
      'http://nas.test/video.m3u8',
      (_, _) async => '#EXTM3U\n#EXTINF:2,\n0.ts\n',
    );
    expect(plain.videoUrl, 'http://nas.test/video.m3u8');
    expect(plain.subtitles, isNull);
    await expectLater(
      HlsTextSubtitles.resolve('http://nas.test/bad', (_, _) async => '<html>gateway</html>'),
      throwsFormatException,
    );
  });

  test('clock, overlap deduplication, markup and subtitle delay use item time', () async {
    final result = await HlsTextSubtitles.resolve('http://nas.test/master.m3u8', (url, _) async {
      if (url.endsWith('/master.m3u8')) return master;
      if (url.endsWith('/index.m3u8')) return '#EXTM3U\n#EXTINF:2,\na.vtt\n#EXTINF:2,\nb.vtt\n';
      return 'WEBVTT\n\n00:00:01.000 --> 00:00:03.000\n<b>Hello &amp; world</b>\n';
    }, sourceStreamId: 7);
    final source = result.subtitles!;
    source.updatePosition(const Duration(milliseconds: 1500));
    await settle();
    expect(source.value, ['Hello & world']);
    source.updatePosition(const Duration(milliseconds: 3500), delayMs: 1000);
    expect(source.value, ['Hello & world']);
    source.updatePosition(const Duration(milliseconds: 3500));
    expect(source.value, isEmpty);
    source.dispose();
  });

  test('long-media resume fetches a bounded window and normalizes segment-local WebVTT', () async {
    final fetched = <String>[];
    final result = await HlsTextSubtitles.resolve('http://nas.test/master.m3u8', (url, _) async {
      if (url.endsWith('/master.m3u8')) return master;
      if (url.endsWith('/index.m3u8')) {
        return '#EXTM3U\n${List.generate(3600, (i) => '#EXTINF:2,\n$i.vtt\n').join()}';
      }
      fetched.add(url);
      return 'WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:0\n\n00:00:00.000 --> 00:00:02.000\nCaption\n';
    }, sourceStreamId: 7);
    final source = result.subtitles!;
    source.updatePosition(const Duration(minutes: 30));
    await settle();
    expect(source.value, ['Caption']);
    expect(fetched.length, inInclusiveRange(1, 20));
    expect(fetched.every((url) => int.parse(Uri.parse(url).pathSegments.last.split('.').first) >= 898), isTrue);
    source.updatePosition(const Duration(seconds: 60));
    await settle();
    expect(source.value, ['Caption']);
    expect(fetched.any((url) => url.endsWith('/30.vtt')), isTrue);
    source.dispose();
  });

  test('subtitle read failure is isolated and retries after a seek', () async {
    var attempts = 0;
    final result = await HlsTextSubtitles.resolve('http://nas.test/master.m3u8', (url, _) async {
      if (url.endsWith('/master.m3u8')) return master;
      if (url.endsWith('/index.m3u8')) return '#EXTM3U\n#EXTINF:60,\na.vtt\n';
      if (++attempts == 1) throw StateError('offline');
      return 'WEBVTT\n\n00:00:00.000 --> 00:00:50.000\nRecovered\n';
    }, sourceStreamId: 7);
    final source = result.subtitles!;
    source.updatePosition(Duration.zero);
    await settle();
    expect(source.value, isEmpty);
    source.updatePosition(const Duration(seconds: 10));
    await settle();
    expect(source.value, ['Recovered']);
    source.dispose();
  });

  test('a seek cancels a stalled old window and immediately loads the new clock', () async {
    AbortController? oldRead;
    final result = await HlsTextSubtitles.resolve('http://nas.test/master.m3u8', (url, abort) async {
      if (url.endsWith('/master.m3u8')) return master;
      if (url.endsWith('/index.m3u8')) return '#EXTM3U\n#EXTINF:2,\na.vtt\n#EXTINF:8,\ngap.vtt\n#EXTINF:2,\nb.vtt\n';
      if (url.endsWith('/a.vtt')) {
        oldRead = abort;
        await abort.trigger;
        abort.throwIfAborted();
      }
      if (url.endsWith('/b.vtt')) return 'WEBVTT\n\n00:00:10.000 --> 00:00:12.000\nNewest\n';
      return 'WEBVTT\n';
    }, sourceStreamId: 7);
    final source = result.subtitles!;
    source.updatePosition(Duration.zero);
    await settle();
    expect(oldRead, isNotNull);
    source.updatePosition(const Duration(seconds: 10));
    await settle();
    expect(oldRead!.isAborted, isTrue);
    expect(source.value, ['Newest']);
    source.dispose();
  });

  test('teardown aborts in-flight reads and suppresses late subtitles', () async {
    final gate = Completer<String>();
    AbortController? pendingAbort;
    final result = await HlsTextSubtitles.resolve('http://nas.test/master.m3u8', (url, abort) async {
      if (url.endsWith('/master.m3u8')) return master;
      pendingAbort = abort;
      return gate.future;
    }, sourceStreamId: 7);
    final source = result.subtitles!;
    source.updatePosition(Duration.zero);
    await settle();
    var notifications = 0;
    source.addListener(() {
      notifications++;
    });
    source.dispose();
    expect(pendingAbort!.isAborted, isTrue);
    gate.complete('#EXTM3U\n#EXTINF:2,\na.vtt\n');
    await settle();
    expect(notifications, 0);
    source.updatePosition(const Duration(seconds: 10));
  });
}
