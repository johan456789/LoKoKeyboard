import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// The port lokokeyboard.koplugin listens on. See koplugin/PROTOCOL.md.
const readerPort = 53319;

/// Longest text the reader takes in one request, in UTF-8 bytes.
const maxChunkBytes = 4096;

/// How long the reader may take to decide on a pairing (it waits up to 2 minutes).
const _pairDecisionTimeout = Duration(seconds: 135);
const _replyTimeout = Duration(seconds: 10);
const _connectTimeout = Duration(seconds: 4);
const _probeTimeout = Duration(milliseconds: 1500);

/// The phone's TLS identity: the app's own certificate and key, as PEM.
class PhoneIdentity {
  final String certificatePem;
  final String privateKeyPem;

  const PhoneIdentity({required this.certificatePem, required this.privateKeyPem});

  /// SHA-256 of the certificate's DER encoding, lowercase hex.
  String get fingerprint => hex(sha256.convert(pemToDer(certificatePem)).bytes);
}

Uint8List pemToDer(String pem) {
  final body = pem.split('\n').where((l) => l.isNotEmpty && !l.startsWith('-----')).join();
  return base64.decode(body.trim());
}

String hex(List<int> bytes) => Digest(bytes).toString();

Uint8List unhex(String s) => Uint8List.fromList([for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)]);

String b64url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Uint8List? b64urlDecode(String? s) {
  if (s == null || !RegExp(r'^[A-Za-z0-9_-]*$').hasMatch(s)) {
    return null;
  }
  try {
    return base64Url.decode(base64Url.normalize(s));
  } on FormatException {
    return null;
  }
}

Uint8List _random(int n) {
  final r = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

/// The 6-digit number both screens show while pairing (koplugin/PROTOCOL.md).
String pairingCode({required List<int> token, required List<int> nonce, required List<int> readerFp, required List<int> phoneFp}) {
  final mac = Hmac(sha256, token).convert([...utf8.encode('lokokb-pair-v1'), ...nonce, ...readerFp, ...phoneFp]).bytes;
  final n = ByteData.sublistView(Uint8List.fromList(mac)).getUint32(0) % 1000000;
  return n.toString().padLeft(6, '0');
}

/// What a reader's QR code says.
class PairingOffer {
  final String host;
  final int port;
  final Uint8List token;

  /// Lowercase hex SHA-256 of the reader certificate's DER.
  final String readerFingerprint;
  final String readerName;

  const PairingOffer({required this.host, required this.port, required this.token, required this.readerFingerprint, required this.readerName});

  /// Parses `lokokb://pair?v=1&h=…&p=…&t=…&f=…&n=…`, or returns null.
  static PairingOffer? parse(String text) {
    final Uri uri;
    try {
      uri = Uri.parse(text.trim());
    } on FormatException {
      return null;
    }
    if (uri.scheme != 'lokokb' || uri.host != 'pair') {
      return null;
    }
    final q = uri.queryParameters;
    final host = q['h'];
    final port = int.tryParse(q['p'] ?? '');
    final token = b64urlDecode(q['t']);
    final fp = b64urlDecode(q['f']);
    if (q['v'] != '1' || host == null || InternetAddress.tryParse(host)?.type != InternetAddressType.IPv4) {
      return null;
    }
    if (port == null || port <= 0 || port > 65535 || token == null || token.length != 16 || fp == null || fp.length != 32) {
      return null;
    }
    final name = (q['n'] ?? '').trim();
    return PairingOffer(host: host, port: port, token: token, readerFingerprint: hex(fp), readerName: name.isEmpty ? 'Reader' : name);
  }
}

/// A reader's answer: `ok`, or an error code from the protocol.
class ReaderReply {
  final Map<String, dynamic> json;

  const ReaderReply(this.json);

  bool get ok => json['ok'] == true;
  String? get error => json['error'] as String?;
}

/// The reader could not be reached, or the connection broke before a reply.
class ReaderUnreachable implements Exception {
  final Object cause;

  const ReaderUnreachable(this.cause);

  @override
  String toString() => 'ReaderUnreachable($cause)';
}

/// The certificate at the address is not the paired reader's.
class ReaderPinMismatch implements Exception {
  const ReaderPinMismatch();
}

/// Longest reply line taken from a reader. Replies are small; a longer line
/// ends the connection instead of filling memory.
const maxReplyBytes = 64 * 1024;

/// One connection to a reader: verified, then requests and their replies,
/// one JSON line each.
class _Exchange {
  final SecureSocket socket;
  final _buffer = BytesBuilder(copy: false);
  final _replies = StreamController<Object>();
  late final StreamIterator<Object> _next = StreamIterator(_replies.stream);

  _Exchange(this.socket) {
    socket.listen(
      _onData,
      onError: (Object e) => _fail(ReaderUnreachable(e)),
      onDone: () => _fail(const ReaderUnreachable('closed')),
      cancelOnError: true,
    );
  }

  void _onData(Uint8List data) {
    var start = 0;
    for (var i = 0; i < data.length; i++) {
      if (data[i] == 10) {
        _buffer.add(data.sublist(start, i));
        start = i + 1;
        final line = _buffer.takeBytes();
        if (!_replies.isClosed) {
          _replies.add(line);
        }
      }
    }
    _buffer.add(data.sublist(start));
    if (_buffer.length > maxReplyBytes) {
      _fail(const ReaderUnreachable('reply too long'));
      socket.destroy();
    }
  }

  void _fail(ReaderUnreachable e) {
    if (!_replies.isClosed) {
      _replies.add(e);
      unawaited(_replies.close());
    }
  }

  Future<ReaderReply> request(Map<String, dynamic> body, {Duration timeout = _replyTimeout}) async {
    socket.write('${jsonEncode(body)}\n');
    try {
      await socket.flush();
    } on Object catch (e) {
      throw ReaderUnreachable(e);
    }
    return next(timeout: timeout);
  }

  Future<ReaderReply> next({Duration timeout = _replyTimeout}) async {
    final bool more;
    try {
      more = await _next.moveNext().timeout(timeout);
    } on Object catch (e) {
      throw ReaderUnreachable(e);
    }
    if (!more) {
      throw const ReaderUnreachable('closed');
    }
    final item = _next.current;
    if (item is ReaderUnreachable) {
      throw item;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(item as List<int>));
    } on FormatException {
      throw const ReaderUnreachable('bad reply');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const ReaderUnreachable('bad reply');
    }
    return ReaderReply(decoded);
  }

  void close() {
    socket.destroy();
    _fail(const ReaderUnreachable('closed'));
  }
}

/// Talks the LoKoKeyboard protocol to readers.
class ReaderClient {
  final PhoneIdentity identity;

  /// Builds the TLS context. Tests replace it; the app trusts no CA at all.
  final SecurityContext Function() contextFactory;

  /// Where discovery probes go.
  final InternetAddress broadcast;
  final int probePort;

  ReaderClient({required this.identity, SecurityContext Function()? contextFactory, InternetAddress? broadcast, this.probePort = readerPort})
    : contextFactory = contextFactory ?? (() => SecurityContext(withTrustedRoots: false)),
      broadcast = broadcast ?? InternetAddress('255.255.255.255');

  /// Connects with the phone's certificate and accepts the server only if its
  /// certificate's DER hashes to [pin]. Checked again after the handshake, so
  /// nothing is written to a server that passed CA validation instead.
  Future<_Exchange> _connect(String host, int port, String pin) async {
    final context = contextFactory();
    context.useCertificateChainBytes(utf8.encode(identity.certificatePem));
    context.usePrivateKeyBytes(utf8.encode(identity.privateKeyPem));
    final SecureSocket socket;
    var refused = false;
    try {
      socket = await SecureSocket.connect(
        host,
        port,
        context: context,
        timeout: _connectTimeout,
        onBadCertificate: (cert) {
          final ok = hex(sha256.convert(cert.der).bytes) == pin;
          refused = !ok;
          return ok;
        },
      ).timeout(_connectTimeout * 2);
    } on HandshakeException catch (e) {
      // Only our own pin refusing the certificate means another device;
      // any other TLS failure is a reader we could not talk to.
      if (refused) {
        throw const ReaderPinMismatch();
      }
      throw ReaderUnreachable(e);
    } on Object catch (e) {
      throw ReaderUnreachable(e);
    }
    final peer = socket.peerCertificate;
    if (peer == null || hex(sha256.convert(peer.der).bytes) != pin) {
      socket.destroy();
      throw const ReaderPinMismatch();
    }
    return _Exchange(socket);
  }

  /// One request to a paired reader.
  Future<ReaderReply> request(String host, int port, String pin, Map<String, dynamic> body) async {
    final ex = await _connect(host, port, pin);
    try {
      return await ex.request(body);
    } finally {
      ex.close();
    }
  }

  /// Starts pairing with the reader in [offer]. The returned session shows the
  /// number at once; [PairingSession.result] completes when the reader decides.
  Future<PairingSession> pair(PairingOffer offer, String phoneName) async {
    final ex = await _connect(offer.host, offer.port, offer.readerFingerprint);
    final nonce = _random(16);
    final code = pairingCode(token: offer.token, nonce: nonce, readerFp: unhex(offer.readerFingerprint), phoneFp: unhex(identity.fingerprint));
    final session = PairingSession._(offer, code, ex);
    unawaited(session._run({'op': 'pair', 'token': b64url(offer.token), 'nonce': b64url(nonce), 'name': phoneName}));
    return session;
  }

  /// Asks the paired reader with [secret] where it is now. Returns its address,
  /// or null. The answer is only a hint: connect to it before trusting it.
  Future<String?> probe(Uint8List secret) async {
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    socket.broadcastEnabled = true;
    final challenge = _random(16);
    final p = Hmac(sha256, secret).convert([...utf8.encode('lokokb-probe-v1'), ...challenge]).bytes.sublist(0, 16);
    final expected = Hmac(sha256, secret).convert([...utf8.encode('lokokb-answer-v1'), ...challenge]).bytes.sublist(0, 16);
    final found = Completer<String?>();
    final sub = socket.listen((event) {
      if (event != RawSocketEvent.read) {
        return;
      }
      final d = socket.receive();
      if (d == null || found.isCompleted) {
        return;
      }
      if (answerMatches(d.data, expected)) {
        found.complete(d.address.address);
      }
    });
    try {
      socket.send(utf8.encode(jsonEncode({'lokokb': 1, 'c': b64url(challenge), 'p': b64url(p)})), broadcast, probePort);
      // Only an answer to this challenge, and only while it is outstanding.
      return await found.future.timeout(_probeTimeout, onTimeout: () => null);
    } finally {
      await sub.cancel();
      socket.close();
    }
  }

  /// Whether a discovery answer is the one expected for the current challenge.
  static bool answerMatches(List<int> data, List<int> expected) {
    try {
      final msg = jsonDecode(utf8.decode(data));
      if (msg is! Map || msg['lokokb'] != 1) {
        return false;
      }
      final r = b64urlDecode(msg['r'] as String?);
      return r != null && Digest(r) == Digest(expected);
    } on Object {
      return false;
    }
  }
}

enum PairingOutcome { paired, denied, expired, failed, canceled }

class PairingResult {
  final PairingOutcome outcome;

  /// Set when paired.
  final String? readerName;
  final Uint8List? secret;

  const PairingResult(this.outcome, {this.readerName, this.secret});
}

/// A pairing in progress: the number to show, and the reader's decision.
class PairingSession {
  final PairingOffer offer;
  final String code;
  final _Exchange _ex;
  final _result = Completer<PairingResult>();
  bool _canceled = false;

  PairingSession._(this.offer, this.code, this._ex);

  Future<PairingResult> get result => _result.future;

  void _finish(PairingResult r) {
    if (!_result.isCompleted) {
      _result.complete(r);
    }
    _ex.close();
  }

  Future<void> _run(Map<String, dynamic> pairRequest) async {
    try {
      final reply = await _ex.request(pairRequest, timeout: _pairDecisionTimeout);
      if (_canceled) {
        return;
      }
      if (!reply.ok) {
        _finish(
          PairingResult(switch (reply.error) {
            'denied' => PairingOutcome.denied,
            'expired' || 'used' || 'invalid' || 'not_pairing' => PairingOutcome.expired,
            _ => PairingOutcome.failed,
          }),
        );
        return;
      }
      final secret = b64urlDecode(reply.json['secret'] as String?);
      if (secret == null || secret.length != 32) {
        _finish(const PairingResult(PairingOutcome.failed));
        return;
      }
      // Two-phase: the reader stores this phone only after this confirm, and
      // the phone stores the reader only after the reader acknowledges it.
      final ack = await _ex.request({'op': 'confirm'});
      _finish(
        ack.ok
            ? PairingResult(PairingOutcome.paired, readerName: (reply.json['name'] as String?) ?? offer.readerName, secret: secret)
            : const PairingResult(PairingOutcome.failed),
      );
    } on Object {
      _finish(PairingResult(_canceled ? PairingOutcome.canceled : PairingOutcome.failed));
    }
  }

  /// Gives up; the reader sees the connection close and cancels its prompt.
  void cancel() {
    _canceled = true;
    _finish(const PairingResult(PairingOutcome.canceled));
  }
}

/// Splits [text] into pieces of at most [maxBytes] UTF-8 bytes, never inside a
/// character.
List<String> splitUtf8(String text, {int maxBytes = maxChunkBytes}) {
  final chunks = <String>[];
  final buf = StringBuffer();
  var size = 0;
  for (final rune in text.runes) {
    final ch = String.fromCharCode(rune);
    final n = utf8.encode(ch).length;
    if (size + n > maxBytes && size > 0) {
      chunks.add(buf.toString());
      buf.clear();
      size = 0;
    }
    buf.write(ch);
    size += n;
  }
  if (size > 0) {
    chunks.add(buf.toString());
  }
  return chunks;
}
