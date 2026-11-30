import 'fntv_mappers.dart';

/// Only the documented diagnostic fields leave the response boundary.
class FnTVTranscodeStatus {
  FnTVTranscodeStatus.fromJson(Map<String, dynamic> data)
    : transcoded = data['transcoded'] == true,
      resolution = FnTVMappers.text(data['resolution']),
      bitrate = FnTVMappers.integer(data['bitrate']),
      audioEncoder = FnTVMappers.text(_object(data['audio'])['encoder']),
      audioChannels = FnTVMappers.integer(_object(data['audio'])['channels']),
      videoEncoder = FnTVMappers.text(_object(data['video'])['encoder']),
      decodeMethod = FnTVMappers.integer(_object(data['video'])['decodeMethod']),
      encodeMethod = FnTVMappers.integer(_object(data['video'])['encodeMethod']),
      dynamicRange = FnTVMappers.text(_object(data['video'])['dynamicRange']),
      gpu = FnTVMappers.text(_object(data['video'])['selectedGpu']),
      rate = FnTVMappers.text(_object(data['video'])['transcodingRate']),
      droppedFrames = FnTVMappers.integer(_object(data['video'])['droppedFrames']),
      corruptedFrames = FnTVMappers.integer(_object(data['video'])['corruptedFrames']),
      reasons = List.unmodifiable(
        data['transcodingReason'] is List
            ? (data['transcodingReason'] as List).whereType<num>().map((value) => value.toInt())
            : const <int>[],
      );
  final bool transcoded;
  final String? resolution;
  final int? bitrate;
  final String? audioEncoder;
  final int? audioChannels;
  final String? videoEncoder;
  final int? decodeMethod;
  final int? encodeMethod;
  final String? dynamicRange;
  final String? gpu;
  final String? rate;
  final int? droppedFrames;
  final int? corruptedFrames;
  final List<int> reasons;

  static Map _object(Object? value) => value is Map ? value : const {};
}
