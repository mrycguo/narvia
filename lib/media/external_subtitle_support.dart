import '../models/plex/plex_subtitle_search_result.dart';

/// The existing subtitle picker result model is reused across backends. The
/// legacy class name remains its JSON/cache compatibility name only.
typedef ExternalSubtitleHit = PlexSubtitleSearchResult;

abstract interface class ExternalSubtitleSupport {
  Future<List<ExternalSubtitleHit>> searchSubtitles(String itemId, {required String language, String? title});
  Future<bool> downloadSubtitle(
    String itemId, {
    required String key,
    required String codec,
    required String language,
    required bool hearingImpaired,
    required bool forced,
    required String providerTitle,
  });
}
