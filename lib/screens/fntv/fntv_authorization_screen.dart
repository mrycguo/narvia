import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../../i18n/strings.g.dart';
import '../../utils/certificate_trust.dart';
import '../../services/fntv/fntv_auth_service.dart';
import '../../services/fntv/fntv_authorization_script.dart';
import '../../services/fntv/fntv_nas_authorization.dart';

class FnTVAuthorizationScreen extends StatefulWidget {
  const FnTVAuthorizationScreen({super.key, required this.flow, required this.deviceId});
  final FnTVNasAuthorization flow;
  final String deviceId;

  @override
  State<FnTVAuthorizationScreen> createState() => _FnTVAuthorizationScreenState();
}

class _FnTVAuthorizationScreenState extends State<FnTVAuthorizationScreen> {
  final _handlerName = 'narvia_${const Uuid().v4().replaceAll('-', '')}';
  final _auth = FnTVAuthService();
  InAppWebViewController? _controller;
  WebViewEnvironment? _environment;
  Directory? _dataDirectory;
  late final Future<void> _ready = _prepareEnvironment();
  bool _exchanging = false;
  String? _error;

  Future<void> _prepareEnvironment() async {
    if (!Platform.isWindows) return;
    final support = await getApplicationSupportDirectory();
    final parent = Directory('${support.path}/fntv-authorization');
    await parent.create(recursive: true);
    _dataDirectory = await parent.createTemp('session-');
    _environment = await WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(userDataFolder: _dataDirectory!.path),
    );
  }

  @override
  void dispose() {
    unawaited(_releaseEnvironment());
    super.dispose();
  }

  Future<void> _releaseEnvironment() async {
    try {
      await _ready;
      await _environment?.dispose();
      if (_dataDirectory != null && await _dataDirectory!.exists()) await _dataDirectory!.delete(recursive: true);
    } catch (_) {
      /* WebView2 can finish releasing its private cache after route disposal. */
    }
  }

  Future<void> _complete(String code) async {
    if (_exchanging || !mounted || code.isEmpty || code.length > 8192) return;
    setState(() {
      _exchanging = true;
      _error = null;
    });
    try {
      final connection = await _auth.authenticateByCode(
        baseUrl: widget.flow.baseUrl,
        code: code,
        deviceId: widget.deviceId,
        gatewayCookie: widget.flow.gatewayCookie,
      );
      if (!mounted) {
        try {
          await _auth.logout(connection);
        } catch (_) {
          /* No canceled session is persisted. */
        }
        return;
      }
      Navigator.of(context).pop(connection);
    } catch (_) {
      if (mounted) {
        setState(() {
          _exchanging = false;
          _error = t.fntv.signInError;
        });
      }
    }
  }

  void _redirect(Uri? uri) {
    if (uri == null) return;
    final code = widget.flow.codeFromRedirect(uri);
    if (code != null) unawaited(_complete(code));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(t.fntv.browserSignIn),
      bottom: PreferredSize(
        preferredSize: const Size.fromHeight(28),
        child: Padding(padding: const EdgeInsets.only(bottom: 8), child: Text(widget.flow.origin.toString())),
      ),
    ),
    body: Column(
      children: [
        if (_exchanging) const LinearProgressIndicator(),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ),
                TextButton(
                  onPressed: () {
                    setState(() => _error = null);
                    unawaited(_controller?.loadUrl(urlRequest: URLRequest(url: WebUri.uri(widget.flow.signInUrl))));
                  },
                  child: Text(t.common.retry),
                ),
              ],
            ),
          ),
        Expanded(
          child: FutureBuilder<void>(
            future: _ready,
            builder: (context, snapshot) {
              if (snapshot.hasError) return Center(child: Text(t.fntv.browserUnavailable));
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              return InAppWebView(
                webViewEnvironment: _environment,
                initialUrlRequest: URLRequest(url: WebUri.uri(widget.flow.signInUrl)),
                initialSettings: InAppWebViewSettings(
                  incognito: true,
                  cacheEnabled: false,
                  javaScriptEnabled: true,
                  javaScriptHandlersForMainFrameOnly: true,
                  javaScriptHandlersOriginAllowList: {'^${RegExp.escape(widget.flow.origin.origin)}\$'},
                  useShouldOverrideUrlLoading: true,
                  allowFileAccess: false,
                  allowContentAccess: false,
                  supportMultipleWindows: false,
                ),
                initialUserScripts: UnmodifiableListView([
                  UserScript(
                    source: fnTVAuthorizationScript(widget.flow, _handlerName),
                    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                    forMainFrameOnly: true,
                  ),
                ]),
                onWebViewCreated: (controller) {
                  _controller = controller;
                  controller.addJavaScriptHandler(
                    handlerName: _handlerName,
                    callback: (JavaScriptHandlerFunctionData data) {
                      if (!data.isMainFrame ||
                          !widget.flow.acceptsPage(Uri.parse(data.origin.toString())) ||
                          data.args.length != 1) {
                        return null;
                      }
                      final code = data.args.single;
                      if (code is String) unawaited(_complete(code));
                      return null;
                    },
                  );
                },
                shouldOverrideUrlLoading: (controller, action) async {
                  final url = action.request.url;
                  if (url == null || !widget.flow.acceptsPage(Uri.parse(url.toString()))) {
                    return NavigationActionPolicy.CANCEL;
                  }
                  if (action.isForMainFrame) _redirect(Uri.parse(url.toString()));
                  return NavigationActionPolicy.ALLOW;
                },
                onUpdateVisitedHistory: (controller, url, _) =>
                    _redirect(url == null ? null : Uri.parse(url.toString())),
                onLoadStop: (controller, url) => _redirect(url == null ? null : Uri.parse(url.toString())),
                onReceivedError: (controller, request, error) {
                  if (request.isForMainFrame == true && mounted) setState(() => _error = t.fntv.browserUnavailable);
                },
                onReceivedServerTrustAuthRequest: (controller, challenge) async {
                  final space = challenge.protectionSpace;
                  final der = space.sslCertificate?.x509Certificate?.encoded;
                  final port = space.port ?? 443;
                  final allowed =
                      der != null &&
                      space.host == widget.flow.origin.host &&
                      port == widget.flow.origin.port &&
                      CertificateTrust.acceptsServerCertificateDer(der, space.host, port);
                  return ServerTrustAuthResponse(
                    action: allowed ? ServerTrustAuthResponseAction.PROCEED : ServerTrustAuthResponseAction.CANCEL,
                  );
                },
                onCreateWindow: (controller, action) async => false,
              );
            },
          ),
        ),
      ],
    ),
  );
}
