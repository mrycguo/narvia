import 'dart:convert';

import '../../exceptions/media_server_exceptions.dart';
import '../../media/account_preferences.dart';
import '../../media/account_preferences_source.dart';
import '../../media/media_server_user_profile.dart';
import 'fntv_transport.dart';

/// Account-scoped Narvia preferences use FN TV's user data store under an
/// independent key. Existing web-client settings and unrelated fields survive.
class FnTVAccountPreferencesSource extends AccountPreferencesSource {
  FnTVAccountPreferencesSource(this.transport);
  final FnTVTransport transport;
  static const storageKey = 'narvia.account-preferences.v1';
  @override
  AccountPreferencesCapabilities get capabilities => AccountPreferencesCapabilities.fntv;

  Future<Map<String, dynamic>> _readData() async {
    final Object? response;
    try {
      response = await transport.post('/v/api/v1/user/getData', body: {'key': storageKey});
    } on FnTVApiException catch (error) {
      // FN TV returns -6 until this user has saved this independent key.
      // Only reads treat it as absent; failed writes still reach the caller.
      if (error.code == -6) return {};
      rethrow;
    }
    if (response == null) return {};
    if (response is! Map<String, dynamic>) throw const FormatException('FN TV user preferences have an invalid shape');
    final value = response['value'];
    if (value == null || value == '') return {};
    final parsed = value is String ? jsonDecode(value) : value;
    if (parsed is! Map<String, dynamic>) throw const FormatException('FN TV user preferences have an invalid shape');
    return parsed;
  }

  static AccountPreferences _map(Map<String, dynamic> data) => AccountPreferences(
    preferredAudioLanguage: data['preferredAudioLanguage'] as String?,
    selectAudioByLanguage: data['autoSelectAudio'] as bool?,
    preferredSubtitleLanguage: data['preferredSubtitleLanguage'] as String?,
    subtitlePlaybackMode: SubtitlePlaybackMode.values.where((mode) => mode.name == data['subtitleMode']).firstOrNull,
  );

  @override
  Future<AccountPreferences> read() async => _map(await _readData());
  @override
  Future<AccountPreferences> write(AccountPreferencesPatch patch, {void Function()? checkCurrent}) async {
    capabilities.validate(patch);
    checkCurrent?.call();
    final data = await _readData();
    checkCurrent?.call();
    for (final entry in patch.values.entries) {
      final value = entry.value;
      data[entry.key.name] = value is Enum ? value.name : value;
    }
    await transport.post('/v/api/v1/user/setData', body: {'key': storageKey, 'value': jsonEncode(data)});
    checkCurrent?.call();
    return read();
  }
}
