import '../media/external_subtitle_support.dart';
import '../media/media_server_client.dart';
import 'plex_client.dart';

ExternalSubtitleSupport? externalSubtitlesFor(MediaServerClient? client) {
  if (client is ExternalSubtitleSupport) return client as ExternalSubtitleSupport;
  if (client is PlexClient) return _PlexExternalSubtitles(client);
  return null;
}

class _PlexExternalSubtitles implements ExternalSubtitleSupport {
  const _PlexExternalSubtitles(this.client);
  final PlexClient client;
  @override
  Future<List<ExternalSubtitleHit>> searchSubtitles(String itemId, {required String language, String? title}) =>
      client.searchSubtitles(itemId, language: language, title: title);
  @override
  Future<bool> downloadSubtitle(
    String itemId, {
    required String key,
    required String codec,
    required String language,
    required bool hearingImpaired,
    required bool forced,
    required String providerTitle,
  }) => client.downloadSubtitle(
    itemId,
    key: key,
    codec: codec,
    language: language,
    hearingImpaired: hearingImpaired,
    forced: forced,
    providerTitle: providerTitle,
  );
}
