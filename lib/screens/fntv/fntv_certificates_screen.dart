import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../i18n/strings.g.dart';
import '../../services/fntv/fntv_certificate_store.dart';
import '../../widgets/app_icon.dart';

Future<bool> confirmFnTVServerCertificate(BuildContext context, FnTVServerCertificate certificate) async {
  final now = DateTime.now().toUtc();
  final valid = !now.isBefore(certificate.notBefore) && now.isBefore(certificate.notAfter);
  final approved = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(t.fntv.certificates.confirmTitle),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(t.fntv.certificates.warning),
              const SizedBox(height: 12),
              SelectableText(certificate.origin),
              const SizedBox(height: 8),
              SelectableText(certificate.subject),
              SelectableText(certificate.issuer),
              const SizedBox(height: 8),
              Text('${certificate.notBefore.toIso8601String()} — ${certificate.notAfter.toIso8601String()}'),
              const SizedBox(height: 8),
              const Text('SHA-256'),
              SelectableText(certificate.displayFingerprint),
              if (!valid)
                Text(t.fntv.certificates.expired, style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(false), child: Text(t.common.cancel)),
        FilledButton(
          onPressed: valid ? () => Navigator.of(context).pop(true) : null,
          child: Text(t.fntv.certificates.trust),
        ),
      ],
    ),
  );
  if (approved != true) return false;
  await FnTVCertificateStore.trust(certificate);
  return true;
}

class FnTVCertificatesScreen extends StatefulWidget {
  const FnTVCertificatesScreen({super.key, this.initialAddress = ''});
  final String initialAddress;
  @override
  State<FnTVCertificatesScreen> createState() => _FnTVCertificatesScreenState();
}

class _FnTVCertificatesScreenState extends State<FnTVCertificatesScreen> {
  late final _address = TextEditingController(text: widget.initialAddress);
  late Future<List<FnTVServerCertificate>> _entries = FnTVCertificateStore.list();
  bool _busy = false;
  String? _message;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _inspect() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final certificate = await FnTVCertificateStore.inspect(Uri.parse(_address.text.trim()));
      if (!mounted) return;
      if (certificate == null) {
        setState(() => _message = t.fntv.certificates.systemTrusted);
      } else if (await confirmFnTVServerCertificate(context, certificate) && mounted) {
        setState(() => _entries = FnTVCertificateStore.list());
      }
    } catch (_) {
      if (mounted) setState(() => _message = t.fntv.certificates.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove(String origin) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await FnTVCertificateStore.remove(origin);
      if (mounted) setState(() => _entries = FnTVCertificateStore.list());
    } catch (_) {
      if (mounted) setState(() => _message = t.fntv.certificates.failed);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(t.fntv.certificates.title)),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            TextField(
              controller: _address,
              enabled: !_busy,
              decoration: InputDecoration(labelText: t.fntv.serverAddress, hintText: 'https://nas.example:8006'),
              keyboardType: TextInputType.url,
              onSubmitted: (_) => _inspect(),
            ),
            const SizedBox(height: 12),
            FilledButton(onPressed: _busy ? null : _inspect, child: Text(t.fntv.certificates.inspect)),
            if (_busy) const LinearProgressIndicator(),
            if (_message != null) Padding(padding: const EdgeInsets.symmetric(vertical: 12), child: Text(_message!)),
            FutureBuilder<List<FnTVServerCertificate>>(
              future: _entries,
              builder: (context, snapshot) {
                if (snapshot.hasError) return Text(t.fntv.certificates.failed);
                final entries = snapshot.data;
                if (entries == null) return const SizedBox.shrink();
                if (entries.isEmpty) {
                  return Padding(padding: const EdgeInsets.all(24), child: Text(t.fntv.certificates.empty));
                }
                return Column(
                  children: [
                    for (final entry in entries)
                      ListTile(
                        title: Text(entry.origin),
                        subtitle: SelectableText(
                          'SHA-256\n${entry.displayFingerprint}\n${entry.notAfter.toIso8601String()}',
                        ),
                        isThreeLine: true,
                        trailing: IconButton(
                          tooltip: t.fntv.certificates.revoke,
                          onPressed: _busy ? null : () => _remove(entry.origin),
                          icon: const AppIcon(Symbols.delete_rounded),
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    ),
  );
}
