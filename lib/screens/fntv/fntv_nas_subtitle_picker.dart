import 'package:flutter/material.dart';

import '../../i18n/strings.g.dart';
import '../../services/fntv/fntv_subtitle_service.dart';
import '../../utils/error_message_utils.dart';
import '../../widgets/focusable_list_tile.dart';
import '../../widgets/focused_scroll_scaffold.dart';

class FnTVNasSubtitlePicker extends StatefulWidget {
  const FnTVNasSubtitlePicker({super.key, required this.service});
  final FnTVSubtitleService service;
  @override
  State<FnTVNasSubtitlePicker> createState() => _FnTVNasSubtitlePickerState();
}

class _FnTVNasSubtitlePickerState extends State<FnTVNasSubtitlePicker> {
  final _selected = <String>{};
  final _parents = <String>[];
  String? _directory;
  late Future<List<FnTVNasEntry>> _entries = widget.service.authorizedDirectories();

  void _open(FnTVNasEntry entry) {
    setState(() {
      if (_directory != null) _parents.add(_directory!);
      _directory = entry.path;
      _entries = widget.service.listDirectory(entry.path);
    });
  }

  void _up() {
    setState(() {
      _directory = _parents.isEmpty ? null : _parents.removeLast();
      _entries = _directory == null
          ? widget.service.authorizedDirectories()
          : widget.service.listDirectory(_directory!);
    });
  }

  @override
  Widget build(BuildContext context) => FocusedScrollScaffold(
    title: Text(t.fntv.subtitles.nasFiles),
    slivers: [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_directory != null) ...[
                OutlinedButton(onPressed: _up, child: Text(t.common.back)),
                const SizedBox(height: 8),
                SelectableText(_directory!),
                const SizedBox(height: 12),
              ],
              FilledButton(
                onPressed: _selected.isEmpty ? null : () => Navigator.of(context).pop(_selected.toList()),
                child: Text(t.common.confirm),
              ),
              if (_selected.length >= 20) Text(t.fntv.subtitles.selectionLimit),
            ],
          ),
        ),
      ),
      FutureBuilder<List<FnTVNasEntry>>(
        future: _entries,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(t.messages.errorLoading(error: localizedErrorReason(snapshot.error!))),
              ),
            );
          }
          if (!snapshot.hasData) return const SliverToBoxAdapter(child: Center(child: CircularProgressIndicator()));
          final entries = snapshot.data!;
          return SliverList.builder(
            itemCount: entries.length,
            itemBuilder: (context, index) {
              final entry = entries[index];
              if (entry.isDirectory) return FocusableListTile(title: Text(entry.name), onTap: () => _open(entry));
              return CheckboxListTile(
                title: Text(entry.name),
                value: _selected.contains(entry.path),
                onChanged: !_selected.contains(entry.path) && _selected.length >= 20
                    ? null
                    : (value) => setState(() {
                        if (value == true) {
                          _selected.add(entry.path);
                        } else {
                          _selected.remove(entry.path);
                        }
                      }),
              );
            },
          );
        },
      ),
    ],
  );
}
