import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../exceptions/media_server_exceptions.dart';
import '../../utils/log_redaction_manager.dart';
import '../../utils/platform_http_client_stub.dart'
    if (dart.library.io) '../../utils/platform_http_client_io.dart'
    as platform;
import 'fntv_transport.dart';

class FnTVGatewayGrant {
  const FnTVGatewayGrant({required this.baseUrl, required this.cookie});
  final String baseUrl;
  final String cookie;
}

/// Access-code verification is an unsigned gateway operation, distinct from
/// the signed TV API. No NAS token is present during redirects or verification.
class FnTVGatewayService {
  FnTVGatewayService({this.clientFactory});
  final http.Client Function()? clientFactory;

  static String resolveAddress(String input, {bool fnConnect = false}) {
    final value = input.trim();
    if (value.isEmpty) throw const MediaServerUrlException('FN TV address is empty');
    final address = value.contains('://')
        ? value
        : fnConnect
        ? value.contains('.')
              ? 'https://$value'
              : 'https://5ddd.com/${Uri.encodeComponent(value)}'
        : 'http://$value';
    final uri = Uri.tryParse(address);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.hasQuery ||
        !const {'http', 'https'}.contains(uri.scheme)) {
      throw const MediaServerUrlException('Invalid FN TV address');
    }
    return address.replaceFirst(RegExp(r'/+$'), '');
  }

  Future<FnTVGatewayGrant> establish({required String baseUrl, required String accessCode}) async {
    final base = Uri.parse(resolveAddress(baseUrl));
    final code = accessCode.trim();
    if (code.isEmpty) return FnTVGatewayGrant(baseUrl: baseUrl, cookie: '');
    LogRedactionManager.registerCustomValue(code);
    LogRedactionManager.registerCustomValue(base64Encode(utf8.encode(code)));
    final client = clientFactory?.call() ?? platform.createPlatformClient();
    final cookies = <String, (String, String)>{};
    var uri = base.replace(path: '/access_code_verify', query: null, fragment: null);
    try {
      for (var redirect = 0; redirect <= 5; redirect++) {
        final request = http.Request('GET', uri)..followRedirects = false;
        request.headers.addAll({
          'x-access-code': base64Encode(utf8.encode(code)),
          'x-access-source': 'web',
          if (FnTVTransport.isRelayHost(uri.host)) 'Cookie': 'mode=relay',
        });
        final response = await client.send(request).timeout(const Duration(seconds: 15));
        await response.stream.listen(null).cancel();
        for (final part in (response.headers['set-cookie'] ?? '').split(RegExp(r',(?=\s*[^;,=\s]+=)'))) {
          final pair = part.split(';').first.trim();
          final equals = pair.indexOf('=');
          if (equals <= 0) continue;
          final name = pair.substring(0, equals).trim();
          if (const {'mode', 'trim-mc-token'}.contains(name.toLowerCase())) continue;
          cookies[name.toLowerCase()] = (name, pair.substring(equals + 1));
        }
        if (const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
          final location = response.headers['location'];
          if (redirect == 5 || location == null) {
            throw const MediaServerUrlException('FN TV gateway redirect limit reached');
          }
          final next = uri.resolve(location);
          final trustedHost =
              next.host == uri.host || (FnTVTransport.isRelayHost(uri.host) && FnTVTransport.isRelayHost(next.host));
          if (!trustedHost ||
              !const {'http', 'https'}.contains(next.scheme) ||
              next.userInfo.isNotEmpty ||
              next.hasFragment ||
              (uri.scheme == 'https' && next.scheme != 'https')) {
            throw const MediaServerUrlException('FN TV gateway refused an unsafe redirect');
          }
          uri = next;
          continue;
        }
        if (response.statusCode < 200 || response.statusCode >= 300 || cookies.isEmpty) {
          throw const MediaServerAuthException('FN TV gateway did not grant access');
        }
        final cookie = cookies.values.map((entry) => '${entry.$1}=${entry.$2}').join('; ');
        LogRedactionManager.registerCustomValue(cookie);
        final resolved = FnTVTransport.isRelayHost(base.host)
            ? base
            : base.replace(scheme: uri.scheme, host: uri.host, port: uri.hasPort ? uri.port : null);
        return FnTVGatewayGrant(baseUrl: resolved.toString().replaceFirst(RegExp(r'/+$'), ''), cookie: cookie);
      }
      throw const MediaServerUrlException('FN TV gateway redirect limit reached');
    } finally {
      client.close();
    }
  }
}
