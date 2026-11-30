import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/services/fntv/fntv_auth_service.dart';
import 'package:plezy/services/fntv/fntv_nas_authorization.dart';

import 'fntv_transport_test.dart' show envelope;

void main() {
  test('NAS configuration controls the encoded sign-in target and keeps grants host-bound', () async {
    final flow = await FnTVNasAuthorization.prepare(
      baseUrl: 'http://media.test:8005',
      accessCode: 'test-access-code',
      clientFactory: () => MockClient((request) async {
        if (request.url.path == '/access_code_verify') {
          expect(request.headers.containsKey('authx'), isFalse);
          final response = envelope(<String, dynamic>{});
          response.headers['set-cookie'] = 'osAppGrant=private-gateway-grant; Path=/; HttpOnly';
          return response;
        }
        expect(request.url.path, '/v/api/v1/sys/config');
        expect(request.headers['Cookie'], contains('osAppGrant=private-gateway-grant'));
        return envelope({
          'nas_oauth': {'url': 'http://nas.test:5666', 'app_id': 'media-client/id'},
        });
      }),
    );
    expect(flow.baseUrl, 'http://nas.test:5666');
    expect(flow.gatewayCookie, isNull);
    expect(flow.signInUrl.path, '/signin');
    expect(flow.signInUrl.queryParameters, {
      'client_id': 'media-client/id',
      'redirect_uri': 'http://nas.test:5666/v/oauth/result',
    });
  });

  test('empty NAS origin falls back to the entry and only its exact redirect supplies a code', () async {
    final flow = await FnTVNasAuthorization.prepare(
      baseUrl: 'http://nas.test:5666',
      clientFactory: () => MockClient(
        (_) async => envelope({
          'nas_oauth': {'url': '://', 'app_id': 'media'},
        }),
      ),
    );
    expect(flow.baseUrl, 'http://nas.test:5666');
    expect(flow.codeFromRedirect(Uri.parse('http://nas.test:5666/v/oauth/result?code=one-time-code')), 'one-time-code');
    for (final address in [
      'http://nas.test:5666.evil.test/v/oauth/result?code=other',
      'http://nas.test:5667/v/oauth/result?code=other',
      'http://other.test/v/oauth/result?code=other',
      'http://nas.test:5666/other?code=other',
      'http://user@nas.test:5666/v/oauth/result?code=other',
      'file:///v/oauth/result?code=other',
    ]) {
      final uri = Uri.tryParse(address);
      if (uri != null) expect(flow.codeFromRedirect(uri), isNull);
    }
  });

  test('HTTPS downgrade and absent OAuth configuration fail before a browser is opened', () async {
    await expectLater(
      FnTVNasAuthorization.prepare(
        baseUrl: 'https://nas.test',
        clientFactory: () => MockClient(
          (_) async => envelope({
            'nas_oauth': {'url': 'http://nas.test', 'app_id': 'media'},
          }),
        ),
      ),
      throwsA(isA<MediaServerUrlException>()),
    );
    await expectLater(
      FnTVNasAuthorization.prepare(
        baseUrl: 'http://nas.test',
        clientFactory: () => MockClient((_) async => envelope(<String, dynamic>{})),
      ),
      throwsA(isA<MediaServerAuthException>()),
    );
  });

  test(
    'OAuth code exchange uses FN TV signing, validates account identity, and retains only media credentials',
    () async {
      final paths = <String>[];
      final auth = FnTVAuthService(
        clientFactory: () => MockClient((request) async {
          paths.add(request.url.path);
          expect(request.headers['authx'], isNotEmpty);
          if (request.url.path == '/v/api/v1/auth') {
            expect(jsonDecode(request.body), {'source': 'Trim-NAS', 'code': 'one-time-code'});
            expect(request.headers['Authorization'], isNull);
            return envelope({'token': 'media-token'});
          }
          expect(request.headers['Authorization'], 'media-token');
          if (request.url.path == '/v/api/v1/user/info') {
            return envelope({'guid': 'account-guid', 'username': 'Viewer'});
          }
          return envelope({'server_guid': 'nas-guid', 'server_name': 'NAS'});
        }),
      );
      final connection = await auth.authenticateByCode(
        baseUrl: 'http://nas.test',
        code: 'one-time-code',
        deviceId: 'device',
      );
      expect(connection.scopedServerId, 'fntv-nas-guid/account-guid');
      expect(connection.userName, 'Viewer');
      expect(connection.accessToken, 'media-token');
      expect(connection.rememberedPassword, isNull);
      expect(paths, ['/v/api/v1/auth', '/v/api/v1/user/info', '/v/api/v1/sys/config']);
    },
  );

  test('failed identity lookup revokes a newly exchanged token', () async {
    final paths = <String>[];
    final auth = FnTVAuthService(
      clientFactory: () => MockClient((request) async {
        paths.add(request.url.path);
        if (request.url.path.endsWith('/auth')) return envelope({'token': 'media-token'});
        if (request.url.path.endsWith('/user/info')) return envelope(<String, dynamic>{}, code: 401);
        expect(request.headers['Authorization'], 'media-token');
        return envelope(<String, dynamic>{});
      }),
    );
    await expectLater(
      auth.authenticateByCode(baseUrl: 'http://nas.test', code: 'one-time-code', deviceId: 'device'),
      throwsA(isA<MediaServerAuthException>()),
    );
    expect(paths.last, '/v/api/v1/user/logout');
  });
}
