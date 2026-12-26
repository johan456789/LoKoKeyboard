import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:localsend_app/loko/loko_discovery.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

final _logger = Logger('LoKo');

const _fingerprintKey = 'loko_device_fingerprint';
const _aliasKey = 'loko_device_alias';

class LokoState {
  /// The chosen device. It stays chosen while it is absent.
  final String? fingerprint;
  final String? alias;

  /// Fingerprints of found devices that no longer answer.
  final Set<String> gone;

  final bool sending;
  final String? error;

  const LokoState({
    this.fingerprint,
    this.alias,
    this.gone = const {},
    this.sending = false,
    this.error,
  });

  LokoState copyWith({String? fingerprint, String? alias, Set<String>? gone, bool? sending, String? Function()? error}) {
    return LokoState(
      fingerprint: fingerprint ?? this.fingerprint,
      alias: alias ?? this.alias,
      gone: gone ?? this.gone,
      sending: sending ?? this.sending,
      error: error != null ? error() : this.error,
    );
  }

  /// The devices that can be sent to right now.
  List<Device> available(List<Device> nearby) {
    return nearby.where((d) => !gone.contains(d.fingerprint)).sortedBy((d) => d.alias.toLowerCase());
  }

  /// The chosen device, if it can be sent to right now.
  Device? target(List<Device> nearby) {
    return available(nearby).firstWhereOrNull((d) => d.fingerprint == fingerprint);
  }
}

final lokoProvider = NotifierProvider<LokoNotifier, LokoState>((ref) => LokoNotifier());

class _Send {
  String? sessionId;
  bool canceled = false;
}

class LokoNotifier extends Notifier<LokoState> {
  _Send? _send;
  bool _probing = false;

  @override
  LokoState init() => const LokoState();

  Future<void> restoreDevice() async {
    final prefs = await SharedPreferences.getInstance();
    final fingerprint = prefs.getString(_fingerprintKey);
    if (fingerprint != null && state.fingerprint == null) {
      state = state.copyWith(fingerprint: fingerprint, alias: prefs.getString(_aliasKey));
    }
  }

  Future<void> selectDevice(Device device) async {
    state = state.copyWith(fingerprint: device.fingerprint, alias: device.alias, error: () => null);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_fingerprintKey, device.fingerprint);
    await prefs.setString(_aliasKey, device.alias);
  }

  /// Drops devices that stopped answering and looks for the chosen one while it is absent.
  Future<void> checkPresence() async {
    if (_probing) {
      return;
    }
    _probing = true;
    try {
      final discovery = ref.read(lokoDiscoveryProvider);
      final nearby = ref.read(lokoNearbyProvider);
      final results = await Future.wait([for (final d in nearby) discovery.isReachable(d)]);
      final gone = {
        for (final (i, d) in nearby.indexed)
          if (!results[i]) d.fingerprint,
      };
      if (!const SetEquality<String>().equals(gone, state.gone)) {
        state = state.copyWith(gone: gone);
      }
      if (state.fingerprint != null && state.target(ref.read(lokoNearbyProvider)) == null) {
        discovery.announce();
      }
    } finally {
      _probing = false;
    }
  }

  void dismissError() {
    if (state.error != null) {
      state = state.copyWith(error: () => null);
    }
  }

  /// Sends [text] as a message. Returns true once the receiver has taken it.
  Future<bool> send(Device target, String text) async {
    if (_send != null) {
      return false;
    }

    final send = _send = _Send();
    state = state.copyWith(sending: true, error: () => null);

    String? error;
    bool sent = false;
    try {
      final bytes = utf8.encode(text);
      final file = CrossFile(
        name: '${const Uuid().v4()}.txt',
        fileType: FileType.text,
        size: bytes.length,
        thumbnail: null,
        asset: null,
        path: null,
        bytes: bytes,
        lastModified: null,
        lastAccessed: null,
      );

      final before = ref.read(sendProvider).keys.toSet();
      final done = ref.notifier(sendProvider).startSession(target: target, files: [file], background: true);
      // The session is added before the first await of [startSession].
      send.sessionId = ref.read(sendProvider).keys.firstWhereOrNull((id) => !before.contains(id));
      await done;

      if (send.canceled) {
        return false;
      }

      // A background session is removed on success and kept on failure.
      final session = ref.read(sendProvider)[send.sessionId];
      if (session == null) {
        sent = send.sessionId != null;
      } else {
        final name = target.alias;
        error = switch (session.status) {
          SessionStatus.declined => '$name declined the text',
          SessionStatus.recipientBusy => '$name is busy',
          SessionStatus.tooManyAttempts => 'Too many wrong PINs',
          SessionStatus.canceledBySender => 'Not sent',
          SessionStatus.canceledByReceiver => 'Canceled on $name',
          _ => 'Could not send to $name',
        };
        if (session.status == SessionStatus.canceledByReceiver) {
          ref.notifier(sendProvider).closeSession(session.sessionId);
        } else {
          ref.notifier(sendProvider).cancelSession(session.sessionId);
        }
      }
    } catch (e, st) {
      if (send.canceled) {
        return false;
      }
      _logger.warning('Sending failed', e, st);
      error = 'Could not send to ${target.alias}';
      final id = send.sessionId;
      if (id != null) {
        ref.notifier(sendProvider).cancelSession(id);
      }
    }

    _send = null;
    state = state.copyWith(sending: false, error: () => error);
    return sent;
  }

  void cancel() {
    final send = _send;
    if (send == null) {
      return;
    }
    send.canceled = true;
    _send = null;
    final id = send.sessionId;
    if (id != null) {
      ref.notifier(sendProvider).cancelSession(id);
    }
    state = state.copyWith(sending: false, error: () => 'Canceled');
  }
}
