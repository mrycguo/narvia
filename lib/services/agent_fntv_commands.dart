import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../connection/connection.dart';
import '../connection/connection_registry.dart';
import '../profiles/active_profile_binder.dart';
import '../profiles/active_profile_provider.dart';
import '../profiles/profile.dart';
import '../profiles/profile_connection.dart';
import '../screens/settings/connection_persistence.dart';
import 'agent_control_protocol.dart';
import 'fntv/fntv_auth_service.dart';
import 'playback_coordinator.dart';
import 'storage_service.dart';

/// Authenticated VM-service adapter to the normal FN connection owners.
/// It has no listener of its own and is unreachable in release builds.
class AgentFnTVCommands {
  Future<Object?> handle(String command, Map<String, dynamic> arguments, AgentCommandContext owner) async {
    owner.checkCurrent();
    final context = owner.context;
    if (command == 'connection.fntv.logout') {
      if (PlaybackCoordinator.instance.hasVideoSession) {
        throw const AgentControlException('playbackActive', 'Stop playback before signing out.');
      }
      final id = agentString(arguments, 'connectionId');
      final registry = context.read<ConnectionRegistry>();
      final active = context.read<ActiveProfileProvider>();
      final binder = context.read<ActiveProfileBinder>();
      final connection = await registry.get(id);
      owner.checkCurrent();
      if (connection is! FnTVConnection) {
        throw const AgentControlException('invalidArguments', 'An FN TV connection is required.');
      }
      await FnTVAuthService().logout(connection);
      await registry.remove(id);
      if (active.activeId != null) await binder.rebindIfActive(active.activeId!);
      return {'signedOut': true};
    }
    final address = agentString(arguments, 'address');
    final username = agentString(arguments, 'username');
    final password = agentString(arguments, 'password');
    final accessCode = arguments['accessCode'] == null ? null : agentString(arguments, 'accessCode');
    final active = context.read<ActiveProfileProvider>();
    // The adapter never chooses a different existing user's profile for them.
    if (active.active == null && active.profiles.isNotEmpty) {
      throw const AgentControlException('noActiveSession', 'Select an existing profile before signing in.');
    }
    final binder = context.read<ActiveProfileBinder>();
    final deviceId = await context.read<StorageService>().getOrCreateClientIdentifier();
    owner.checkCurrent();
    final auth = FnTVAuthService();
    final connection = await auth.authenticateByName(
      baseUrl: address,
      username: username,
      password: password,
      accessCode: accessCode,
      deviceId: deviceId,
    );
    var persisted = false;
    try {
      owner.checkCurrent();
      if (!context.mounted) throw const AgentControlException('sessionChanged', 'The connection owner changed.');
      final first = active.active == null
          ? Profile.local(
              id: 'local-${const Uuid().v4()}',
              displayName: connection.userName,
              sortOrder: DateTime.now().millisecondsSinceEpoch,
              createdAt: DateTime.now(),
            )
          : null;
      final profile = active.active ?? first!;
      await persistAndBindConnection(
        context: context,
        connection: connection,
        firstRunProfile: first,
        bindToProfile: ProfileConnection(
          profileId: profile.id,
          connectionId: connection.id,
          userToken: connection.accessToken,
          userIdentifier: connection.userId,
          tokenAcquiredAt: DateTime.now(),
        ),
      );
      persisted = true;
      await binder.rebindIfActive(profile.id);
      return {'connectionId': connection.id, 'serverId': connection.scopedServerId, 'profileId': profile.id};
    } finally {
      if (!persisted) {
        try {
          await auth.logout(connection);
        } catch (_) {
          /* Preserve the original failure. */
        }
      }
    }
  }
}
