import 'dart:async';

import 'package:collection/collection.dart';
import 'package:localsend_app/loko/loko_readers.dart';
import 'package:localsend_app/loko/reader_client.dart';
import 'package:localsend_app/provider/security_provider.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';

final _logger = Logger('LoKo');

/// Talks to readers with this app's own certificate. Replaced in tests.
final lokoClientProvider = Provider<ReaderClient>((ref) {
  final security = ref.read(securityProvider);
  return ReaderClient(
    identity: PhoneIdentity(certificatePem: security.certificate, privateKeyPem: security.privateKey),
  );
});

/// Where paired readers are kept. Replaced in tests.
final lokoReaderStoreProvider = Provider<LokoReaderStore>((ref) => LokoReaderStore());

class LokoState {
  final List<PairedReader> readers;

  /// Fingerprint of the chosen reader.
  final String? selected;

  final bool sending;
  final String? error;

  const LokoState({this.readers = const [], this.selected, this.sending = false, this.error});

  LokoState copyWith({List<PairedReader>? readers, String? Function()? selected, bool? sending, String? Function()? error}) {
    return LokoState(
      readers: readers ?? this.readers,
      selected: selected != null ? selected() : this.selected,
      sending: sending ?? this.sending,
      error: error != null ? error() : this.error,
    );
  }

  PairedReader? get target => readers.firstWhereOrNull((r) => r.fingerprint == selected);
}

/// How removing a reader on the phone ended.
enum RemoveOutcome {
  /// The reader confirmed it forgot this phone.
  removedOnReader,

  /// Forgotten on this phone only: the reader could not be reached.
  forgottenLocally,
}

final lokoProvider = NotifierProvider<LokoNotifier, LokoState>((ref) => LokoNotifier());

class LokoNotifier extends Notifier<LokoState> {
  bool _cancel = false;

  @override
  LokoState init() => const LokoState();

  ReaderClient get _client => ref.read(lokoClientProvider);
  LokoReaderStore get _store => ref.read(lokoReaderStoreProvider);

  Future<void> restore() async {
    final (readers, selected) = await _store.load();
    final chosen = readers.any((r) => r.fingerprint == selected) ? selected : readers.firstOrNull?.fingerprint;
    state = state.copyWith(readers: readers, selected: () => chosen);
  }

  Future<void> _save() => _store.save(state.readers, state.selected);

  Future<void> select(PairedReader reader) async {
    state = state.copyWith(selected: () => reader.fingerprint, error: () => null);
    await _save();
  }

  /// Stores a reader once pairing finished, and chooses it.
  Future<void> addPaired(PairingOffer offer, PairingResult result) async {
    final reader = PairedReader(
      fingerprint: offer.readerFingerprint,
      name: result.readerName ?? offer.readerName,
      host: offer.host,
      port: offer.port,
      secret: b64url(result.secret!),
      pairedAt: DateTime.now(),
    );
    state = state.copyWith(
      readers: [...state.readers.where((r) => r.fingerprint != reader.fingerprint), reader],
      selected: () => reader.fingerprint,
      error: () => null,
    );
    await _save();
  }

  Future<void> _forget(String fingerprint) async {
    final readers = state.readers.where((r) => r.fingerprint != fingerprint).toList();
    final selected = state.selected == fingerprint ? readers.firstOrNull?.fingerprint : state.selected;
    state = state.copyWith(readers: readers, selected: () => selected);
    await _save();
  }

  /// Asks the reader to forget this phone, then forgets the reader here.
  Future<RemoveOutcome> remove(PairedReader reader) async {
    var outcome = RemoveOutcome.forgottenLocally;
    try {
      final reply = await _request(reader, {'op': 'unpair'});
      // not_paired: the reader had already forgotten this phone.
      if (reply.ok || reply.error == 'not_paired') {
        outcome = RemoveOutcome.removedOnReader;
      }
    } on Object catch (e) {
      _logger.info('Reader not reached while removing it: $e');
    }
    await _forget(reader.fingerprint);
    return outcome;
  }

  void dismissError() {
    if (state.error != null) {
      state = state.copyWith(error: () => null);
    }
  }

  /// One request to [reader]. If its saved address fails, asks where it is
  /// now and tries there; the new address is saved only after the pinned
  /// connection to it worked.
  Future<ReaderReply> _request(PairedReader reader, Map<String, dynamic> body) async {
    try {
      return await _client.request(reader.host, reader.port, reader.fingerprint, body);
    } on Object catch (e) {
      if (e is! ReaderUnreachable && e is! ReaderPinMismatch) {
        rethrow;
      }
      final secret = b64urlDecode(reader.secret);
      final host = secret == null ? null : await _client.probe(secret);
      if (host == null || host == reader.host) {
        rethrow;
      }
      final reply = await _client.request(host, reader.port, reader.fingerprint, body);
      final moved = reader.withHost(host);
      state = state.copyWith(readers: [for (final r in state.readers) r.fingerprint == reader.fingerprint ? moved : r]);
      await _save();
      return reply;
    }
  }

  /// Sends [text] to the chosen reader and returns the part of it that
  /// arrived, from the start. Text over the reader's limit goes in pieces that
  /// must all land in the same field; when that field closes or loses focus,
  /// sending stops and nothing is sent again by itself.
  Future<String> send(String text) async {
    final reader = state.target;
    if (reader == null || state.sending) {
      return '';
    }
    _cancel = false;
    state = state.copyWith(sending: true, error: () => null);
    final name = reader.name;
    final delivered = StringBuffer();
    String? session;
    String? error;
    try {
      for (final chunk in splitUtf8(text)) {
        if (_cancel) {
          error = delivered.isEmpty ? 'Canceled' : 'Canceled after part of the text was sent';
          break;
        }
        final reply = await _request(reader, {'op': 'text', 'text': chunk, 'session': ?session});
        if (reply.ok) {
          delivered.write(chunk);
          session = reply.json['session'] as String?;
          continue;
        }
        final partial = delivered.isNotEmpty;
        switch (reply.error) {
          case 'no_field':
          case 'field_changed':
            error = partial ? 'Sent part of the text: the text field on $name closed or changed' : 'Open a text field on $name';
          case 'not_paired':
            await _forget(reader.fingerprint);
            error = '$name no longer accepts this phone. Pair it again.';
          default:
            error = 'Could not send to $name';
        }
        break;
      }
    } on ReaderPinMismatch {
      error = 'Could not find $name';
    } on ReaderUnreachable {
      // The reader listens only while one of its text fields is open.
      error = delivered.isEmpty
          ? 'Could not reach $name. Open a text field on it, on the same Wi-Fi as this phone.'
          : 'Sent part of the text, then lost $name';
    } on Object catch (e, st) {
      _logger.warning('Sending failed', e, st);
      error = 'Could not send to $name';
    }
    state = state.copyWith(sending: false, error: () => error);
    return delivered.toString();
  }

  /// Stops a send between pieces. A piece already on its way still arrives.
  void cancel() {
    _cancel = true;
  }
}
