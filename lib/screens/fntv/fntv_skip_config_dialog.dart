import 'package:flutter/material.dart';

import '../../i18n/strings.g.dart';
import '../../services/fntv/fntv_playback_service.dart';
import '../../utils/error_message_utils.dart';

/// Edits FN TV's server-saved manual skip timings. Plezy's existing marker
/// preferences continue to control whether these timings show a button or skip.
class FnTVSkipConfigDialog extends StatefulWidget {
  const FnTVSkipConfigDialog({
    super.key,
    required this.config,
    required this.position,
    required this.duration,
    required this.onSave,
  });
  final FnTVSkipConfig config;
  final Duration position;
  final Duration duration;
  final Future<bool> Function(FnTVSkipConfig config) onSave;

  @override
  State<FnTVSkipConfigDialog> createState() => _FnTVSkipConfigDialogState();
}

class _FnTVSkipConfigDialogState extends State<FnTVSkipConfigDialog> {
  late int _opening = widget.config.openingSeconds;
  late int _ending = widget.config.endingSeconds;
  bool _saving = false;
  String? _error;

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final saved = await widget.onSave(
        FnTVSkipConfig(guid: widget.config.guid, openingSeconds: _opening, endingSeconds: _ending),
      );
      if (mounted) Navigator.of(context).pop(saved);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = t.messages.errorLoading(error: localizedErrorReason(error));
      });
    }
  }

  Widget _timing({required String label, required int value, required ValueChanged<int> onChanged}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text('$label · ${t.fntv.skip.seconds(value: value)}'),
      Slider(
        value: value.toDouble(),
        min: 0,
        max: 600,
        divisions: 600,
        label: t.fntv.skip.seconds(value: value),
        onChanged: _saving ? null : (value) => setState(() => onChanged(value.round())),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final elapsed = widget.position.inSeconds;
    final openingShortcut = ((widget.position.inMilliseconds + 999) ~/ 1000).clamp(0, 600);
    final remaining = (widget.duration - widget.position).inSeconds;
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: Text(t.fntv.skip.title),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(t.fntv.skip.scope),
                const SizedBox(height: 20),
                _timing(label: t.fntv.skip.opening, value: _opening, onChanged: (value) => _opening = value),
                if (elapsed > 0 && elapsed <= 600)
                  OutlinedButton(
                    onPressed: _saving ? null : () => setState(() => _opening = openingShortcut),
                    child: Text(t.fntv.skip.usePosition),
                  ),
                const SizedBox(height: 12),
                _timing(label: t.fntv.skip.ending, value: _ending, onChanged: (value) => _ending = value),
                if (remaining > 0 && remaining <= 600)
                  OutlinedButton(
                    onPressed: _saving ? null : () => setState(() => _ending = remaining),
                    child: Text(t.fntv.skip.useRemaining),
                  ),
                TextButton(
                  onPressed: _saving
                      ? null
                      : () => setState(() {
                          _opening = 0;
                          _ending = 0;
                        }),
                  child: Text(t.fntv.skip.reset),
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
}
