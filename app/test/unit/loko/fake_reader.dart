import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:localsend_app/loko/reader_client.dart';

import 'test_certs.dart';

String fingerprintOf(String pem) => hex(sha256.convert(pemToDer(pem)).bytes);

final readerFingerprint = fingerprintOf(readerCert);
final phoneIdentity = PhoneIdentity(certificatePem: phoneCert, privateKeyPem: phoneKey);

/// A reader in this process that speaks koplugin/PROTOCOL.md over real TLS,
/// with what the reader does next left to the test.
class FakeReader {
  final SecureServerSocket _server;
  final String name;

  /// Bytes each connection sent after its handshake, in connection order.
  final received = <int>[];

  /// Fingerprints of the client certificates seen.
  final clients = <String?>[];

  final requests = <Map<String, dynamic>>[];

  // Pairing.
  Uint8List? token;
  bool tokenUsed = false;
  String? shownCode;
  Completer<bool>? _decision;
  final _pending = StreamController<String>.broadcast();
  bool closedWhilePending = false;

  /// Phone fingerprint -> secret.
  final paired = <String, Uint8List>{};

  // The focused text field.
  bool fieldOpen = true;
  int focusSerial = 1;
  final inserted = StringBuffer();

  /// Runs before each text request is handled, with the request's index.
  void Function(int index)? beforeText;

  FakeReader._(this._server, this.name) {
    // A phone that refuses our certificate ends the handshake: not an error here.
    _server.listen(_serve, onError: (Object _) {});
  }

  static Future<FakeReader> start({String host = '127.0.0.1', String cert = readerCert, String key = readerKey, String name = 'Test Kindle'}) async {
    // Dart's server checks client certificates against its trust store, so
    // trust the test phone. The plugin takes any certificate and checks the pin.
    final context = SecurityContext(withTrustedRoots: false)
      ..useCertificateChainBytes(utf8.encode(cert))
      ..usePrivateKeyBytes(utf8.encode(key))
      ..setTrustedCertificatesBytes(utf8.encode(phoneCert));
    final server = await SecureServerSocket.bind(host, 0, context, requestClientCertificate: true);
    return FakeReader._(server, name);
  }

  int get port => _server.port;
  String get host => _server.address.address;

  /// Streams the 6-digit number each time a pairing waits for a decision.
  Stream<String> get pending => _pending.stream;

  Future<void> close() => _server.close();

  /// Starts pairing, like opening "Pair a phone", and returns the QR text.
  String offer() {
    token = Uint8List.fromList(List.generate(16, (i) => i * 7 + 3));
    tokenUsed = false;
    final q = 'v=1&h=$host&p=$port&t=${b64url(token!)}&f=${b64url(unhex(readerFingerprint))}&n=${Uri.encodeComponent(name)}';
    return 'lokokb://pair?$q';
  }

  void decide(bool allow) => _decision?.complete(allow);

  Uint8List secretFor(String phoneFp) => paired[phoneFp]!;

  Future<void> _serve(SecureSocket socket) async {
    final index = received.length;
    received.add(0);
    final peer = socket.peerCertificate;
    final fp = peer == null ? null : hex(sha256.convert(peer.der).bytes);
    clients.add(fp);
    // Read eagerly, so a phone that hangs up is noticed while a request waits.
    void Function()? onClosed;
    final incoming = StreamController<String>();
    socket
        .map((chunk) {
          received[index] += chunk.length;
          return chunk;
        })
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          incoming.add,
          onDone: () {
            onClosed?.call();
            unawaited(incoming.close());
          },
          onError: (Object _) {
            onClosed?.call();
            unawaited(incoming.close());
          },
          cancelOnError: true,
        );
    final lines = StreamIterator(incoming.stream);
    Map<String, dynamic>? confirming;
    try {
      while (await lines.moveNext()) {
        final req = jsonDecode(lines.current) as Map<String, dynamic>;
        requests.add(req);
        Map<String, dynamic> reply;
        if (req['op'] == 'pair') {
          reply = await _pair(req, fp!, (cb) => onClosed = cb, lines);
          if (reply['ok'] == true) {
            confirming = reply;
          }
        } else if (req['op'] == 'confirm') {
          if (confirming == null) {
            reply = {'ok': false, 'error': 'bad_request'};
          } else {
            paired[fp!] = b64urlDecode(confirming['secret'] as String)!;
            reply = {'ok': true};
          }
        } else if (fp == null || !paired.containsKey(fp)) {
          reply = {'ok': false, 'error': 'not_paired'};
        } else if (req['op'] == 'text') {
          reply = _text(req);
        } else if (req['op'] == 'unpair') {
          paired.remove(fp);
          reply = {'ok': true};
        } else {
          reply = {'ok': false, 'error': 'bad_request'};
        }
        socket.write('${jsonEncode(reply)}\n');
        await socket.flush();
      }
    } on Object {
      // The phone went away.
    } finally {
      socket.destroy();
    }
  }

  var _texts = 0;

  Map<String, dynamic> _text(Map<String, dynamic> req) {
    beforeText?.call(_texts++);
    final text = req['text'] as String;
    if (utf8.encode(text).length > maxChunkBytes) {
      return {'ok': false, 'error': 'too_long'};
    }
    final session = req['session'];
    if (!fieldOpen) {
      return {'ok': false, 'error': session == null ? 'no_field' : 'field_changed'};
    }
    if (session != null && session != '$focusSerial') {
      return {'ok': false, 'error': 'field_changed'};
    }
    inserted.write(text);
    return {'ok': true, 'session': '$focusSerial'};
  }

  Future<Map<String, dynamic>> _pair(
    Map<String, dynamic> req,
    String fp,
    void Function(void Function()) whenClosed,
    StreamIterator<String> lines,
  ) async {
    if (token == null) {
      return {'ok': false, 'error': 'not_pairing'};
    }
    final given = b64urlDecode(req['token'] as String?);
    final nonce = b64urlDecode(req['nonce'] as String?);
    if (given == null || nonce == null || nonce.length != 16 || b64url(given) != b64url(token!)) {
      return {'ok': false, 'error': 'invalid'};
    }
    if (tokenUsed) {
      return {'ok': false, 'error': 'used'};
    }
    tokenUsed = true;
    shownCode = pairingCode(token: token!, nonce: nonce, readerFp: unhex(readerFingerprint), phoneFp: unhex(fp));
    _decision = Completer<bool>();
    // A phone that disconnects cancels the prompt.
    whenClosed(() {
      if (!(_decision?.isCompleted ?? true)) {
        closedWhilePending = true;
        _decision!.complete(false);
      }
    });
    _pending.add(shownCode!);
    final allow = await _decision!.future;
    if (!allow) {
      return {'ok': false, 'error': 'denied'};
    }
    final secret = Uint8List.fromList(List.generate(32, (i) => 255 - i));
    return {'ok': true, 'name': name, 'secret': b64url(secret)};
  }
}

/// Answers discovery probes for one pairing secret, like the reader's UDP listener.
class FakeProbeAnswerer {
  final RawDatagramSocket socket;
  final Uint8List secret;
  int probes = 0;

  /// Sends this many bytes as the answer instead of the right one.
  List<int> Function(List<int> challenge)? answer;

  FakeProbeAnswerer._(this.socket, this.secret) {
    socket.listen((event) {
      if (event != RawSocketEvent.read) {
        return;
      }
      final d = socket.receive();
      if (d == null) {
        return;
      }
      final msg = jsonDecode(utf8.decode(d.data)) as Map<String, dynamic>;
      final c = b64urlDecode(msg['c'] as String)!;
      final p = Hmac(sha256, secret).convert([...utf8.encode('lokokb-probe-v1'), ...c]).bytes.sublist(0, 16);
      if (b64url(p) != msg['p']) {
        return;
      }
      probes++;
      final r = answer?.call(c) ?? Hmac(sha256, secret).convert([...utf8.encode('lokokb-answer-v1'), ...c]).bytes.sublist(0, 16);
      socket.send(utf8.encode(jsonEncode({'lokokb': 1, 'r': b64url(r)})), d.address, d.port);
    });
  }

  static Future<FakeProbeAnswerer> start(String host, Uint8List secret) async {
    return FakeProbeAnswerer._(await RawDatagramSocket.bind(host, 0), secret);
  }

  int get port => socket.port;

  void close() => socket.close();
}
