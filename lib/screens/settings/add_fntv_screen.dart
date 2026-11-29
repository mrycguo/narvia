import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../../connection/connection.dart';
import '../../focus/focusable_button.dart';
import '../../focus/focusable_text_field.dart';
import '../../i18n/strings.g.dart';
import '../../profiles/active_profile_binder.dart';
import '../../profiles/active_profile_provider.dart';
import '../../profiles/profile.dart';
import '../../profiles/profile_connection.dart';
import '../../services/fntv/fntv_auth_service.dart';
import '../../services/fntv/fntv_gateway_service.dart';
import '../../services/fntv/fntv_nas_authorization.dart';
import '../../utils/platform_detector.dart';
import '../fntv/fntv_authorization_screen.dart';
import '../../services/storage_service.dart';
import '../../widgets/focused_scroll_scaffold.dart';
import '../profile/profile_switch_screen.dart';
import 'connection_persistence.dart';

class AddFnTVScreen extends StatefulWidget {
  const AddFnTVScreen({super.key, this.targetProfile});
  final Profile? targetProfile;
  @override
  State<AddFnTVScreen> createState() => _AddFnTVScreenState();
}

class _AddFnTVScreenState extends State<AddFnTVScreen> {
  final _url = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _accessCode = TextEditingController();
  final _form = GlobalKey<FormState>();
  bool _fnConnect = false;
  bool _browserSignIn = false;
  bool _busy = false;
  bool _rememberPassword = false;
  String? _error;

  @override
  void dispose() {
    _url.dispose();
    _username.dispose();
    _password.dispose();
    _accessCode.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    if (_busy) return;
    if ([
      _url.text,
      if (!_browserSignIn) ...[_username.text, _password.text],
    ].any((value) => value.trim().isEmpty)) {
      setState(() => _error = t.fntv.requiredField);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final auth = FnTVAuthService();
    FnTVConnection? connection;
    var persisted = false;
    try {
      final storage = context.read<StorageService>();
      final input = _url.text.trim();
      final baseUrl = FnTVGatewayService.resolveAddress(input, fnConnect: _fnConnect);
      final deviceId = await storage.getOrCreateClientIdentifier();
      if (_browserSignIn) {
        final flow = await FnTVNasAuthorization.prepare(baseUrl: baseUrl, accessCode: _accessCode.text);
        if (!mounted) return;
        connection = await Navigator.of(context).push<FnTVConnection>(
          MaterialPageRoute(
            builder: (_) => FnTVAuthorizationScreen(flow: flow, deviceId: deviceId),
          ),
        );
        if (connection == null) return;
      } else {
        connection = await auth.authenticateByName(
          baseUrl: baseUrl,
          username: _username.text.trim(),
          password: _password.text,
          accessCode: _accessCode.text,
          deviceId: deviceId,
        );
      }
      if (!mounted) return;
      if (!_browserSignIn && _rememberPassword) connection = connection.copyWith(rememberedPassword: _password.text);
      final active = context.read<ActiveProfileProvider>();
      await active.initialize();
      if (!mounted) return;
      var profile = widget.targetProfile ?? active.active;
      if (profile == null && active.profiles.isNotEmpty) {
        await Navigator.of(
          context,
          rootNavigator: true,
        ).push<bool>(MaterialPageRoute(builder: (_) => const ProfileSwitchScreen(requireSelection: true)));
        if (!mounted) return;
        profile = active.active;
        if (profile == null) return;
      }
      Profile? firstRunProfile;
      if (profile == null) {
        firstRunProfile = Profile.local(
          id: 'local-${const Uuid().v4()}',
          displayName: connection.userName,
          sortOrder: DateTime.now().millisecondsSinceEpoch,
          createdAt: DateTime.now(),
        );
        profile = firstRunProfile;
      }
      await persistAndBindConnection(
        context: context,
        connection: connection,
        firstRunProfile: firstRunProfile,
        bindToProfile: ProfileConnection(
          profileId: profile.id,
          connectionId: connection.id,
          userToken: connection.accessToken,
          userIdentifier: connection.userId,
          tokenAcquiredAt: DateTime.now(),
        ),
      );
      persisted = true;
      _password.clear();
      if (!mounted) return;
      await context.read<ActiveProfileBinder>().rebindIfActive(profile.id);
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      // Server error bodies and entered credentials are never reflected in UI.
      if (mounted) setState(() => _error = t.fntv.signInError);
    } finally {
      if (!persisted && connection != null) {
        try {
          await auth.logout(connection);
        } catch (_) {
          /* Keep the original sign-in error. */
        }
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => FocusedScrollScaffold(
    title: Text(t.fntv.name),
    slivers: [
      SliverPadding(
        padding: const EdgeInsets.all(24),
        sliver: SliverToBoxAdapter(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Form(
                key: _form,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!PlatformDetector.isAppleTV())
                      SwitchListTile(
                        value: _browserSignIn,
                        onChanged: _busy
                            ? null
                            : (value) => setState(() {
                                _browserSignIn = value;
                                _error = null;
                              }),
                        title: Text(t.fntv.browserSignIn),
                        subtitle: Text(t.fntv.browserDescription),
                        contentPadding: EdgeInsets.zero,
                      ),
                    SwitchListTile(
                      value: _fnConnect,
                      onChanged: _busy ? null : (value) => setState(() => _fnConnect = value),
                      title: const Text('FN Connect'),
                      contentPadding: EdgeInsets.zero,
                    ),
                    FocusableTextField(
                      controller: _url,
                      enabled: !_busy,
                      autofocus: true,
                      decoration: InputDecoration(
                        labelText: _fnConnect ? t.fntv.fnId : t.fntv.serverAddress,
                        hintText: 'http://192.168.1.100:8005',
                      ),
                      keyboardType: TextInputType.url,
                      textInputAction: TextInputAction.next,
                    ),
                    if (!_browserSignIn) ...[
                      const SizedBox(height: 16),
                      FocusableTextField(
                        controller: _username,
                        enabled: !_busy,
                        decoration: InputDecoration(labelText: t.addServer.username),
                        textInputAction: TextInputAction.next,
                      ),
                      const SizedBox(height: 16),
                      FocusableTextField(
                        controller: _password,
                        enabled: !_busy,
                        obscureText: true,
                        decoration: InputDecoration(labelText: t.addServer.password),
                        textInputAction: TextInputAction.done,
                        onSubmitted: (_) => _signIn(),
                      ),
                    ],
                    const SizedBox(height: 16),
                    FocusableTextField(
                      controller: _accessCode,
                      enabled: !_busy,
                      obscureText: true,
                      decoration: InputDecoration(labelText: t.fntv.accessCode),
                      textInputAction: TextInputAction.next,
                    ),
                    const SizedBox(height: 12),
                    if (!_browserSignIn)
                      CheckboxListTile(
                        value: _rememberPassword,
                        onChanged: _busy ? null : (value) => setState(() => _rememberPassword = value ?? false),
                        title: Text(t.fntv.rememberPassword),
                        contentPadding: EdgeInsets.zero,
                      ),
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                      ),
                    const SizedBox(height: 16),
                    FocusableButton(
                      onPressed: _busy ? null : _signIn,
                      child: FilledButton(
                        onPressed: _busy ? null : _signIn,
                        child: _busy
                            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                            : Text(t.addServer.signIn),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ],
  );
}
