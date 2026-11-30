import 'dart:async';

import 'package:flutter/material.dart';

import '../mpv/mpv.dart';
import '../services/hls_text_subtitles.dart';
import '../services/player_sync_offsets.dart';
import '../services/settings_service.dart';

/// Independent HLS text rendering: video never waits for subtitle segments.
/// Uses Plezy's existing font, color, position and per-player sync controls.
class HlsTextSubtitleOverlay extends StatefulWidget {
  const HlsTextSubtitleOverlay({
    super.key,
    required this.source,
    required this.player,
    required this.selectedSourceStreamId,
  });
  final HlsTextSubtitles source;
  final Player player;
  final int? selectedSourceStreamId;

  @override
  State<HlsTextSubtitleOverlay> createState() => _HlsTextSubtitleOverlayState();
}

class _HlsTextSubtitleOverlayState extends State<HlsTextSubtitleOverlay> {
  StreamSubscription<Duration>? _position;
  StreamSubscription<void>? _restart;
  late PlayerSyncOffsets _offsets;
  static final _prefs = <Pref<Object?>>[
    SettingsService.subtitleFontSize,
    SettingsService.subtitleTextColor,
    SettingsService.subtitleBorderSize,
    SettingsService.subtitleBorderColor,
    SettingsService.subtitleBackgroundColor,
    SettingsService.subtitleBackgroundOpacity,
    SettingsService.subtitleBold,
    SettingsService.subtitleItalic,
    SettingsService.subtitlePosition,
  ];

  @override
  void initState() {
    super.initState();
    _offsets = PlayerSyncOffsets.of(widget.player)..addListener(_update);
    _position = widget.player.streams.position.listen((_) => _update());
    _restart = widget.player.streams.playbackRestart.listen((_) => _update());
    _update();
  }

  void _update() {
    // Before open the player still has its previous clock (usually zero).
    // FN TV only produces transcode segments around the requested resume point.
    if (widget.player.state.hasRenderedFrame) {
      widget.source.updatePosition(widget.player.state.position, delayMs: _offsets.subtitleMs);
    }
  }

  @override
  void didUpdateWidget(covariant HlsTextSubtitleOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) _update();
  }

  @override
  void dispose() {
    _position?.cancel();
    _restart?.cancel();
    _offsets.removeListener(_update);
    super.dispose();
  }

  static Color _color(String raw, Color fallback) {
    final hex = raw.replaceFirst('#', '');
    final value = int.tryParse(hex, radix: 16);
    return value == null ? fallback : Color(hex.length == 6 ? value | 0xff000000 : value);
  }

  @override
  Widget build(BuildContext context) {
    final settings = SettingsService.instance;
    return IgnorePointer(
      child: ListenableBuilder(
        listenable: Listenable.merge([widget.source, settings.listenableOfAll(_prefs)]),
        builder: (context, _) {
          if (widget.selectedSourceStreamId != widget.source.sourceStreamId || widget.source.value.isEmpty) {
            return const SizedBox.shrink();
          }
          return LayoutBuilder(
            builder: (context, constraints) {
              final scale = constraints.maxHeight / 720;
              final border = settings.read(SettingsService.subtitleBorderSize) * scale;
              final style = TextStyle(
                fontSize: settings.read(SettingsService.subtitleFontSize) * scale,
                fontWeight: settings.read(SettingsService.subtitleBold) ? FontWeight.bold : FontWeight.normal,
                fontStyle: settings.read(SettingsService.subtitleItalic) ? FontStyle.italic : FontStyle.normal,
                height: 1.2,
              );
              final text = widget.source.value.join('\n');
              return Align(
                alignment: Alignment(0, (settings.read(SettingsService.subtitlePosition) / 50 - 1).clamp(-1.0, 2.0)),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 24 * scale, vertical: 24 * scale),
                  child: ColoredBox(
                    color: _color(
                      settings.read(SettingsService.subtitleBackgroundColor),
                      Colors.black,
                    ).withValues(alpha: (settings.read(SettingsService.subtitleBackgroundOpacity) / 100).clamp(0, 1)),
                    child: Stack(
                      children: [
                        if (border > 0)
                          Text(
                            text,
                            textAlign: TextAlign.center,
                            style: style.copyWith(
                              foreground: Paint()
                                ..style = PaintingStyle.stroke
                                ..strokeWidth = border * 2
                                ..color = _color(settings.read(SettingsService.subtitleBorderColor), Colors.black),
                            ),
                          ),
                        Text(
                          text,
                          textAlign: TextAlign.center,
                          style: style.copyWith(
                            color: _color(settings.read(SettingsService.subtitleTextColor), Colors.white),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
