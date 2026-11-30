import 'dart:convert';

import '../settings_service.dart';

/// An exact rendition advertised by the NAS; bitrate is in bits per second.
class FnTVQuality {
  const FnTVQuality({required this.resolution, required this.bitrate});
  final String resolution;
  final int bitrate;
  String get label => '$resolution · ${(bitrate / 1000000).toStringAsFixed(1)} Mbps';

  static FnTVQuality? fromJson(Object? value) {
    if (value is! Map) return null;
    final resolution = value['resolution'];
    final rawBitrate = value['bitrate'];
    final bitrate = rawBitrate is num ? rawBitrate.toInt() : int.tryParse('$rawBitrate');
    if (resolution is! String || resolution.trim().isEmpty || bitrate == null || bitrate <= 0) return null;
    return FnTVQuality(resolution: resolution.trim(), bitrate: bitrate);
  }

  static List<FnTVQuality> available(Map<String, dynamic> stream) => stream['qualities'] is List
      ? (stream['qualities'] as List).map(fromJson).whereType<FnTVQuality>().toSet().toList()
      : const [];

  static FnTVQuality? resolve(FnTVQuality? preference, List<FnTVQuality> available) {
    if (preference == null || available.isEmpty) return null;
    if (available.contains(preference)) return preference;
    final sameResolution = available.where((quality) => quality.resolution == preference.resolution).toList()
      ..sort((a, b) => b.bitrate.compareTo(a.bitrate));
    return sameResolution.firstOrNull ?? available.first;
  }

  Map<String, dynamic> toJson() => {'resolution': resolution, 'bitrate': bitrate};
  @override
  bool operator ==(Object other) => other is FnTVQuality && resolution == other.resolution && bitrate == other.bitrate;
  @override
  int get hashCode => Object.hash(resolution, bitrate);
}

class FnTVPlaybackPreferences {
  const FnTVPlaybackPreferences({
    this.forceH264 = false,
    this.forceSdr = false,
    this.nasProxyProviders = const {},
    this.customQuality,
  });
  final bool forceH264;
  final bool forceSdr;
  final Set<int> nasProxyProviders;
  final FnTVQuality? customQuality;

  FnTVPlaybackPreferences withoutCustomQuality() =>
      FnTVPlaybackPreferences(forceH264: forceH264, forceSdr: forceSdr, nasProxyProviders: nasProxyProviders);

  bool useNasProxy(int? provider) => provider != null && nasProxyProviders.contains(provider);

  bool sameAs(FnTVPlaybackPreferences other) =>
      customQuality == other.customQuality &&
      forceH264 == other.forceH264 &&
      forceSdr == other.forceSdr &&
      nasProxyProviders.length == other.nasProxyProviders.length &&
      nasProxyProviders.containsAll(other.nasProxyProviders);

  static final _preferences = JsonPref<Map<String, dynamic>>(
    'fntv_playback_preferences',
    defaultValue: const {},
    encode: json.encode,
    decode: (value) => Map<String, dynamic>.from(value as Map),
  );

  static FnTVPlaybackPreferences read(String accountScope) {
    final value = SettingsService.instanceOrNull?.read(_preferences)[accountScope];
    return value is Map
        ? FnTVPlaybackPreferences(
            customQuality: FnTVQuality.fromJson(value['customQuality']),
            forceH264: value['forceH264'] == true,
            forceSdr: value['forceSdr'] == true,
            nasProxyProviders: Set.unmodifiable(
              value['nasProxyProviders'] is List
                  ? (value['nasProxyProviders'] as List).whereType<num>().map((value) => value.toInt())
                  : const <int>[],
            ),
          )
        : const FnTVPlaybackPreferences();
  }

  Future<void> save(String accountScope) async {
    final settings = await SettingsService.getInstance();
    await settings.write(_preferences, {
      ...settings.read(_preferences),
      accountScope: {
        'customQuality': ?customQuality?.toJson(),
        'forceH264': forceH264,
        'forceSdr': forceSdr,
        'nasProxyProviders': nasProxyProviders.toList()..sort(),
      },
    });
  }
}
