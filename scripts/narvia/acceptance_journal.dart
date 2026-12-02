import 'dart:convert';
import 'dart:io';

typedef NasJournalProcessRunner =
    Future<ProcessResult> Function(String executable, List<String> arguments, {Map<String, String>? environment});

/// Writes owner-required NAS records through the private workspace module.
/// Failure records are terminal failures even when compensation is attempted.
/// The caller supplies an exact target and never passes credentials here.
Future<String> writeNasAcceptanceRecord({
  required String workspace,
  required String phase,
  required String operation,
  required String target,
  required String state,
  String? id,
  NasJournalProcessRunner? run,
}) async {
  if (!const {'prepared', 'completed', 'failed'}.contains(phase)) {
    throw ArgumentError.value(phase, 'phase', 'Invalid NAS journal phase');
  }
  if (phase != 'prepared' && (id == null || id.isEmpty)) {
    throw ArgumentError('A terminal NAS record requires its prepared operation ID');
  }
  if (operation.isEmpty || target.isEmpty) {
    throw ArgumentError('NAS operation and exact target are required');
  }
  const code = '''
import json, sys
from nas_journal import begin, append
row = json.loads(sys.argv[1])
reason = 'Verify authorized Narvia acceptance behavior and record restoration'
if row['phase'] == 'prepared':
    print(begin(row['operation'], row['target'], reason, {'state': row['state']}))
else:
    append(row['id'], row['phase'], row['operation'], row['target'], reason, {'state': row['state']})
''';
  final result = await (run ?? Process.run)(
    'python3',
    [
      '-c',
      code,
      jsonEncode({'phase': phase, 'operation': operation, 'target': target, 'state': state, 'id': id}),
    ],
    environment: {'PYTHONPATH': '$workspace/scripts', 'PYTHONDONTWRITEBYTECODE': '1'},
  );
  if (result.exitCode != 0) throw StateError('NAS journal could not be recorded');
  final output = result.stdout.toString().trim();
  if (phase == 'prepared' && output.isEmpty) throw StateError('NAS journal did not return an operation ID');
  return output;
}
