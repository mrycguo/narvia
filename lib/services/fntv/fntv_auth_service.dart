import 'package:http/http.dart' as http;

import '../../connection/connection.dart';
import '../../exceptions/media_server_exceptions.dart';
import '../../utils/log_redaction_manager.dart';
import 'fntv_signer.dart';
import 'fntv_gateway_service.dart';
import 'fntv_transport.dart';

class FnTVAuthService {
  FnTVAuthService({this.clientFactory, this.signer});

  final http.Client Function()? clientFactory;
  final FnTVSigner? signer;

  Future<FnTVConnection> authenticateByName({
    required String baseUrl,
    required String username,
    required String password,
    required String deviceId,
    String? gatewayCookie,
    String? accessCode,
  }) async {
    if (username.trim().isEmpty || password.isEmpty || deviceId.trim().isEmpty) {
      throw const MediaServerAuthException('FN TV login requires username, password and device identity');
    }
    LogRedactionManager.registerCustomValue(password);
    if (accessCode != null && accessCode.trim().isNotEmpty) {
      final grant = await FnTVGatewayService(
        clientFactory: clientFactory,
      ).establish(baseUrl: baseUrl, accessCode: accessCode);
      baseUrl = grant.baseUrl;
      gatewayCookie = grant.cookie;
    }
    final transport = FnTVTransport(
      baseUrl: baseUrl,
      cookie: gatewayCookie,
      client: clientFactory?.call(),
      signer: signer,
    );
    String? token;
    try {
      final login = _object(
        await transport.post(
          '/v/api/v1/login',
          body: {'username': username, 'password': password, 'app_name': 'trimemedia-web'},
        ),
      );
      token = _string(login['token']);
      if (token.isEmpty) throw const MediaServerAuthException('FN TV login response has no token');
      transport.setCredentials(token: token, cookie: gatewayCookie);
      return await _readConnection(
        transport,
        token: token,
        deviceId: deviceId,
        username: username,
        gatewayCookie: gatewayCookie,
      );
    } catch (error) {
      if (token != null && token.isNotEmpty) {
        try {
          await transport.post('/v/api/v1/user/logout', body: const <String, Object?>{});
        } catch (_) {
          // Preserve the original failure; the failed login is never persisted.
        }
      }
      if (error is FnTVApiException) {
        throw MediaServerAuthException('FN TV authentication was rejected (code ${error.code})');
      }
      rethrow;
    } finally {
      transport.close();
    }
  }

  Future<FnTVConnection> authenticateByCode({
    required String baseUrl,
    required String code,
    required String deviceId,
    String? gatewayCookie,
  }) async {
    if (code.trim().isEmpty || deviceId.trim().isEmpty) {
      throw const MediaServerAuthException('FN TV authorization requires a code and device identity');
    }
    LogRedactionManager.registerCustomValue(code);
    final transport = FnTVTransport(
      baseUrl: baseUrl,
      cookie: gatewayCookie,
      client: clientFactory?.call(),
      signer: signer,
    );
    String? token;
    try {
      final response = _object(await transport.post('/v/api/v1/auth', body: {'source': 'Trim-NAS', 'code': code}));
      token = _string(response['token']);
      if (token.isEmpty) throw const MediaServerAuthException('FN TV authorization response has no token');
      transport.setCredentials(token: token, cookie: gatewayCookie);
      return await _readConnection(
        transport,
        token: token,
        deviceId: deviceId,
        username: '',
        gatewayCookie: gatewayCookie,
      );
    } catch (error) {
      if (token != null && token.isNotEmpty) {
        try {
          await transport.post('/v/api/v1/user/logout', body: const <String, Object?>{});
        } catch (_) {
          /* Preserve authorization failure. */
        }
      }
      if (error is FnTVApiException) {
        throw MediaServerAuthException('FN TV authorization was rejected (code ${error.code})');
      }
      rethrow;
    } finally {
      transport.close();
    }
  }

  Future<FnTVConnection> _readConnection(
    FnTVTransport transport, {
    required String token,
    required String deviceId,
    required String username,
    String? gatewayCookie,
  }) async {
    final user = _object(await transport.get('/v/api/v1/user/info'));
    final config = _object(await transport.get('/v/api/v1/sys/config'));
    final serverId = _string(config['server_guid']);
    final userId = _string(user['guid']);
    if (serverId.isEmpty || userId.isEmpty) {
      throw const MediaServerUrlException('FN TV server did not provide stable server and user identities');
    }
    return FnTVConnection(
      id: 'fntv-$serverId/$userId',
      createdAt: DateTime.now(),
      lastAuthenticatedAt: DateTime.now(),
      baseUrl: transport.baseUri.toString(),
      serverMachineId: serverId,
      serverName: _string(config['server_name'], fallback: _string(config['name'], fallback: transport.baseUri.host)),
      userId: userId,
      userName: _string(user['nickname'], fallback: _string(user['username'], fallback: username)),
      accessToken: token,
      deviceId: deviceId,
      isAdministrator: user['is_admin'] == 1 || user['is_admin'] == true || user['is_admin'] == '1',
      cookie: gatewayCookie,
      avatar: user['avatar'] is String ? user['avatar'] as String : null,
    );
  }

  Future<void> logout(FnTVConnection session) async {
    final transport = FnTVTransport(
      baseUrl: session.baseUrl,
      token: session.accessToken,
      cookie: session.cookie,
      client: clientFactory?.call(),
      signer: signer,
    );
    try {
      await transport.post('/v/api/v1/user/logout', body: const <String, Object?>{});
    } finally {
      transport.close();
    }
  }

  static Map<String, dynamic> _object(Object? value) {
    if (value is Map<String, dynamic>) return value;
    throw const MediaServerAuthException('FN TV authentication returned invalid account metadata');
  }

  static String _string(Object? value, {String fallback = ''}) {
    final text = value is String ? value.trim() : '';
    return text.isEmpty ? fallback : text;
  }
}
