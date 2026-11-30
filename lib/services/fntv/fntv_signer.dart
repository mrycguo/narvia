import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// FN TV web-protocol Authx signing. The input body is the exact serialized
/// payload sent on the wire, rather than a separately re-encoded object.
class FnTVSigner {
  FnTVSigner({DateTime Function()? now, String Function()? nonce})
    : _now = now ?? DateTime.now,
      _nonce = nonce ?? _secureNonce;

  static const _apiKey = 'NDzZTVxnRKP8Z0jXg1VAMonaG8akvh';
  static const _apiSecret = '16CCEB3D-AB42-077D-36A1-F355324E4237';
  final DateTime Function() _now;
  final String Function() _nonce;
  static final _random = Random.secure();

  static String _secureNonce() => (100000 + _random.nextInt(900000)).toString();

  String sign(String path, {List<int>? bodyBytes, Map<String, Object?> query = const {}}) {
    final nonce = _nonce();
    if (!RegExp(r'^[1-9][0-9]{5}$').hasMatch(nonce)) {
      throw ArgumentError.value(nonce, 'nonce', 'Authx requires six decimal digits');
    }
    final timestamp = _now().millisecondsSinceEpoch.toString();
    final keys = query.keys.where((key) => query[key] != null).toList()..sort();
    final payload = bodyBytes ?? utf8.encode(keys.map((key) => '$key=${query[key]}').join('&'));
    final digest = md5.convert(payload).toString();
    final signature = md5.convert(utf8.encode([_apiKey, path, nonce, timestamp, digest, _apiSecret].join('_')));
    return 'nonce=$nonce&timestamp=$timestamp&sign=$signature';
  }
}
