import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/services/fntv/fntv_resource_proxy.dart';

Future<HttpServer> serve(Future<void> Function(HttpRequest request) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) => unawaited(handler(request)));
  addTearDown(() => server.close(force: true));
  return server;
}

String origin(HttpServer server) => 'http://127.0.0.1:${server.port}';

void main() {
  test('native URL has no credentials and a NAS redirect cannot forward authentication to the CDN', () async {
    final bytes = List.generate(256, (i) => i);
    var hits = 0;
    final cdn = await serve((request) async {
      hits++;
      expect(request.headers.value('authorization'), isNull);
      expect(request.headers.value('cookie'), isNull);
      expect(request.headers.value('authx'), isNull);
      expect(request.headers.value('range'), 'bytes=17-128');
      request.response.statusCode = 206;
      request.response.headers.set('content-range', 'bytes 17-128/256');
      request.response.contentLength = 112;
      request.response.add(bytes.sublist(17, 129));
      await request.response.close();
    });
    final nas = await serve((request) async {
      expect(request.headers.value('authorization'), 'fake-nas-secret');
      expect(request.headers.value('cookie'), contains('Trim-MC-token=fake-nas-secret'));
      expect(request.headers.value('authx'), 'fixture-signature');
      request.response.statusCode = 302;
      request.response.headers.set('set-cookie', 'nas_grant=private; Path=/');
      request.response.headers.set('location', '${origin(cdn)}/media');
      await request.response.close();
    });
    final proxy = FnTVResourceProxy(
      headersFor: (uri) => uri.origin == origin(nas)
          ? {
              'Authorization': 'fake-nas-secret',
              'Cookie': 'Trim-MC-token=fake-nas-secret',
              'Authx': 'fixture-signature',
            }
          : {},
    );
    addTearDown(proxy.close);
    final url = await proxy.register('${origin(nas)}/range');
    expect(url, isNot(contains('fake-nas-secret')));
    final result = await http.get(
      Uri.parse(url),
      headers: {
        'Range': 'bytes=17-128',
        'Authorization': 'untrusted-player-header',
        'Cookie': 'untrusted-player-cookie',
      },
    );
    expect(result.statusCode, 206);
    expect(result.bodyBytes, bytes.sublist(17, 129));
    expect(result.headers['content-range'], 'bytes 17-128/256');
    expect(hits, 1);
  });

  test('HLS variants, keys, maps, subtitles and segments are rebound after redirects and gzip decoding', () async {
    late HttpServer nas;
    var cdnHits = 0, keyHits = 0;
    final cdn = await serve((request) async {
      cdnHits++;
      expect(request.headers.value('authorization'), isNull);
      expect(request.headers.value('authx'), isNull);
      expect(request.headers.value('cookie') ?? '', isNot(contains('fake-nas-secret')));
      if (request.uri.path != '/path/master.m3u8') {
        expect(request.headers.value('cookie'), 'cdn_session=fresh');
      }
      String? playlist;
      switch (request.uri.path) {
        case '/path/master.m3u8':
          request.response.headers.set('set-cookie', 'cdn_session=fresh; Path=/path');
          playlist =
              '#EXTM3U\n#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",URI="sub/list.m3u8"\n'
              '#EXT-X-KEY:METHOD=AES-128,URI="${origin(nas)}/key"\n'
              '#EXT-X-MAP:URI="init.bin"\n#EXT-X-STREAM-INF:BANDWIDTH=1000\nvideo.m3u8\n';
        case '/path/video.m3u8':
          playlist = '#EXTM3U\n#EXTINF:2,\nsegment.ts\n#EXT-X-ENDLIST\n';
        case '/path/sub/list.m3u8':
          playlist = '#EXTM3U\n#EXTINF:2,\ntext.vtt\n#EXT-X-ENDLIST\n';
      }
      if (playlist != null) {
        final body = gzip.encode(utf8.encode(playlist));
        request.response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
        request.response.headers.set('content-encoding', 'gzip');
        request.response.contentLength = body.length;
        request.response.add(body);
      } else {
        final body = utf8.encode(
          request.uri.path.endsWith('.vtt') ? 'WEBVTT\n\n00:00.000 --> 00:02.000\n中文字幕\n' : 'fixture-media',
        );
        request.response.contentLength = body.length;
        request.response.add(body);
      }
      await request.response.close();
    });
    nas = await serve((request) async {
      expect(request.headers.value('authorization'), 'fake-nas-secret');
      if (request.uri.path == '/key') {
        keyHits++;
        request.response.contentLength = 16;
        request.response.add(List.filled(16, 7));
      } else {
        request.response.statusCode = 302;
        request.response.headers.set('location', '${origin(cdn)}/path/master.m3u8');
      }
      await request.response.close();
    });
    final proxy = FnTVResourceProxy(
      headersFor: (uri) => uri.origin == origin(nas) ? {'Authorization': 'fake-nas-secret'} : {},
    );
    addTearDown(proxy.close);
    final root = await proxy.register('${origin(nas)}/master.m3u8');
    final master = await http.get(Uri.parse(root));
    expect(master.statusCode, 200);
    expect(master.headers['content-encoding'], isNull);
    final named = RegExp(r'URI="([^"]+)"').allMatches(master.body).map((match) => match[1]!).toList();
    final variant = master.body.split('\n').firstWhere((line) => line.isNotEmpty && !line.startsWith('#'));
    for (final url in [...named, variant]) {
      expect(Uri.parse(url).origin, Uri.parse(root).origin);
    }
    expect((await http.get(Uri.parse(named[1]))).bodyBytes, List.filled(16, 7));
    expect((await http.get(Uri.parse(named[2]))).body, 'fixture-media');
    final video = await http.read(Uri.parse(variant));
    final segment = video.split('\n').firstWhere((line) => line.isNotEmpty && !line.startsWith('#'));
    expect(await http.read(Uri.parse(segment)), 'fixture-media');
    final subtitles = await http.read(Uri.parse(named[0]));
    final fragment = subtitles.split('\n').firstWhere((line) => line.isNotEmpty && !line.startsWith('#'));
    expect(await http.read(Uri.parse(fragment)), contains('中文字幕'));
    expect(keyHits, 1);
    expect(cdnHits, 6);
  });

  test('opaque links reject tampering, extra queries and another session before touching upstream', () async {
    var hits = 0;
    final nas = await serve((request) async {
      hits++;
      request.response.write('fixture');
      await request.response.close();
    });
    final first = FnTVResourceProxy(headersFor: (_) => {});
    final second = FnTVResourceProxy(headersFor: (_) => {});
    addTearDown(first.close);
    addTearDown(second.close);
    final url = Uri.parse(await first.register('${origin(nas)}/media'));
    final other = Uri.parse(await second.register('${origin(nas)}/media'));
    expect((await http.get(url.replace(query: 'extra=1'))).statusCode, 404);
    final segments = [...url.pathSegments];
    segments[1] = 'changed';
    expect((await http.get(url.replace(pathSegments: segments))).statusCode, 404);
    expect((await http.get(url.replace(port: other.port))).statusCode, 404);
    expect((await http.post(url)).statusCode, 405);
    expect(hits, 0);
    await first.close();
    await expectLater(http.get(url), throwsA(isA<http.ClientException>()));
    await expectLater(first.register('${origin(nas)}/media'), throwsStateError);
  });

  test('unsafe manifest targets and oversized playlists fail closed', () async {
    var tooLarge = false;
    final nas = await serve((request) async {
      request.response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
      request.response.write(
        tooLarge ? '#EXTM3U\n${'segment.ts\n' * 100}' : '#EXTM3U\n#EXTINF:2,\nfile:///private/fixture\n',
      );
      await request.response.close();
    });
    final proxy = FnTVResourceProxy(headersFor: (_) => {}, maxPlaylistBytes: 128);
    addTearDown(proxy.close);
    final url = Uri.parse(await proxy.register('${origin(nas)}/media.m3u8'));
    expect((await http.get(url)).statusCode, 502);
    tooLarge = true;
    expect((await http.get(url)).statusCode, 502);
    await expectLater(proxy.register('file:///private/fixture'), throwsFormatException);
  });

  test('a disconnected stalled reader releases upstream promptly and leaves other readers usable', () async {
    final started = Completer<void>(), disconnected = Completer<void>();
    final sockets = <Socket>{};
    final nas = await serve((request) async {
      if (request.uri.path == '/fast') {
        request.response.write('still usable');
        await request.response.close();
        return;
      }
      request.response.contentLength = 1024;
      final socket = await request.response.detachSocket(writeHeaders: true);
      sockets.add(socket);
      void ended() {
        if (!disconnected.isCompleted) disconnected.complete();
        sockets.remove(socket);
        socket.destroy();
      }

      socket.listen((_) {}, onDone: ended, onError: (Object _) => ended());
      if (!started.isCompleted) started.complete();
    });
    final proxy = FnTVResourceProxy(headersFor: (_) => {});
    final reader = HttpClient();
    addTearDown(() async {
      reader.close(force: true);
      await proxy.close();
      for (final socket in sockets.toList()) {
        socket.destroy();
      }
    });
    final request = await reader.getUrl(Uri.parse(await proxy.register('${origin(nas)}/stall')));
    final response = request.close().then<HttpClientResponse?>(
      (value) => value,
      onError: (Object _, StackTrace _) => null,
    );
    await started.future.timeout(const Duration(seconds: 3));
    reader.close(force: true);
    await disconnected.future.timeout(const Duration(seconds: 2));
    await response;
    expect(await http.read(Uri.parse(await proxy.register('${origin(nas)}/fast'))), 'still usable');
  });

  test('HEAD remains bodyless and a leased connection can serve the next range', () async {
    final nas = await serve((request) async {
      request.response.contentLength = 32;
      if (request.method != 'HEAD') request.response.add(List.filled(32, 1));
      await request.response.close();
    });
    final proxy = FnTVResourceProxy(headersFor: (_) => {}, maxConcurrent: 1);
    addTearDown(proxy.close);
    final url = Uri.parse(await proxy.register('${origin(nas)}/file'));
    final head = await http.head(url);
    expect(head.bodyBytes, isEmpty);
    expect(head.headers['content-length'], '32');
    expect((await http.get(url)).bodyBytes, List.filled(32, 1));
  });
  test('actual libmpv consumes the protected redirect without NAS headers reaching the CDN', () async {
    final bytes = ByteData(44 + 32000);
    void text(int offset, String value) {
      bytes.buffer.asUint8List().setRange(offset, offset + value.length, ascii.encode(value));
    }

    text(0, 'RIFF');
    bytes.setUint32(4, 32036, Endian.little);
    text(8, 'WAVEfmt ');
    bytes.setUint32(16, 16, Endian.little);
    bytes.setUint16(20, 1, Endian.little);
    bytes.setUint16(22, 1, Endian.little);
    bytes.setUint32(24, 8000, Endian.little);
    bytes.setUint32(28, 16000, Endian.little);
    bytes.setUint16(32, 2, Endian.little);
    bytes.setUint16(34, 16, Endian.little);
    text(36, 'data');
    bytes.setUint32(40, 32000, Endian.little);
    var requests = 0;
    final cdn = await serve((request) async {
      requests++;
      for (final header in ['authorization', 'cookie', 'authx']) {
        expect(request.headers.value(header), isNull);
      }
      request.response.headers.contentType = ContentType('audio', 'wav');
      request.response.contentLength = bytes.lengthInBytes;
      request.response.add(bytes.buffer.asUint8List());
      await request.response.close();
    });
    final nas = await serve((request) async {
      expect(request.headers.value('authorization'), 'fake-nas-secret');
      request.response.statusCode = 302;
      request.response.headers.set('location', '${origin(cdn)}/fixture.wav');
      await request.response.close();
    });
    final proxy = FnTVResourceProxy(
      headersFor: (uri) => uri.origin == origin(nas)
          ? {'Authorization': 'fake-nas-secret', 'Cookie': 'Trim-MC-token=fake-nas-secret', 'Authx': 'fake-signature'}
          : {},
    );
    addTearDown(proxy.close);
    final url = await proxy.register('${origin(nas)}/redirect');
    const python = '''
import ctypes,sys,time,json
ctypes.CDLL("libstdc++.so.6",mode=ctypes.RTLD_GLOBAL)
lib=ctypes.CDLL(sys.argv[1])
lib.mpv_create.restype=ctypes.c_void_p
lib.mpv_set_option_string.argtypes=[ctypes.c_void_p,ctypes.c_char_p,ctypes.c_char_p]
lib.mpv_initialize.argtypes=[ctypes.c_void_p]
lib.mpv_command.argtypes=[ctypes.c_void_p,ctypes.POINTER(ctypes.c_char_p)]
lib.mpv_get_property.argtypes=[ctypes.c_void_p,ctypes.c_char_p,ctypes.c_int,ctypes.c_void_p]
lib.mpv_terminate_destroy.argtypes=[ctypes.c_void_p]
core=lib.mpv_create()
try:
 for key,value in (("vo","null"),("ao","null"),("terminal","no"),("vid","no")):
  if lib.mpv_set_option_string(core,key.encode(),value.encode())<0:raise RuntimeError("mpv option rejected")
 if lib.mpv_initialize(core)<0:raise RuntimeError("mpv initialize failed")
 command=(ctypes.c_char_p*4)(b"loadfile",sys.argv[2].encode(),b"replace",None)
 if lib.mpv_command(core,command)<0:raise RuntimeError("mpv load failed")
 until=time.monotonic()+8;advanced=False
 while time.monotonic()<until:
  position=ctypes.c_double()
  if lib.mpv_get_property(core,b"time-pos",5,ctypes.byref(position))>=0 and position.value>.05:
   advanced=True;break
  time.sleep(.05)
 print(json.dumps({"advanced":advanced}))
finally:lib.mpv_terminate_destroy(core)
''';
    final result = await Process.run('python3', ['-c', python, Platform.environment['NARVIA_LIBMPV_PATH']!, url]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(jsonDecode(result.stdout.toString()), {'advanced': true});
    expect(requests, greaterThan(0));
  }, skip: !const bool.fromEnvironment('NARVIA_FNTV_NATIVE_PROXY_TEST'));
}
