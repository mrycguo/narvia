import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/fntv/fntv_certificate_store.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/utils/certificate_trust.dart';
import 'package:plezy/utils/platform_http_client_io.dart';
import '../../test_helpers/prefs.dart';
import '../../utils/certificate_trust_test.dart' show privateTestServerContext;

void main() {
  setUp(() {
    resetSharedPreferencesForTest();
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    FnTVCertificateStore.resetForTesting();
  });

  tearDown(FnTVCertificateStore.resetForTesting);

  test('real TLS rejects before consent, persists an exact origin pin, and rejects after revocation', () async {
    final server = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, privateTestServerContext());
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen(
      (request) {
        requests++;
        request.response.write('verified');
        request.response.close();
      },
      onError: (Object _) {
        /* Deliberately rejected TLS handshakes. */
      },
    );
    final uri = Uri.parse('https://127.0.0.1:${server.port}/media');

    final candidate = await FnTVCertificateStore.inspect(uri);
    expect(candidate, isNotNull);
    expect(requests, 0);
    final untrusted = createPlatformClient();
    try {
      await expectLater(untrusted.get(uri), throwsException);
    } finally {
      untrusted.close();
    }
    expect(requests, 0);

    await FnTVCertificateStore.trust(candidate!);
    expect(CertificateTrust.hasServerPin(uri), isTrue);
    expect(CertificateTrust.hasServerPin(uri.replace(port: server.port + 1)), isFalse);
    expect(CertificateTrust.acceptsServerCertificateDer([1, 2, 3], uri.host, uri.port), isFalse);
    final trusted = createPlatformClient();
    try {
      expect((await trusted.get(uri)).body, 'verified');
    } finally {
      trusted.close();
    }
    expect(requests, 1);

    FnTVCertificateStore.resetForTesting();
    await FnTVCertificateStore.load();
    expect((await FnTVCertificateStore.list()).single.fingerprint, candidate.fingerprint);
    expect(CertificateTrust.hasServerPin(uri), isTrue);
    await FnTVCertificateStore.remove(uri.origin);
    final revoked = createPlatformClient();
    try {
      await expectLater(revoked.get(uri), throwsException);
    } finally {
      revoked.close();
    }
    expect(requests, 1);
  });

  test('corrupt persisted certificate material fails closed', () async {
    final settings = await SettingsService.getInstance();
    await settings.writeString(
      'fntv_server_certificates',
      jsonEncode([
        {'origin': 'https://nas.test', 'pem': 'invalid', 'fingerprint': 'wrong'},
      ]),
    );
    await FnTVCertificateStore.load();
    expect(await FnTVCertificateStore.list(), isEmpty);
    expect(CertificateTrust.hasServerPin(Uri.parse('https://nas.test')), isFalse);
  });
}
