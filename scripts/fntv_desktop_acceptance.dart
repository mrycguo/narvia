import 'dart:async';
import 'dart:convert';
import 'dart:io';

final class _AppCommandRejected implements Exception {
  final String? code;
  const _AppCommandRejected(this.code);
}

/// Real desktop acceptance through the authenticated, opt-in VM adapter.
/// Stdin supplies serviceUri and the exact synthetic itemId; credentials stay
/// in the Debian workspace. No raw app log, URL or credential is printed.
Future<void> main() async {
  final workspace = Platform.environment['PLEZY_FNTV_WORKSPACE'];
  if (workspace == null) throw StateError('Project environment required');
  WebSocket? socket;
  final pending = <int, Completer<Map<String, dynamic>>>{};
  var serial = 0;
  String? isolateId, token, connectionId, loginJournal, playbackJournal;
  Object? oldQuality, oldLogging;
  var authenticated = false, playbackActive = false, passed = false;
  var phase = 'connect';
  final results = <String, dynamic>{};

  Future<String> journal(String action, String operation, String state, [String? id]) async {
    final code = action == 'begin'
        ? "from nas_journal import begin; import sys; print(begin(sys.argv[1], 'task-owned desktop acceptance media', 'Verify actual desktop playback with the authenticated app adapter', {'state':sys.argv[2]}))"
        : "from nas_journal import append; import sys; append(sys.argv[1], 'completed', sys.argv[2], 'task-owned desktop acceptance media', 'Verify actual desktop playback with the authenticated app adapter', {'state':sys.argv[3]})";
    final result = await Process.run(
      'python3',
      ['-c', code, ?id, operation, state],
      environment: {'PYTHONPATH': '$workspace/scripts', 'PYTHONDONTWRITEBYTECODE': '1'},
    );
    if (result.exitCode != 0) throw StateError('NAS journal unavailable');
    return result.stdout.toString().trim();
  }

  Future<Map<String, dynamic>> rpc(String method, [Map<String, dynamic> params = const {}]) async {
    final id = ++serial;
    final completer = Completer<Map<String, dynamic>>();
    pending[id] = completer;
    socket!.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params}));
    try {
      final value = await completer.future.timeout(const Duration(seconds: 30));
      if (value['error'] != null) throw StateError('VM request rejected');
      return Map<String, dynamic>.from(value['result'] as Map);
    } finally {
      pending.remove(id);
    }
  }

  Future<Map<String, dynamic>> command(String name, [Map<String, dynamic> args = const {}]) async {
    // The app rotates this nonce when startup/profile ownership changes.
    // Refresh immediately before mutations, as the app's own harness does.
    if (const {
      'connection.fntv.login',
      'connection.fntv.logout',
      'settings.set',
      'playback.start',
      'playback.stop',
    }.contains(name)) {
      await command('app.status');
    }
    final value = await rpc('ext.plezy.agent', {
      'isolateId': isolateId,
      'payload': jsonEncode({
        'version': 1,
        'requestId': 'native-$serial',
        'command': name,
        'arguments': args,
        'sessionToken': token,
      }),
    });
    token = value['sessionToken'] as String?;
    if (value['ok'] != true) {
      final error = value['error'];
      final code = error is Map ? error['code'] : null;
      throw _AppCommandRejected(code is String && RegExp(r'^[a-zA-Z]+$').hasMatch(code) ? code : null);
    }
    return Map<String, dynamic>.from(value['result'] as Map);
  }

  Future<Map<String, dynamic>> waitFor(
    String name,
    bool Function(Map<String, dynamic>) ready, {
    Map<String, dynamic> args = const {},
  }) async {
    final until = DateTime.now().add(const Duration(seconds: 60));
    do {
      final value = await command(name, args);
      if (ready(value)) return value;
      if (const {'failed', 'blocked', 'cancelled'}.contains(value['stage'])) {
        results['nativeStage'] = value['stage'];
        throw StateError('Native playback not ready');
      }
      await Future<void>.delayed(const Duration(milliseconds: 350));
    } while (DateTime.now().isBefore(until));
    throw StateError('Acceptance timeout');
  }

  try {
    final input = jsonDecode(await stdin.transform(utf8.decoder).join()) as Map;
    final uri = Uri.parse(input['serviceUri'] as String);
    if (uri.scheme != 'http' || !const {'127.0.0.1', 'localhost'}.contains(uri.host) || uri.userInfo.isNotEmpty) {
      throw StateError('Authenticated loopback VM service required');
    }
    final itemId = input['itemId'];
    if (itemId is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(itemId)) {
      throw StateError('Exact synthetic item ID required');
    }
    socket = await WebSocket.connect(
      uri.resolve('ws').replace(scheme: 'ws').toString(),
    ).timeout(const Duration(seconds: 15));
    socket.listen(
      (data) {
        final value = jsonDecode(data as String) as Map<String, dynamic>;
        final target = pending[value['id']];
        if (target != null && !target.isCompleted) target.complete(value);
      },
      onDone: () {
        for (final value in pending.values) {
          if (!value.isCompleted) value.completeError(StateError('Native app disconnected'));
        }
      },
    );
    final startupLimit = DateTime.now().add(const Duration(seconds: 30));
    while (isolateId == null && DateTime.now().isBefore(startupLimit)) {
      final vm = await rpc('getVM');
      final main = (vm['isolates'] as List).whereType<Map>().where((row) => row['name'] == 'main').firstOrNull;
      isolateId = main?['id'] as String?;
      if (isolateId == null) await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    if (isolateId == null) throw StateError('Main isolate unavailable');
    var registered = false;
    while (!registered && DateTime.now().isBefore(startupLimit)) {
      final isolate = await rpc('getIsolate', {'isolateId': isolateId});
      registered = (isolate['extensionRPCs'] as List? ?? const []).contains('ext.plezy.agent');
      if (!registered) await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    if (!registered) throw StateError('Opt-in adapter unavailable');
    await waitFor('app.status', (value) => value['ready'] == true);
    phase = 'authenticate';
    final file = File('$workspace/.secrets/fntv.env');
    if (file.statSync().mode & 0x3f != 0) throw StateError('Credential file must have mode 600');
    final credentials = <String, String>{};
    for (final line in file.readAsLinesSync()) {
      final index = line.indexOf('=');
      if (index <= 0 || line.trimLeft().startsWith('#')) continue;
      var value = line.substring(index + 1).trim();
      if (value.length > 1 &&
          ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'")))) {
        value = value.substring(1, value.length - 1);
      }
      credentials[line.substring(0, index).trim()] = value;
    }
    late Map<String, dynamic> login;
    try {
      for (var attempt = 0; ; attempt++) {
        loginJournal = await journal(
          'begin',
          'desktop/login',
          'Temporary desktop authentication; password is not saved',
        );
        try {
          login = await command('connection.fntv.login', {
            'address': credentials['FNTV_BASE_URL'],
            'username': credentials['FNTV_USERNAME'],
            'password': credentials['FNTV_PASSWORD'],
          });
          break;
        } on _AppCommandRejected catch (error) {
          if (attempt != 0 || error.code != 'sessionChanged') rethrow;
          await journal(
            'completed',
            'desktop/login',
            'Session changed before commit; handler compensation attempted; retry once with fresh app status',
            loginJournal,
          );
          loginJournal = null;
          results['authenticationRetries'] = 1;
          await waitFor('app.status', (value) => value['ready'] == true);
        }
      }
    } finally {
      credentials.clear();
    }
    authenticated = true;
    connectionId = login['connectionId'] as String;
    await journal('completed', 'desktop/login', 'Desktop connection authenticated', loginJournal);
    loginJournal = null;
    await waitFor('app.status', (value) => value['profileReady'] == true);
    oldQuality = (await command('settings.get', {'key': 'default_quality_preset'}))['value'];
    oldLogging = (await command('settings.get', {'key': 'enable_debug_logging'}))['value'];
    await command('settings.set', {'key': 'enable_debug_logging', 'value': true});
    for (final entry in [('direct', 'original', 0), ('hls', 'p720_2mbps', 12000)]) {
      phase = entry.$1;
      await command('app.status');
      await command('settings.set', {'key': 'default_quality_preset', 'value': entry.$2});
      playbackJournal = await journal(
        'begin',
        'desktop/playback',
        'Play exact task-owned synthetic item and write its progress only; mode=${entry.$1}',
      );
      playbackActive = true;
      final start = await command('playback.start', {
        'serverId': login['serverId'],
        'itemId': itemId,
        'start': 'beginning',
        'positionMs': entry.$3,
      });
      final operation = {'operationId': start['operationId']};
      final status = await waitFor(
        'playback.status',
        (value) =>
            value['ready'] == true && value['playing'] == true && (value['positionMs'] as num? ?? 0) >= entry.$3 + 1000,
        args: operation,
      );
      results[entry.$1] = {
        'ready': status['ready'],
        'playing': status['playing'],
        'positionMs': status['positionMs'],
        'durationMs': status['durationMs'],
      };
      final stopped = await command('playback.stop', operation);
      if (stopped['stage'] != 'stopped') throw StateError('Native playback did not stop');
      playbackActive = false;
      await journal(
        'completed',
        'desktop/playback',
        'Native ready status, advancing playback and teardown verified; visible video requires separate UI acceptance',
        playbackJournal,
      );
      playbackJournal = null;
    }
    passed = true;
  } catch (error) {
    if (error is _AppCommandRejected && error.code != null) results['failureCode'] = error.code;
    results['failedPhase'] = phase;
    results['errorType'] = error.runtimeType.toString();
  } finally {
    if (socket != null) {
      try {
        await command('app.status');
        if (playbackActive) await command('playback.stop');
        if (oldQuality != null) await command('settings.set', {'key': 'default_quality_preset', 'value': oldQuality});
        if (oldLogging != null) await command('settings.set', {'key': 'enable_debug_logging', 'value': oldLogging});
        if (authenticated && connectionId != null) {
          final id = await journal('begin', 'desktop/logout', 'Revoke desktop token and remove its stored connection');
          await command('connection.fntv.logout', {'connectionId': connectionId});
          authenticated = false;
          await journal('completed', 'desktop/logout', 'Temporary desktop connection revoked and removed', id);
          results['signedOut'] = true;
        }
      } catch (_) {
        passed = false;
        results['cleanupFailed'] = true;
      }
      await socket.close();
    }
    if (loginJournal != null) {
      await journal(
        'completed',
        'desktop/login',
        'Authentication command failed; compensation attempted',
        loginJournal,
      );
    }
    if (playbackJournal != null) {
      await journal('completed', 'desktop/playback', 'Playback check failed; teardown attempted', playbackJournal);
    }
  }
  stdout.writeln(jsonEncode({'passed': passed && !authenticated, ...results}));
  exitCode = passed && !authenticated ? 0 : 1;
}
