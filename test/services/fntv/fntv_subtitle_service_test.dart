import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:plezy/services/fntv/fntv_subtitle_service.dart';
import 'package:plezy/services/fntv/fntv_transport.dart';

import 'fntv_transport_test.dart' show envelope, fixedSigner;

void main() {
  test('online subtitles retain media version identity through search and attachment', () async {
    var mediaGuid = 'media-file';
    var downloads = 0;
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        final body = jsonDecode(request.body);
        if (request.url.path.endsWith('/subtitle/search')) {
          expect(body, {'lan': 'zh', 'media_guid': 'media-file'});
          return envelope({
            'lan': 'zh',
            'subtitles': [
              {'filename': 'Sample.zh.srt', 'trim_id': 'trim-1', 'format': 'srt', 'source': 'Provider', 'download': 0},
            ],
          });
        }
        downloads++;
        expect(request.url.path, '/v/api/v1/subtitle/download');
        expect(body, {'media_guid': 'media-file', 'trim_id': 'trim-1', 'sync_download': 1});
        return envelope({'guid': 'attached', 'media_guid': 'media-file'});
      }),
    );
    addTearDown(transport.close);
    final service = FnTVSubtitleService(transport: transport, mediaGuidForItem: (_) async => mediaGuid);
    final result = (await service.searchSubtitles('item', language: 'zh')).single;
    expect(result.title, 'Sample.zh.srt');
    expect(
      await service.downloadSubtitle(
        'item',
        key: result.key,
        codec: 'srt',
        language: 'zh',
        hearingImpaired: false,
        forced: false,
        providerTitle: 'Provider',
      ),
      isTrue,
    );
    mediaGuid = 'another-version';
    await expectLater(
      service.downloadSubtitle(
        'item',
        key: result.key,
        codec: 'srt',
        language: 'zh',
        hearingImpaired: false,
        forced: false,
        providerTitle: 'Provider',
      ),
      throwsStateError,
    );
    expect(downloads, 1);
  });

  test('NAS file association is confined to authorized roots and uses PUT filepaths', () async {
    var writes = 0;
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      client: MockClient((request) async {
        if (request.url.path.endsWith('/getAppAuthorizedDir')) {
          return envelope({
            'authDirList': [
              {'path': '/media'},
            ],
          });
        }
        if (request.url.path.endsWith('/server/path')) {
          return envelope([
            {'filename': 'Subtitles', 'is_dir': true},
            {'filename': 'Sample.zh.srt', 'is_dir': false},
            {'filename': 'Movie.mkv', 'is_dir': false},
            {'filename': '../escape.srt', 'is_dir': false},
          ]);
        }
        writes++;
        expect(request.method, 'PUT');
        expect(jsonDecode(request.body), {
          'media_guid': 'media-file',
          'filepaths': ['/media/Subtitles/zh.srt'],
        });
        return envelope({'guid': 'subtitle'});
      }),
    );
    addTearDown(transport.close);
    final service = FnTVSubtitleService(transport: transport, mediaGuidForItem: (_) async => 'media-file');
    expect((await service.listDirectory('/media')).map((entry) => entry.name), ['Subtitles', 'Sample.zh.srt']);
    await service.associateFiles(mediaGuid: 'media-file', files: ['/media/Subtitles/zh.srt']);
    await expectLater(
      service.associateFiles(mediaGuid: 'media-file', files: ['/media/../private/zh.srt']),
      throwsArgumentError,
    );
    await expectLater(
      service.associateFiles(mediaGuid: 'media-file', files: ['/media/Movie.mkv']),
      throwsArgumentError,
    );
    expect(writes, 1);
  });

  test('multipart upload sends binary file data with FN empty-body signature', () async {
    final transport = FnTVTransport(
      baseUrl: 'http://nas.test',
      signer: fixedSigner(),
      client: MockClient((request) async {
        expect(request.url.path, '/v/api/v1/subtitle/upload/media-file');
        expect(request.headers['content-type'], startsWith('multipart/form-data; boundary='));
        expect(request.headers['authx'], 'nonce=123456&timestamp=1700000000123&sign=ce0d0d4ffc355a6290950e85203bb3ce');
        expect(request.body, contains('name="file"; filename="sample.srt"'));
        expect(request.body, contains('00:00:01,000 --> 00:00:02,000'));
        expect(request.body, isNot(contains('media_guid')));
        return envelope({'guid': 'uploaded', 'media_guid': 'media-file'});
      }),
    );
    addTearDown(transport.close);
    final service = FnTVSubtitleService(transport: transport, mediaGuidForItem: (_) async => 'media-file');
    final bytes = utf8.encode('1\n00:00:01,000 --> 00:00:02,000\nTest\n');
    final result = await service.upload(
      mediaGuid: 'media-file',
      filename: 'sample.srt',
      bytes: Stream.value(bytes),
      length: bytes.length,
    );
    expect(result['guid'], 'uploaded');
  });
}
