import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../../utils/certificate_trust.dart';
import '../settings_service.dart';

class FnTVServerCertificate {
  const FnTVServerCertificate._({
    required this.origin,
    required this.fingerprint,
    required this.pem,
    required this.subject,
    required this.issuer,
    required this.notBefore,
    required this.notAfter,
  });
  final String origin;
  final String fingerprint;
  final String pem;
  final String subject;
  final String issuer;
  final DateTime notBefore;
  final DateTime notAfter;

  factory FnTVServerCertificate.fromPeer(Uri uri, X509Certificate certificate) => FnTVServerCertificate._(
    origin: _origin(uri),
    fingerprint: sha256.convert(certificate.der).toString(),
    pem: certificate.pem,
    subject: certificate.subject,
    issuer: certificate.issuer,
    notBefore: certificate.startValidity.toUtc(),
    notAfter: certificate.endValidity.toUtc(),
  );

  String get displayFingerprint => RegExp('.{2}').allMatches(fingerprint).map((match) => match.group(0)).join(':');

  Map<String, dynamic> toJson() => {
    'origin': origin,
    'fingerprint': fingerprint,
    'pem': pem,
    'subject': subject,
    'issuer': issuer,
    'notBefore': notBefore.toIso8601String(),
    'notAfter': notAfter.toIso8601String(),
  };

  static String _origin(Uri uri) {
    if (uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        CertificateTrust.isFixedEndpoint(uri.host)) {
      throw const FormatException('A user-entered HTTPS server origin is required');
    }
    return uri.origin;
  }

  static FnTVServerCertificate? fromJson(Object? value) {
    try {
      final row = value as Map;
      final origin = _origin(Uri.parse(row['origin'] as String));
      final pem = row['pem'] as String;
      if (pem.length > 65536) return null;
      final der = base64Decode(pem.replaceAll(RegExp(r'-----[^-]+-----|\s'), ''));
      final fingerprint = sha256.convert(der).toString();
      if (fingerprint != row['fingerprint']) return null;
      return FnTVServerCertificate._(
        origin: origin,
        fingerprint: fingerprint,
        pem: pem,
        subject: row['subject'] as String,
        issuer: row['issuer'] as String,
        notBefore: DateTime.parse(row['notBefore'] as String).toUtc(),
        notAfter: DateTime.parse(row['notAfter'] as String).toUtc(),
      );
    } catch (_) {
      return null;
    }
  }
}

class FnTVCertificateStore {
  static final _pref = JsonPref<List<dynamic>>(
    'fntv_server_certificates',
    defaultValue: const [],
    encode: jsonEncode,
    decode: (value) => List<dynamic>.from(value as List),
  );
  static Map<String, FnTVServerCertificate> _entries = {};
  static Future<void>? _loading;

  static Future<void> load() => _loading ??= () async {
    final settings = await SettingsService.getInstance();
    _replace(settings.read(_pref).map(FnTVServerCertificate.fromJson).whereType<FnTVServerCertificate>());
  }();

  static void _replace(Iterable<FnTVServerCertificate> entries) {
    _entries = {for (final entry in entries) entry.origin: entry};
    CertificateTrust.replaceServerPins({
      for (final entry in _entries.values)
        entry.origin: (fingerprint: entry.fingerprint, notBefore: entry.notBefore, notAfter: entry.notAfter),
    });
  }

  static Future<List<FnTVServerCertificate>> list() async {
    await load();
    return _entries.values.toList()..sort((a, b) => a.origin.compareTo(b.origin));
  }

  static Future<void> trust(FnTVServerCertificate certificate) async {
    await load();
    final now = DateTime.now().toUtc();
    if (now.isBefore(certificate.notBefore) || !now.isBefore(certificate.notAfter)) {
      throw const FormatException('Certificate is outside its validity period');
    }
    final entries = {..._entries, certificate.origin: certificate};
    final settings = await SettingsService.getInstance();
    await settings.write(_pref, entries.values.map((row) => row.toJson()).toList());
    _replace(entries.values);
  }

  static Future<void> remove(String origin) async {
    await load();
    final entries = {..._entries}..remove(origin);
    final settings = await SettingsService.getInstance();
    await settings.write(_pref, entries.values.map((row) => row.toJson()).toList());
    _replace(entries.values);
  }

  /// Only a TLS handshake is attempted. No HTTP request, password, cookie or
  /// authorization header is sent before the owner confirms this certificate.
  static Future<FnTVServerCertificate?> inspect(Uri uri) async {
    FnTVServerCertificate._origin(uri);
    X509Certificate? rejected;
    try {
      final socket = await SecureSocket.connect(
        uri.host,
        uri.port,
        context: CertificateTrust.contextFor(uri.host),
        timeout: const Duration(seconds: 8),
        onBadCertificate: (certificate) {
          rejected = certificate;
          return false;
        },
      );
      socket.destroy();
    } on HandshakeException {
      // The untrusted peer is deliberately rejected after collecting its leaf.
    }
    return rejected == null ? null : FnTVServerCertificate.fromPeer(uri, rejected!);
  }

  static Future<String?> caFileFor(Uri uri) async {
    await load();
    if (!CertificateTrust.hasServerPin(uri)) return null;
    final entry = _entries[uri.origin];
    if (entry == null) return null;
    final directory = Directory('${(await getApplicationSupportDirectory()).path}/fntv-certificates');
    await directory.create(recursive: true);
    final file = File('${directory.path}/${entry.fingerprint}.pem');
    if (!await file.exists()) await file.writeAsString(entry.pem, flush: true);
    return file.path;
  }

  static void resetForTesting() {
    _loading = null;
    _entries = {};
    CertificateTrust.replaceServerPins(const {});
  }
}
