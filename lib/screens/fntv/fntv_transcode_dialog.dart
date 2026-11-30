import 'dart:async';

import 'package:flutter/material.dart';

import '../../i18n/strings.g.dart';
import '../../services/fntv/fntv_playback_preferences.dart';
import '../../services/fntv/fntv_transcode_status.dart';
import '../../utils/error_message_utils.dart';

class FnTVTranscodeDialog extends StatefulWidget {
  const FnTVTranscodeDialog({
    super.key,
    required this.preferences,
    required this.onSave,
    this.cloudProvider,
    this.qualities = const [],
    this.loadStatus,
  });
  final FnTVPlaybackPreferences preferences;
  final int? cloudProvider;
  final List<FnTVQuality> qualities;
  final Future<FnTVTranscodeStatus?> Function()? loadStatus;
  final Future<bool> Function(FnTVPlaybackPreferences preferences) onSave;

  @override
  State<FnTVTranscodeDialog> createState() => _FnTVTranscodeDialogState();
}

class _FnTVTranscodeDialogState extends State<FnTVTranscodeDialog> {
  late bool _h264 = widget.preferences.forceH264;
  late bool _sdr = widget.preferences.forceSdr;
  late bool _nasProxy = widget.preferences.useNasProxy(widget.cloudProvider);
  late FnTVQuality? _quality = FnTVQuality.resolve(widget.preferences.customQuality, widget.qualities);
  bool _saving = false;
  Timer? _statusTimer;
  bool _statusLoading = false;
  FnTVTranscodeStatus? _status;

  @override
  void dispose() {
    _statusTimer?.cancel();
    super.dispose();
  }

  Future<void> _refreshStatus() async {
    if (_statusLoading || widget.loadStatus == null) return;
    _statusLoading = true;
    try {
      final status = await widget.loadStatus!();
      if (mounted) setState(() => _status = status);
    } catch (_) {
      if (mounted) setState(() => _status = null);
    } finally {
      _statusLoading = false;
    }
  }

  String _method(int? method, {required bool encode}) {
    if (method == null) return '—';
    if (method == 0) return t.fntv.status.software;
    final labels = encode
        ? const ['QSV', 'QSV LP', 'VAAPI', 'NVENC', 'RKMPP']
        : const ['QSV', 'VAAPI', 'NVDEC', 'RKMPP'];
    return method > 0 && method <= labels.length ? labels[method - 1] : '#$method';
  }

  String _reason(int reason) => switch (reason) {
    1 => t.fntv.status.reasonQuality,
    2 => t.fntv.status.reasonBurn,
    3 => t.fntv.status.reasonVtt,
    4 => t.fntv.status.reasonVideo,
    5 => t.fntv.status.reasonAudio,
    6 => t.fntv.status.reasonToneMapping,
    _ => '#$reason',
  };

  Widget _statusDetails() {
    final status = _status;
    if (status == null) return Padding(padding: const EdgeInsets.all(12), child: Text(t.fntv.status.unavailable));
    final rows = <String, String>{
      t.fntv.status.mode: status.transcoded ? t.fntv.status.transcoded : t.fntv.status.notTranscoded,
      t.fntv.filters.resolution: status.resolution ?? '—',
      'Mbps': status.bitrate == null ? '—' : (status.bitrate! / 1000000).toStringAsFixed(2),
      t.fntv.status.video: status.videoEncoder ?? '—',
      t.fntv.status.audio: [
        status.audioEncoder ?? '—',
        if (status.audioChannels != null) '${status.audioChannels} ch',
      ].join(' · '),
      t.fntv.status.decode: _method(status.decodeMethod, encode: false),
      t.fntv.status.encode: _method(status.encodeMethod, encode: true),
      'GPU': status.gpu ?? '—',
      t.fntv.filters.dynamicRange: status.dynamicRange ?? '—',
      t.fntv.status.rate: status.rate ?? '—',
      t.fntv.status.dropped: status.droppedFrames?.toString() ?? '—',
      t.fntv.status.corrupted: status.corruptedFrames?.toString() ?? '—',
      t.fntv.status.reasons: status.reasons.isEmpty ? '—' : status.reasons.map(_reason).join(' · '),
    };
    return Column(
      children: [
        for (final row in rows.entries)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(width: 130, child: Text(row.key)),
                Expanded(child: SelectableText(row.value)),
              ],
            ),
          ),
      ],
    );
  }

  String? _error;

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final saved = await widget.onSave(
        FnTVPlaybackPreferences(
          customQuality: _quality,
          forceH264: _h264,
          forceSdr: _sdr,
          nasProxyProviders: {
            ...widget.preferences.nasProxyProviders.where((provider) => provider != widget.cloudProvider),
            if (_nasProxy && widget.cloudProvider != null) widget.cloudProvider!,
          },
        ),
      );
      if (!mounted) return;
      if (saved) {
        Navigator.of(context).pop(true);
      } else {
        setState(() {
          _saving = false;
          _error = t.fntv.transcode.failed;
        });
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = t.messages.errorLoading(error: localizedErrorReason(error));
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_saving,
    child: AlertDialog(
      title: Text(t.fntv.transcode.title),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(t.fntv.transcode.description),
              SwitchListTile(
                title: Text(t.fntv.transcode.h264),
                value: _h264,
                onChanged: _saving ? null : (value) => setState(() => _h264 = value),
              ),
              SwitchListTile(
                title: Text(t.fntv.transcode.sdr),
                value: _sdr,
                onChanged: _saving ? null : (value) => setState(() => _sdr = value),
              ),
              if (widget.cloudProvider != null)
                SwitchListTile(
                  title: Text(t.fntv.transcode.nasProxy),
                  subtitle: Text(t.fntv.transcode.nasProxyDescription),
                  value: _nasProxy,
                  onChanged: _saving ? null : (value) => setState(() => _nasProxy = value),
                ),
              SwitchListTile(
                title: Text(t.fntv.transcode.customQuality),
                subtitle: Text(
                  widget.qualities.isEmpty ? t.fntv.transcode.noQualities : t.fntv.transcode.customQualityDescription,
                ),
                value: _quality != null,
                onChanged: _saving || widget.qualities.isEmpty
                    ? null
                    : (value) => setState(() => _quality = value ? widget.qualities.first : null),
              ),
              if (_quality != null) ...[
                DropdownButtonFormField<String>(
                  initialValue: _quality!.resolution,
                  decoration: InputDecoration(labelText: t.fntv.filters.resolution),
                  items: [
                    for (final resolution in widget.qualities.map((quality) => quality.resolution).toSet())
                      DropdownMenuItem(value: resolution, child: Text(resolution)),
                  ],
                  onChanged: _saving
                      ? null
                      : (resolution) => setState(() {
                          _quality = widget.qualities.firstWhere((quality) => quality.resolution == resolution);
                        }),
                ),
                const SizedBox(height: 12),
                DropdownButtonFormField<FnTVQuality>(
                  key: ValueKey(_quality!.resolution),
                  initialValue: _quality,
                  decoration: const InputDecoration(labelText: 'Mbps'),
                  items: [
                    for (final quality in widget.qualities.where(
                      (quality) => quality.resolution == _quality!.resolution,
                    ))
                      DropdownMenuItem(value: quality, child: Text((quality.bitrate / 1000000).toStringAsFixed(1))),
                  ],
                  onChanged: _saving ? null : (quality) => setState(() => _quality = quality),
                ),
              ],
              if (widget.loadStatus != null)
                ExpansionTile(
                  title: Text(t.fntv.status.title),
                  onExpansionChanged: (expanded) {
                    _statusTimer?.cancel();
                    if (expanded) {
                      unawaited(_refreshStatus());
                      _statusTimer = Timer.periodic(const Duration(seconds: 2), (_) => unawaited(_refreshStatus()));
                    }
                  },
                  children: [_statusDetails()],
                ),
              if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.of(context).pop(false), child: Text(t.common.cancel)),
        FilledButton(onPressed: _saving ? null : _save, child: Text(t.common.save)),
      ],
    ),
  );
}
