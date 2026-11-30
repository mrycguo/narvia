import 'dart:convert';

import '../credential_vault.dart';
import '../sensitive_prefs.dart';
import '../settings_service.dart';

class FnTVLoginHistoryEntry {
  const FnTVLoginHistoryEntry({
    required this.id,
    required this.address,
    required this.username,
    required this.fnConnect,
    required this.browserSignIn,
    this.protectedPassword,
  });

  final String id;
  final String address;
  final String username;
  final bool fnConnect;
  final bool browserSignIn;
  final String? protectedPassword;

  Future<String?> password() async {
    final value = protectedPassword;
    // Never interpret hand-edited plaintext as a remembered credential.
    if (value == null || !CredentialVault.isProtected(value)) return null;
    return CredentialVault.reveal(value);
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'address': address,
    'username': username,
    'fnConnect': fnConnect,
    'browserSignIn': browserSignIn,
    if (protectedPassword != null) 'password': protectedPassword,
  };
}

/// Authentication history contains no access tokens, gateway grants or cookies.
/// Only a password explicitly remembered by the user is encrypted and retained.
class FnTVLoginHistory {
  static final _pref = JsonPref<List<dynamic>>(
    fnTVLoginHistoryPrefKey,
    defaultValue: const [],
    encode: jsonEncode,
    decode: (value) => List<dynamic>.from(value as List),
  );

  static Future<List<FnTVLoginHistoryEntry>> read() async {
    final settings = await SettingsService.getInstance();
    return settings
        .read(_pref)
        .whereType<Map>()
        .where((row) => row['id'] is String && row['address'] is String && row['username'] is String)
        .map(
          (row) => FnTVLoginHistoryEntry(
            id: row['id'] as String,
            address: row['address'] as String,
            username: row['username'] as String,
            fnConnect: row['fnConnect'] == true,
            browserSignIn: row['browserSignIn'] == true,
            protectedPassword: row['password'] is String ? row['password'] as String : null,
          ),
        )
        .toList();
  }

  static Future<void> save({
    required String id,
    required String address,
    required String username,
    required bool fnConnect,
    required bool browserSignIn,
    String? password,
  }) async {
    final entry = FnTVLoginHistoryEntry(
      id: id,
      address: address,
      username: username,
      fnConnect: fnConnect,
      browserSignIn: browserSignIn,
      protectedPassword: !browserSignIn && password != null && password.isNotEmpty
          ? await CredentialVault.protect(password)
          : null,
    );
    final settings = await SettingsService.getInstance();
    final entries = [entry, ...(await read()).where((row) => row.id != id)];
    await settings.write(_pref, entries.map((row) => row.toJson()).toList());
  }

  static Future<void> remove(String id) async {
    final settings = await SettingsService.getInstance();
    final entries = (await read()).where((row) => row.id != id);
    await settings.write(_pref, entries.map((row) => row.toJson()).toList());
  }
}
