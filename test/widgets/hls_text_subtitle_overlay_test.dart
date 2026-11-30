import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/mpv/mpv.dart';
import 'package:plezy/services/hls_text_subtitles.dart';
import 'package:plezy/services/player_sync_offsets.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/widgets/hls_text_subtitle_overlay.dart';

import '../test_helpers/prefs.dart';

void main() {
  testWidgets('segmented captions follow the selected source, applied delay and existing style preferences', (
    tester,
  ) async {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    final settings = await SettingsService.getInstance();
    await settings.write(SettingsService.subtitleBorderSize, 0);
    var subtitleReads = 0;
    final result = await HlsTextSubtitles.resolve('http://nas.test/master.m3u8', (url, _) async {
      if (url.endsWith('/master.m3u8')) {
        return '#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,URI="text.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=1\nvideo.m3u8\n';
      }
      subtitleReads++;
      if (url.endsWith('/text.m3u8')) return '#EXTM3U\n#EXTINF:2,\na.vtt\n';
      return 'WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nVisible caption\n';
    }, sourceStreamId: 7);
    final source = result.subtitles!;
    final player = _IdlePlayer()..rendered = false;
    Widget view(int? selected) => MaterialApp(
      home: SizedBox(
        width: 1280,
        height: 720,
        child: HlsTextSubtitleOverlay(source: source, player: player, selectedSourceStreamId: selected),
      ),
    );
    await tester.pumpWidget(view(7));
    await tester.pumpAndSettle();
    expect(subtitleReads, 0);
    expect(find.text('Visible caption'), findsNothing);
    player.showFirstFrame();
    await tester.pumpAndSettle();
    expect(find.text('Visible caption'), findsOneWidget);
    await settings.write(SettingsService.subtitleTextColor, '#00FF00');
    await settings.write(SettingsService.subtitleBold, true);
    await tester.pump();
    final text = tester.widget<Text>(find.text('Visible caption'));
    expect(text.style!.color, const Color(0xff00ff00));
    expect(text.style!.fontWeight, FontWeight.bold);
    final offsets = PlayerSyncOffsets.of(player);
    offsets.recordApplied(PlayerSyncOffsets.subtitleProperty, 2000);
    await tester.pump();
    expect(find.text('Visible caption'), findsNothing);
    offsets.recordApplied(PlayerSyncOffsets.subtitleProperty, 0);
    await tester.pump();
    expect(find.text('Visible caption'), findsOneWidget);
    await tester.pumpWidget(view(null));
    expect(find.text('Visible caption'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    source.dispose();
    await player.close();
  });
}

class _IdlePlayer implements Player {
  var rendered = true;
  final _restarts = StreamController<void>.broadcast(sync: true);
  void showFirstFrame() {
    rendered = true;
    _restarts.add(null);
  }

  Future<void> close() => _restarts.close();
  @override
  Future<void> setProperty(String name, String value) async {}

  @override
  String get playerType => 'mpv';

  @override
  PlayerState get state => PlayerState(
    playing: true,
    hasRenderedFrame: rendered,
    position: const Duration(seconds: 1),
    duration: const Duration(minutes: 45),
    seekable: true,
  );

  @override
  PlayerStreams get streams => PlayerStreams(
    playing: const Stream<bool>.empty(),
    completed: const Stream<bool>.empty(),
    buffering: const Stream<bool>.empty(),
    position: const Stream<Duration>.empty(),
    duration: const Stream<Duration>.empty(),
    seekable: const Stream<bool>.empty(),
    buffer: const Stream<Duration>.empty(),
    volume: const Stream<double>.empty(),
    rate: const Stream<double>.empty(),
    tracks: const Stream<Tracks>.empty(),
    track: const Stream<TrackSelection>.empty(),
    log: const Stream<PlayerLog>.empty(),
    error: const Stream<PlayerError>.empty(),
    audioDevice: const Stream<AudioDevice>.empty(),
    audioDevices: const Stream<List<AudioDevice>>.empty(),
    bufferRanges: const Stream<List<BufferRange>>.empty(),
    playbackRestart: _restarts.stream,
    backendSwitched: const Stream<void>.empty(),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
