import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../i18n/strings.g.dart';
import '../../media/media_stream.dart';
import '../../media/media_version.dart';
import '../../services/fntv/fntv_client.dart';
import '../../services/file_picker_service.dart';
import '../../services/fntv/fntv_subtitle_service.dart';
import '../../utils/error_message_utils.dart';
import '../../utils/platform_detector.dart';
import '../../utils/snackbar_helper.dart';
import '../../widgets/app_icon.dart';
import '../../widgets/app_menu.dart';
import '../../widgets/focusable_popup_menu_button.dart';
import '../../widgets/focusable_list_tile.dart';
import '../../widgets/focused_scroll_scaffold.dart';
import '../../widgets/overlay_sheet.dart';
import '../../widgets/video_controls/models/track_controls_state.dart';
import '../../widgets/video_controls/sheets/subtitle_search_sheet.dart';
import 'fntv_nas_subtitle_picker.dart';

class FnTVSubtitlesScreen extends StatefulWidget {
  const FnTVSubtitlesScreen({
    super.key,
    required this.client,
    required this.itemId,
    this.mediaTitle,
    this.onSubtitleDownloaded,
    this.onChanged,
  });
  final FnTVClient client;
  final String itemId;
  final String? mediaTitle;
  final Future<SubtitleDownloadApplyOutcome> Function({required String serverId, required String ratingKey})?
  onSubtitleDownloaded;
  final VoidCallback? onChanged;
  @override
  State<FnTVSubtitlesScreen> createState() => _FnTVSubtitlesScreenState();
}

class _FnTVSubtitlesScreenState extends State<FnTVSubtitlesScreen> {
  List<MediaVersion> _versions = const [];
  String? _media;
  bool _busy = true;
  String? _error;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_reload());
  }

  @override
  void dispose() {
    _generation++;
    super.dispose();
  }

  Future<void> _reload() async {
    final generation = ++_generation;
    if (mounted) {
      setState(() {
        _busy = true;
        _error = null;
      });
    }
    try {
      final versions = await widget.client.playback.versions(widget.itemId);
      final selected = _media ?? await widget.client.mediaGuidForItem(widget.itemId);
      if (!mounted || generation != _generation) return;
      setState(() {
        _versions = versions;
        _media = versions.any((version) => version.id == selected) ? selected : versions.firstOrNull?.id;
      });
    } catch (error) {
      if (mounted && generation == _generation) setState(() => _error = localizedErrorReason(error));
    } finally {
      if (mounted && generation == _generation) setState(() => _busy = false);
    }
  }

  Future<void> _perform(Future<void> Function(String media) action) async {
    final media = _media;
    if (_busy || media == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action(media);
    } catch (error) {
      if (mounted) showErrorSnackBar(context, t.messages.errorLoading(error: localizedErrorReason(error)));
    } finally {
      if (mounted) await _reload();
    }
  }

  Future<SubtitleDownloadApplyOutcome> _attached() async {
    await _reload();
    if (!mounted) return SubtitleDownloadApplyOutcome.superseded;
    final activeMedia = await widget.client.mediaGuidForItem(widget.itemId);
    if (!mounted) return SubtitleDownloadApplyOutcome.superseded;
    if (_media != activeMedia) return SubtitleDownloadApplyOutcome.applied;
    final apply = widget.onSubtitleDownloaded;
    if (apply != null) return apply(serverId: widget.client.serverId, ratingKey: widget.itemId);
    widget.onChanged?.call();
    return SubtitleDownloadApplyOutcome.applied;
  }

  Future<void> _search() async {
    final media = _media;
    if (media == null) return;
    await OverlaySheetController.showAdaptive<void>(
      context,
      isScrollControlled: true,
      builder: (_) => SubtitleSearchSheet(
        ratingKey: widget.itemId,
        serverId: widget.client.serverId,
        mediaTitle: widget.mediaTitle,
        support: widget.client.subtitles.forMedia(media),
        onSubtitleDownloaded: ({required serverId, required ratingKey}) => _attached(),
      ),
    );
  }

  Future<void> _nasFiles(String media) async {
    final files = await Navigator.of(
      context,
    ).push<List<String>>(MaterialPageRoute(builder: (_) => FnTVNasSubtitlePicker(service: widget.client.subtitles)));
    if (files == null || files.isEmpty || !mounted) return;
    await widget.client.subtitles.associateFiles(mediaGuid: media, files: files);
    await _attached();
  }

  Future<void> _localFiles(String media) async {
    final selection = await FilePickerService.instance.pickMultipleFiles(
      type: FileType.custom,
      allowedExtensions: FnTVSubtitleService.extensions.toList(),
      withReadStream: true,
    );
    if (selection == null || !mounted) return;
    if (selection.files.length > 20) throw ArgumentError(t.fntv.subtitles.selectionLimit);
    for (final file in selection.files) {
      if (!mounted) return;
      final stream = file.readStream ?? (file.path == null ? null : File(file.path!).openRead());
      if (stream == null) throw StateError(t.fntv.subtitles.cannotReadFile);
      await widget.client.subtitles.upload(mediaGuid: media, filename: file.name, bytes: stream, length: file.size);
    }
    await _attached();
  }

  Future<void> _delete(String media, MediaStream track) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t.common.delete),
        content: Text(t.fntv.subtitles.confirmDelete),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(t.common.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(t.common.delete)),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await widget.client.subtitles.deleteExternal(track.id);
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final version = _versions.where((version) => version.id == _media).firstOrNull;
    final tracks = [
      for (final part in version?.parts ?? [])
        for (final track in part.streams)
          if (track.kind == MediaStreamKind.subtitle) track,
    ];
    return FocusedScrollScaffold(
      title: Text(t.fntv.subtitles.title),
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_versions.length > 1)
                  DropdownButton<String>(
                    isExpanded: true,
                    value: _media,
                    items: [
                      for (final source in _versions)
                        DropdownMenuItem(value: source.id, child: Text(source.name ?? source.id)),
                    ],
                    onChanged: _busy ? null : (value) => setState(() => _media = value),
                  ),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _search,
                      icon: const AppIcon(Symbols.search_rounded),
                      label: Text(t.videoControls.searchSubtitles),
                    ),
                    OutlinedButton(
                      onPressed: _busy ? null : () => _perform(_nasFiles),
                      child: Text(t.fntv.subtitles.nasFiles),
                    ),
                    if (!PlatformDetector.isAppleTV())
                      OutlinedButton(
                        onPressed: _busy ? null : () => _perform(_localFiles),
                        child: Text(t.fntv.subtitles.localFiles),
                      ),
                  ],
                ),
                if (_error != null) Text(t.messages.errorLoading(error: _error!)),
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  ),
              ],
            ),
          ),
        ),
        SliverList.builder(
          itemCount: tracks.length,
          itemBuilder: (context, index) {
            final track = tracks[index];
            final external = track.sidecarPath != null;
            return FocusableListTile(
              title: Text(track.title ?? track.language ?? track.codec ?? track.id),
              subtitle: Text(
                [if (track.language != null) track.language!, if (track.codec != null) track.codec!].join(' · '),
              ),
              trailing: external
                  ? FocusablePopupMenuButton<String>(
                      icon: const AppIcon(Symbols.more_vert_rounded),
                      tooltip: t.fntv.subtitles.title,
                      enabled: !_busy,
                      itemBuilder: (_) => [
                        AppMenuItem(value: 'similar', label: t.fntv.subtitles.similar),
                        AppMenuItem(value: 'delete', label: t.common.delete),
                      ],
                      onSelected: (value) => unawaited(
                        _perform((media) async {
                          if (value == 'delete') {
                            await _delete(media, track);
                          } else {
                            await widget.client.subtitles.downloadSimilar(mediaGuid: media, subtitleGuid: track.id);
                            if (context.mounted) showSuccessSnackBar(context, t.fntv.subtitles.similarQueued);
                          }
                        }),
                      ),
                    )
                  : null,
            );
          },
        ),
      ],
    );
  }
}
