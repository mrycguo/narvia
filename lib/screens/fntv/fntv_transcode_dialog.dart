import 'package:flutter/material.dart';

import '../../i18n/strings.g.dart';
import '../../services/fntv/fntv_playback_preferences.dart';
import '../../utils/error_message_utils.dart';

class FnTVTranscodeDialog extends StatefulWidget {
  const FnTVTranscodeDialog({super.key, required this.preferences, required this.onSave, this.cloudProvider});
  final FnTVPlaybackPreferences preferences;
  final int? cloudProvider;
  final Future<bool> Function(FnTVPlaybackPreferences preferences) onSave;

  @override
  State<FnTVTranscodeDialog> createState() => _FnTVTranscodeDialogState();
}

class _FnTVTranscodeDialogState extends State<FnTVTranscodeDialog> {
  late bool _h264 = widget.preferences.forceH264;
  late bool _sdr = widget.preferences.forceSdr;
  late bool _nasProxy = widget.preferences.useNasProxy(widget.cloudProvider);
  bool _saving = false;
  String? _error;

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final saved = await widget.onSave(
        FnTVPlaybackPreferences(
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
