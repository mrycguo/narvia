import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/connection/connection.dart';
import 'package:plezy/connection/connection_registry.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/ids.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/credential_vault.dart';
import 'package:plezy/services/fntv/fntv_api_cache.dart';

import '../../test_helpers/prefs.dart';

FnTVConnection connection(String user) => FnTVConnection(
  id: 'fntv-server/$user',
  baseUrl: 'http://nas.test:8005',
  serverMachineId: 'server',
  serverName: 'Test NAS',
  userId: user,
  userName: user,
  accessToken: 'token-$user',
  cookie: 'os-access-code=grant-$user',
  rememberedPassword: 'password-$user',
  deviceId: 'test-device',
  createdAt: DateTime.utc(2026),
);

void main() {
  late AppDatabase db;
  setUp(() {
    resetSharedPreferencesForTest();
    CredentialVault.resetKeyForTesting();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    FnTVApiCache.initialize(db);
  });
  tearDown(() async {
    await db.close();
    CredentialVault.resetKeyForTesting();
  });

  test('FN TV has its own discriminator and neutral media JSON round trip', () {
    expect(MediaBackend.fromId('fntv'), MediaBackend.fntv);
    expect(MediaBackend.fromString('fntv'), MediaBackend.fntv);
    expect(MediaBackend.fntv.usesMediaBrowserApi, isFalse);
    expect(MediaBackend.fntv.dialect, isNull);
    final item = MediaItem(
      id: 'movie',
      backend: MediaBackend.fntv,
      kind: MediaKind.movie,
      title: 'A movie',
      serverId: connection('alice').scopedServerId,
    );
    final restored = MediaItem.fromJson(jsonDecode(jsonEncode(item.toJson())) as Map<String, dynamic>);
    expect(restored, isA<FnTVMediaItem>());
    expect(restored.backend, MediaBackend.fntv);
    expect(restored.copyWith(title: 'Changed').title, 'Changed');
  });

  test('registry encrypts every FN TV secret and restores the same identity', () async {
    final registry = ConnectionRegistry(db);
    final original = connection('alice');
    await registry.upsert(original);
    final stored = await db.select(db.connections).getSingle();
    for (final secret in [original.accessToken, original.cookie!, original.rememberedPassword!]) {
      expect(stored.configJson.contains(secret), isFalse);
    }
    final config = jsonDecode(stored.configJson) as Map<String, dynamic>;
    for (final key in ['accessToken', 'cookie', 'rememberedPassword']) {
      expect(CredentialVault.isProtected(config[key] as String), isTrue);
    }
    final restored = await registry.get(original.id) as FnTVConnection;
    expect(restored.scopedServerId, original.scopedServerId);
    expect(restored.accessToken, original.accessToken);
    expect(restored.cookie, original.cookie);
    expect(restored.rememberedPassword, original.rememberedPassword);
    expect(restored.copyWith(baseUrl: 'https://changed.test').scopedServerId, original.scopedServerId);
    expect(restored.copyWith(clearRememberedPassword: true).rememberedPassword, isNull);
  });

  test('same NAS and item ID never cross account watch or pinned-cache state', () async {
    final alice = ServerId(connection('alice').scopedServerId);
    final bob = ServerId(connection('bob').scopedServerId);
    final cache = FnTVApiCache.instance;
    for (final scope in [alice, bob]) {
      await cache.putMetadata(
        scope,
        MediaItem.fntv(id: 'same-item', kind: MediaKind.movie, serverId: scope, title: scope.value, viewCount: 0),
      );
      await cache.pinForOffline(scope, 'same-item');
    }
    await cache.applyWatchState(serverId: alice, itemId: 'same-item', isWatched: true, viewOffsetMs: 1234);
    expect((await cache.getMetadata(alice, 'same-item'))!.isWatched, isTrue);
    expect((await cache.getMetadata(bob, 'same-item'))!.isWatched, isFalse);
    final visible = await cache.getAllPinnedMetadata(cacheServerIds: {bob});
    expect(visible, hasLength(1));
    expect(visible.values.single.serverId, bob);
    await cache.deleteForItem(alice, 'same-item');
    expect(await cache.getMetadata(alice, 'same-item'), isNull);
    expect(await cache.getMetadata(bob, 'same-item'), isNotNull);
  });

  test('cache refuses a metadata write to a different account namespace', () async {
    final alice = ServerId(connection('alice').scopedServerId);
    final item = MediaItem.fntv(id: 'item', kind: MediaKind.movie, serverId: connection('bob').scopedServerId);
    await expectLater(FnTVApiCache.instance.putMetadata(alice, item), throwsArgumentError);
  });

  test('lost credentials demand reauthentication and do not become plaintext migrations', () async {
    final protected = await CredentialVault.protectConnectionConfig('fntv', connection('alice').toConfigJson());
    resetSharedPreferencesForTest();
    CredentialVault.resetKeyForTesting();
    final result = await CredentialVault.revealConnectionConfig('fntv', Map<String, dynamic>.from(protected));
    expect(result.config['accessToken'], '');
    expect(result.config['cookie'], '');
    expect(result.config['rememberedPassword'], '');
    expect(result.migrated, isFalse);
  });
}
