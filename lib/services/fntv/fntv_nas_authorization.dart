import 'package:http/http.dart' as http;

import '../../exceptions/media_server_exceptions.dart';
import 'fntv_gateway_service.dart';
import 'fntv_transport.dart';

/// The NAS, not the media app, owns the password form and the OAuth grant.
/// Only a code from this exact configured origin can be exchanged by Narvia.
class FnTVNasAuthorization {
  const FnTVNasAuthorization({required this.baseUrl, required this.signInUrl, this.gatewayCookie});
  final String baseUrl;
  final Uri signInUrl;
  final String? gatewayCookie;

  Uri get origin => Uri.parse(baseUrl).originUri;

  bool acceptsPage(Uri uri) =>
      const {'http', 'https'}.contains(uri.scheme) &&
      uri.hasAuthority &&
      uri.userInfo.isEmpty &&
      uri.origin == origin.origin;

  String? codeFromRedirect(Uri uri) {
    if (!acceptsPage(uri) || uri.path != '${Uri.parse(baseUrl).path}/v/oauth/result') return null;
    final code = uri.queryParameters['code'];
    return code != null && code.isNotEmpty && code.length <= 8192 ? code : null;
  }

  static Future<FnTVNasAuthorization> prepare({
    required String baseUrl,
    String? accessCode,
    http.Client Function()? clientFactory,
  }) async {
    baseUrl = FnTVGatewayService.resolveAddress(baseUrl);
    String? cookie;
    if (accessCode != null && accessCode.trim().isNotEmpty) {
      final grant = await FnTVGatewayService(
        clientFactory: clientFactory,
      ).establish(baseUrl: baseUrl, accessCode: accessCode);
      baseUrl = grant.baseUrl;
      cookie = grant.cookie;
    }
    final transport = FnTVTransport(baseUrl: baseUrl, cookie: cookie, client: clientFactory?.call());
    try {
      final config = await transport.get('/v/api/v1/sys/config');
      final oauth = config is Map ? config['nas_oauth'] : null;
      final appId = oauth is Map ? oauth['app_id'] : null;
      if (appId is! String || appId.trim().isEmpty) {
        throw const MediaServerAuthException('FN TV did not provide NAS authorization configuration');
      }
      final configured = oauth is Map ? oauth['url'] : null;
      final target = configured is String && configured.isNotEmpty && configured != '://'
          ? FnTVGatewayService.resolveAddress(configured)
          : baseUrl;
      final base = Uri.parse(target);
      if (Uri.parse(baseUrl).scheme == 'https' && base.scheme != 'https') {
        throw const MediaServerUrlException('NAS authorization cannot downgrade HTTPS');
      }
      // Gateway grants are host-bound. Never forward one to a configured NAS
      // endpoint on a different host; that page must establish its own grant.
      if (base.host != Uri.parse(baseUrl).host) cookie = null;
      return FnTVNasAuthorization(
        baseUrl: target,
        gatewayCookie: cookie,
        signInUrl: Uri.parse(
          '$target/signin',
        ).replace(queryParameters: {'client_id': appId, 'redirect_uri': '$target/v/oauth/result'}),
      );
    } finally {
      transport.close();
    }
  }
}

extension on Uri {
  Uri get originUri => Uri(scheme: scheme, host: host, port: hasPort ? port : null);
}
