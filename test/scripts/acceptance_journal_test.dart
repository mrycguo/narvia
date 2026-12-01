import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../scripts/narvia/acceptance_journal.dart';

void main() {
  test('prepared and terminal failures preserve exact target, identity and restoration state', () async {
    final records = <Map<String, dynamic>>[];
    Future<ProcessResult> runner(String executable, List<String> arguments, {Map<String, String>? environment}) async {
      expect(executable, 'python3');
      expect(environment, {'PYTHONPATH': '/private/workspace/scripts', 'PYTHONDONTWRITEBYTECODE': '1'});
      records.add(jsonDecode(arguments.last) as Map<String, dynamic>);
      return ProcessResult(1, 0, records.length == 1 ? 'operation-id\n' : '', '');
    }

    final id = await writeNasAcceptanceRecord(
      workspace: '/private/workspace',
      phase: 'prepared',
      operation: 'desktop/playback',
      target: 'exact synthetic sample item',
      state: 'before playback',
      run: runner,
    );
    await writeNasAcceptanceRecord(
      workspace: '/private/workspace',
      phase: 'failed',
      operation: 'desktop/playback',
      target: 'exact synthetic sample item',
      state: 'playback failed; stop succeeded and settings restored',
      id: id,
      run: runner,
    );
    expect(records.map((row) => row['phase']), ['prepared', 'failed']);
    expect(records.last['id'], id);
    expect(records.last['target'], records.first['target']);
    expect(records.last['state'], contains('settings restored'));
  });

  test('completed is emitted only when explicitly requested', () async {
    Map<String, dynamic>? record;
    await writeNasAcceptanceRecord(
      workspace: '/private/workspace',
      phase: 'completed',
      operation: 'user/logout',
      target: 'temporary acceptance session',
      state: 'session revoked',
      id: 'operation-id',
      run: (executable, arguments, {environment}) async {
        record = jsonDecode(arguments.last) as Map<String, dynamic>;
        return ProcessResult(1, 0, '', '');
      },
    );
    expect(record!['phase'], 'completed');
  });

  test('missing operation ID and invalid phases are rejected before any write', () async {
    Future<void> write(String phase) async => writeNasAcceptanceRecord(
      workspace: '/private/workspace',
      phase: phase,
      operation: 'login',
      target: 'temporary acceptance session',
      state: 'before',
      run: (executable, arguments, {environment}) async => throw StateError('must not run'),
    );
    await expectLater(write('failed'), throwsArgumentError);
    await expectLater(write('completed'), throwsArgumentError);
    await expectLater(write('success'), throwsArgumentError);
  });

  test('journal failures are surfaced without printing subprocess diagnostics', () async {
    await expectLater(
      writeNasAcceptanceRecord(
        workspace: '/private/workspace',
        phase: 'prepared',
        operation: 'login',
        target: 'temporary acceptance session',
        state: 'before',
        run: (executable, arguments, {environment}) async => ProcessResult(1, 1, '', 'private details'),
      ),
      throwsA(isA<StateError>().having((error) => error.message, 'message', 'NAS journal could not be recorded')),
    );
  });
}
