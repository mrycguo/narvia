import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/credential_vault.dart';
import 'package:plezy/services/fntv/fntv_login_history.dart';
import 'package:plezy/services/sensitive_prefs.dart';
import 'package:plezy/services/settings_service.dart';

import '../../test_helpers/prefs.dart';

void main() {
  setUp(() {
    resetSharedPreferencesForTest();
    SettingsService.resetForTesting();
    CredentialVault.invalidateCache();
  });

  test('remembered password survives restart encrypted and is classified as sensitive', () async {
    await FnTVLoginHistory.save(
      id: 'nas/user',
      address: 'https://nas.test',
      username: 'viewer',
      fnConnect: false,
      browserSignIn: false,
      password: 'private-password',
    );
    final settings = await SettingsService.getInstance();
    final stored = settings.prefs.getString(fnTVLoginHistoryPrefKey)!;
    expect(stored, isNot(contains('private-password')));
    expect(stored, contains('enc:v1:'));
    expect(isSensitivePrefKey(fnTVLoginHistoryPrefKey), isTrue);
    SettingsService.resetForTesting();
    CredentialVault.invalidateCache();
    final history = await FnTVLoginHistory.read();
    expect(history.single.address, 'https://nas.test');
    expect(await history.single.password(), 'private-password');
  });

  test('forgetting and removing history clear passwords without removing other accounts', () async {
    for (final id in ['nas/alice', 'nas/bob']) {
      await FnTVLoginHistory.save(
        id: id,
        address: 'FN-ID',
        username: id,
        fnConnect: true,
        browserSignIn: false,
        password: 'remembered-$id',
      );
    }
    await FnTVLoginHistory.save(
      id: 'nas/alice',
      address: 'FN-ID',
      username: 'alice',
      fnConnect: true,
      browserSignIn: true,
      password: 'must-not-be-stored',
    );
    var history = await FnTVLoginHistory.read();
    expect(history.map((row) => row.id), ['nas/alice', 'nas/bob']);
    expect(await history.first.password(), isNull);
    expect(history.first.browserSignIn, isTrue);
    await FnTVLoginHistory.remove('nas/bob');
    history = await FnTVLoginHistory.read();
    expect(history.single.id, 'nas/alice');
    final settings = await SettingsService.getInstance();
    final stored = settings.prefs.getString(fnTVLoginHistoryPrefKey)!;
    expect(stored, isNot(contains('enc:v1:')));
    expect(stored, isNot(contains('must-not-be-stored')));
  });
}
