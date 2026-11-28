import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/services/fntv/fntv_gateway_service.dart';

void main() {
  test('FN ID preserves the relay path and explicit addresses remain intact', () {
    expect(FnTVGatewayService.resolveAddress('nas-id', fnConnect: true), 'https://5ddd.com/nas-id');
    expect(
      FnTVGatewayService.resolveAddress('https://nas.fnos.net/portal', fnConnect: true),
      'https://nas.fnos.net/portal',
    );
    expect(FnTVGatewayService.resolveAddress('192.168.1.2:8005'), 'http://192.168.1.2:8005');
    expect(
      () => FnTVGatewayService.resolveAddress('https://user:secret@nas.test'),
      throwsA(isA<MediaServerUrlException>()),
    );
  });

  test('gateway verifies UTF8 access code at origin root without NAS auth', () async {
    final service = FnTVGatewayService(
      clientFactory: () => MockClient((request) async {
        expect(request.url.toString(), 'https://5ddd.com/access_code_verify');
        expect(request.headers['x-access-code'], base64Encode(utf8.encode('访问码')));
        expect(request.headers['cookie'], 'mode=relay');
        expect(request.headers.containsKey('authorization'), isFalse);
        expect(request.followRedirects, isFalse);
        return http.Response(
          '',
          204,
          headers: {
            'set-cookie': 'os-access-code=grant; Path=/; HttpOnly, Trim-MC-token=ignored; Path=/, mode=direct; Path=/',
          },
        );
      }),
    );
    final grant = await service.establish(baseUrl: 'https://5ddd.com/nas-id', accessCode: ' 访问码 ');
    expect(grant.baseUrl, 'https://5ddd.com/nas-id');
    expect(grant.cookie, 'os-access-code=grant');
  });

  test('gateway rejects host lookalikes and HTTPS downgrade before another request', () async {
    for (final location in [
      'https://5ddd.com.evil.test/access_code_verify',
      'http://relay.fnos.net/access_code_verify',
    ]) {
      var requests = 0;
      final service = FnTVGatewayService(
        clientFactory: () => MockClient((request) async {
          requests++;
          return http.Response('', 302, headers: {'location': location});
        }),
      );
      await expectLater(
        service.establish(baseUrl: 'https://5ddd.com/nas', accessCode: 'code'),
        throwsA(isA<MediaServerUrlException>()),
      );
      expect(requests, 1);
    }
  });

  test('gateway requires a real grant and bounds relay redirects', () async {
    final noGrant = FnTVGatewayService(
      clientFactory: () => MockClient((request) async => http.Response('', 204, headers: {'set-cookie': 'mode=relay'})),
    );
    await expectLater(
      noGrant.establish(baseUrl: 'https://nas.test', accessCode: 'code'),
      throwsA(isA<MediaServerAuthException>()),
    );
    var requests = 0;
    final loop = FnTVGatewayService(
      clientFactory: () => MockClient((request) async {
        requests++;
        return http.Response('', 302, headers: {'location': '/access_code_verify'});
      }),
    );
    await expectLater(
      loop.establish(baseUrl: 'https://nas.test', accessCode: 'code'),
      throwsA(isA<MediaServerUrlException>()),
    );
    expect(requests, 6);
  });
}
