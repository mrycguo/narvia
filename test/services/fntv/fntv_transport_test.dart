import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/services/fntv/fntv_auth_service.dart';
import 'package:plezy/services/fntv/fntv_signer.dart';
import 'package:plezy/services/fntv/fntv_transport.dart';
import 'package:plezy/utils/media_server_http_client.dart';

FnTVSigner fixedSigner() =>
    FnTVSigner(now: () => DateTime.fromMillisecondsSinceEpoch(1700000000123), nonce: () => '123456');

http.Response envelope(Object? value, {int code = 0}) =>
    http.Response(jsonEncode({'code': code, 'data': value}), 200, headers: {'content-type': 'application/json'});

void main() {
  group('FN TV signer', () {
    test('GET canonicalizes raw query values independently of URL escaping', () {
      expect(
        fixedSigner().sign('/v/api/v1/search/list', query: {'q': '中文 空格', 'page': 2, 'ignored': null}),
        'nonce=123456&timestamp=1700000000123&sign=b859610698c7205ae4d6d3a0a24b9629',
      );
    });

    test('POST signs exact UTF8 wire bytes including order and nulls', () {
      expect(
        fixedSigner().sign(
          '/v/api/v1/login',
          bodyBytes: utf8.encode('{"username":"测试","password":"p&= x","extra":null}'),
        ),
        'nonce=123456&timestamp=1700000000123&sign=ea92e8615f66fcd7a892fc702bab9b3c',
      );
    });

    test('invalid nonce is rejected before signing', () {
      expect(() => FnTVSigner(nonce: () => '12\r\n').sign('/v/api/v1/user/info'), throwsArgumentError);
    });
  });

  group('FN TV transport', () {
    test('JSON bytes and token/cookie headers match the request contract', () async {
      final transport = FnTVTransport(
        baseUrl: 'http://nas.test:8005',
        token: 'current-token',
        cookie: 'grant=yes; Trim-MC-token=old; grant=ignored',
        signer: fixedSigner(),
        client: MockClient((request) async {
          expect(request.bodyBytes, utf8.encode('{"title":"中文","empty":null}'));
          expect(request.headers['Authorization'], 'current-token');
          expect(request.headers['Cookie'], 'grant=yes; Trim-MC-token=current-token');
          expect(request.headers['x-trim-client-version'], '616');
          expect(request.followRedirects, isFalse);
          expect(request.headers['Authx'], fixedSigner().sign(request.url.path, bodyBytes: request.bodyBytes));
          return envelope({'saved': true});
        }),
      );
      addTearDown(transport.close);
      expect(await transport.post('/v/api/v1/user/setData', body: {'title': '中文', 'empty': null}), {'saved': true});
    });

    test('existing and added query values are signed together without nulls', () async {
      final transport = FnTVTransport(
        baseUrl: 'http://nas.test',
        signer: fixedSigner(),
        client: MockClient((request) async {
          expect(request.url.queryParameters, {'q': 'a b', 'page': '2'});
          expect(request.headers['Authx'], fixedSigner().sign(request.url.path, query: {'q': 'a b', 'page': 2}));
          return envelope(const []);
        }),
      );
      addTearDown(transport.close);
      await transport.get('/v/api/v1/search/list?q=a%20b', query: {'page': 2, 'empty': null});
    });

    test('FN Connect prefix routing preserves API signing and relay cookie', () async {
      final transport = FnTVTransport(
        baseUrl: 'https://5ddd.com/example-id',
        token: 'current-token',
        cookie: 'mode=direct; MODE=ignored; trim-mc-token=stale; grant=yes; GRANT=ignored',
        signer: fixedSigner(),
        client: MockClient((request) async {
          expect(request.url.path, '/example-id/v/api/v1/user/info');
          expect(request.headers['Authx'], fixedSigner().sign('/v/api/v1/user/info'));
          expect(request.headers['Cookie'], 'grant=yes; mode=relay; Trim-MC-token=current-token');
          return envelope(const {});
        }),
      );
      addTearDown(transport.close);
      await transport.get('/v/api/v1/user/info');
      expect(FnTVTransport.isRelayHost('nas.fnos.net'), isTrue);
      expect(FnTVTransport.isRelayHost('5ddd.com.evil.test'), isFalse);
    });

    test('cross-origin and credential-bearing targets never reach the client', () async {
      var calls = 0;
      final transport = FnTVTransport(
        baseUrl: 'http://nas.test',
        token: 'secret',
        client: MockClient((_) async {
          calls++;
          return envelope(null);
        }),
      );
      addTearDown(transport.close);
      await expectLater(transport.get('https://cdn.test/v/api/v1/user/info'), throwsA(isA<MediaServerUrlException>()));
      await expectLater(
        transport.get('http://user:password@nas.test/v/api/v1/user/info'),
        throwsA(isA<MediaServerUrlException>()),
      );
      expect(calls, 0);
    });

    test('real HTTP redirect does not forward NAS credentials', () async {
      final nas = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var cdnCalls = 0;
      addTearDown(() async {
        await nas.close(force: true);
        await cdn.close(force: true);
      });
      nas.listen((request) async {
        request.response.statusCode = 302;
        request.response.headers.set('Location', 'http://127.0.0.1:${cdn.port}/capture');
        await request.response.close();
      });
      cdn.listen((request) async {
        cdnCalls++;
        await request.response.close();
      });
      final transport = FnTVTransport(baseUrl: 'http://127.0.0.1:${nas.port}', token: 'nas-secret');
      addTearDown(transport.close);
      await expectLater(transport.get('/v/api/v1/user/info'), throwsA(isA<FnTVGatewayException>()));
      expect(cdnCalls, 0);
    });

    test('business failures preserve code but discard reflected server secrets', () async {
      final transport = FnTVTransport(
        baseUrl: 'http://nas.test',
        client: MockClient(
          (_) async => http.Response(
            '{"code":-50,"msg":"reflected-password","data":{"token":"private"}}',
            200,
            headers: {'content-type': 'application/json'},
          ),
        ),
      );
      addTearDown(transport.close);
      await expectLater(
        transport.post('/v/api/v1/subtitle/mark', body: const {}),
        throwsA(
          isA<FnTVApiException>()
              .having((error) => error.code, 'code', -50)
              .having((error) => error.toString().contains('private'), 'redacted payload', isFalse)
              .having((error) => error.toString().contains('reflected-password'), 'redacted message', isFalse),
        ),
      );
    });

    test('gateway HTML and HTTP unauthorized remain distinct failures', () async {
      for (final entry in [(200, '<html>access-code</html>'), (401, '{"code":1}')]) {
        final transport = FnTVTransport(
          baseUrl: 'http://nas.test',
          client: MockClient((_) async => http.Response(entry.$2, entry.$1)),
        );
        try {
          await expectLater(
            transport.get('/v/api/v1/user/info'),
            throwsA(entry.$1 == 200 ? isA<FnTVGatewayException>() : isA<MediaServerAuthException>()),
          );
        } finally {
          transport.close();
        }
      }
    });

    test('cancelled work does not start a request', () async {
      var calls = 0;
      final transport = FnTVTransport(
        baseUrl: 'http://nas.test',
        client: MockClient((_) async {
          calls++;
          return envelope(null);
        }),
      );
      addTearDown(transport.close);
      final abort = AbortController()..abort();
      await expectLater(
        transport.get('/v/api/v1/item/list', abort: abort),
        throwsA(isA<MediaServerHttpException>().having((error) => error.isCancellation, 'cancelled', isTrue)),
      );
      expect(calls, 0);
    });

    test('binary errors are not accepted as subtitle or image content', () async {
      final transport = FnTVTransport(
        baseUrl: 'http://nas.test',
        client: MockClient((_) async => http.Response('not found', 404)),
      );
      addTearDown(transport.close);
      await expectLater(
        transport.getBytes('/v/api/v1/subtitle/dl/missing', maxBytes: 1024),
        throwsA(isA<MediaServerHttpException>().having((error) => error.statusCode, 'status', 404)),
      );
    });
  });

  group('FN TV login', () {
    test('uses server/user GUIDs and raw token after password login', () async {
      final requests = <http.Request>[];
      final auth = FnTVAuthService(
        clientFactory: () => MockClient((request) async {
          requests.add(request);
          switch (request.url.path) {
            case '/v/api/v1/login':
              expect(jsonDecode(request.body), {
                'username': 'viewer',
                'password': 'test-password',
                'app_name': 'trimemedia-web',
              });
              return envelope({'token': 'session-token'});
            case '/v/api/v1/user/info':
              expect(request.headers['Authorization'], 'session-token');
              return envelope({'guid': 'user-1', 'username': 'viewer', 'is_admin': 0});
            case '/v/api/v1/sys/config':
              return envelope({'server_guid': 'stable-nas', 'server_name': 'NAS'});
            default:
              return envelope(null);
          }
        }),
      );
      final session = await auth.authenticateByName(
        baseUrl: 'http://nas.test:8005/',
        username: 'viewer',
        password: 'test-password',
        deviceId: 'device-1',
      );
      expect(session.accountScope, 'fntv-stable-nas/user-1');
      expect(session.baseUrl, 'http://nas.test:8005');
      expect(session.isAdministrator, isFalse);
      expect(session.serverName, 'NAS');
      expect(requests, hasLength(3));
    });

    test('failed identity lookup revokes the acquired session', () async {
      var logouts = 0;
      final auth = FnTVAuthService(
        clientFactory: () => MockClient((request) async {
          switch (request.url.path) {
            case '/v/api/v1/login':
              return envelope({'token': 'session-token'});
            case '/v/api/v1/user/info':
              return envelope({'guid': 'user-1'});
            case '/v/api/v1/sys/config':
              return envelope({'server_guid': ''});
            case '/v/api/v1/user/logout':
              logouts++;
              return envelope(null);
            default:
              fail('Unexpected request');
          }
        }),
      );
      await expectLater(
        auth.authenticateByName(baseUrl: 'http://nas.test', username: 'user', password: 'pass', deviceId: 'device'),
        throwsA(isA<MediaServerUrlException>()),
      );
      expect(logouts, 1);
    });
  });
}
