import 'dart:convert';

import '../settings_service.dart';

class FnTVPlaybackPreferences {
  const FnTVPlaybackPreferences({this.forceH264 = false, this.forceSdr = false});
  final bool forceH264;
  final bool forceSdr;

  static final _preferences = JsonPref<Map<String, dynamic>>(
    'fntv_playback_preferences',
    defaultValue: const {},
    encode: json.encode,
    decode: (value) => Map<String, dynamic>.from(value as Map),
  );

  static FnTVPlaybackPreferences read(String accountScope) {
    final value = SettingsService.instanceOrNull?.read(_preferences)[accountScope];
    return value is Map
        ? FnTVPlaybackPreferences(forceH264: value['forceH264'] == true, forceSdr: value['forceSdr'] == true)
        : const FnTVPlaybackPreferences();
  }

  Future<void> save(String accountScope) async {
    final settings = await SettingsService.getInstance();
    await settings.write(_preferences, {
      ...settings.read(_preferences),
      accountScope: {'forceH264': forceH264, 'forceSdr': forceSdr},
    });
  }
}
