import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

const _readersKey = 'loko_readers';
const _selectedKey = 'loko_selected_reader';

/// A reader this phone is paired with.
class PairedReader {
  /// Lowercase hex SHA-256 of the reader certificate's DER: who it is.
  final String fingerprint;
  final String name;

  /// Last address an authenticated connection reached.
  final String host;
  final int port;

  /// Per-pair secret for discovery probes, base64url. Excluded from backups.
  final String secret;
  final DateTime pairedAt;

  const PairedReader({
    required this.fingerprint,
    required this.name,
    required this.host,
    required this.port,
    required this.secret,
    required this.pairedAt,
  });

  PairedReader withHost(String host) =>
      PairedReader(fingerprint: fingerprint, name: name, host: host, port: port, secret: secret, pairedAt: pairedAt);

  Map<String, dynamic> toJson() => {
    'fingerprint': fingerprint,
    'name': name,
    'host': host,
    'port': port,
    'secret': secret,
    'pairedAt': pairedAt.millisecondsSinceEpoch,
  };

  static PairedReader? fromJson(Object? json) {
    if (json is! Map) {
      return null;
    }
    final fp = json['fingerprint'], name = json['name'], host = json['host'], port = json['port'], secret = json['secret'], at = json['pairedAt'];
    if (fp is! String || name is! String || host is! String || port is! int || secret is! String || at is! int) {
      return null;
    }
    return PairedReader(fingerprint: fp, name: name, host: host, port: port, secret: secret, pairedAt: DateTime.fromMillisecondsSinceEpoch(at));
  }
}

/// Paired readers and the chosen one, in shared preferences.
class LokoReaderStore {
  Future<(List<PairedReader>, String?)> load() async {
    final prefs = await SharedPreferences.getInstance();
    final list = <PairedReader>[];
    final raw = prefs.getString(_readersKey);
    if (raw != null) {
      try {
        for (final item in jsonDecode(raw) as List) {
          final r = PairedReader.fromJson(item);
          if (r != null) {
            list.add(r);
          }
        }
      } on Object {
        // A damaged entry loses the pairings rather than the app.
      }
    }
    return (list, prefs.getString(_selectedKey));
  }

  Future<void> save(List<PairedReader> readers, String? selected) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_readersKey, jsonEncode([for (final r in readers) r.toJson()]));
    if (selected == null) {
      await prefs.remove(_selectedKey);
    } else {
      await prefs.setString(_selectedKey, selected);
    }
  }
}
