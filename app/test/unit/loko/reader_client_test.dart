import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:localsend_app/loko/reader_client.dart';
import 'package:test/test.dart';

import 'fake_reader.dart';
import 'test_certs.dart';

void main() {
  late FakeReader reader;
  late ReaderClient client;

  setUp(() async {
    reader = await FakeReader.start();
    client = ReaderClient(identity: phoneIdentity);
  });

  tearDown(() => reader.close());

  group('pinning', () {
    test('talks to the pinned reader and presents the phone certificate', () async {
      reader.paired[phoneIdentity.fingerprint] = Uint8List(32);
      final reply = await client.request(reader.host, reader.port, readerFingerprint, {'op': 'text', 'text': 'hi'});
      expect(reply.ok, isTrue);
      expect(reader.clients.single, phoneIdentity.fingerprint);
      expect(reader.inserted.toString(), 'hi');
    });

    test('refuses another certificate before writing anything', () async {
      final impostor = await FakeReader.start(cert: otherCert, key: otherKey);
      addTearDown(impostor.close);
      await expectLater(
        client.request(impostor.host, impostor.port, readerFingerprint, {'op': 'text', 'text': 'secret words'}),
        throwsA(isA<ReaderPinMismatch>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(impostor.requests, isEmpty);
      expect(impostor.received.every((n) => n == 0), isTrue);
    });

    test('refuses another certificate even when the system would trust it', () async {
      // otherCert is valid for 127.0.0.1 and trusted by this context, so normal
      // validation passes and only the pin can stop the request.
      final impostor = await FakeReader.start(cert: otherCert, key: otherKey);
      addTearDown(impostor.close);
      final trusting = ReaderClient(
        identity: phoneIdentity,
        contextFactory: () => SecurityContext(withTrustedRoots: false)..setTrustedCertificatesBytes(utf8.encode(otherCert)),
      );
      await expectLater(
        trusting.request(impostor.host, impostor.port, readerFingerprint, {'op': 'text', 'text': 'secret words'}),
        throwsA(isA<ReaderPinMismatch>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(impostor.clients, hasLength(1), reason: 'the handshake completed');
      expect(impostor.requests, isEmpty);
      expect(impostor.received.single, 0);
    });

    test('reports a closed port as unreachable', () async {
      final port = reader.port;
      await reader.close();
      await expectLater(client.request('127.0.0.1', port, readerFingerprint, {'op': 'hello'}), throwsA(isA<ReaderUnreachable>()));
    });

    test('a TLS failure that is not the pin is unreachable, not another device', () async {
      // Something that is not TLS at all: the handshake fails before any certificate is seen.
      final server = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(server.close);
      server.listen((s) {
        s.add(utf8.encode('HTTP/1.1 400 Bad Request\r\n\r\n'));
        unawaited(s.close());
      });
      await expectLater(client.request('127.0.0.1', server.port, readerFingerprint, {'op': 'hello'}), throwsA(isA<ReaderUnreachable>()));
    });

    test('stops reading a reply that never ends', () async {
      final context = SecurityContext()
        ..useCertificateChainBytes(utf8.encode(readerCert))
        ..usePrivateKeyBytes(utf8.encode(readerKey));
      final server = await SecureServerSocket.bind('127.0.0.1', 0, context);
      addTearDown(server.close);
      server.listen((s) {
        s.listen((_) {}, onError: (Object _) {});
        unawaited(s.done.catchError((Object _) {}));
        final junk = 'x' * 1024;
        for (var i = 0; i < 100; i++) {
          s.write(junk);
        }
      });
      await expectLater(client.request('127.0.0.1', server.port, readerFingerprint, {'op': 'hello'}), throwsA(isA<ReaderUnreachable>()));
    });
  });

  group('pairing', () {
    test('shows the reader number and pairs after Allow and the confirm', () async {
      final offer = PairingOffer.parse(reader.offer())!;
      expect(offer.readerFingerprint, readerFingerprint);
      expect(offer.readerName, 'Test Kindle');
      final shown = reader.pending.first;
      final session = await client.pair(offer, 'Pixel');
      expect(await shown, session.code);
      expect(reader.paired, isEmpty);
      reader.decide(true);
      final result = await session.result;
      expect(result.outcome, PairingOutcome.paired);
      expect(result.readerName, 'Test Kindle');
      expect(result.secret, reader.secretFor(phoneIdentity.fingerprint));
      expect(reader.requests.map((r) => r['op']), ['pair', 'confirm']);
    });

    test('Deny ends without a secret', () async {
      final shown = reader.pending.first;
      final session = await client.pair(PairingOffer.parse(reader.offer())!, 'Pixel');
      await shown;
      reader.decide(false);
      final result = await session.result;
      expect(result.outcome, PairingOutcome.denied);
      expect(result.secret, isNull);
      expect(reader.paired, isEmpty);
    });

    test('a spent code is expired', () async {
      final qr = reader.offer();
      final shown = reader.pending.first;
      final first = await client.pair(PairingOffer.parse(qr)!, 'Pixel');
      await shown;
      reader.decide(false);
      await first.result;
      final again = await client.pair(PairingOffer.parse(qr)!, 'Pixel');
      expect((await again.result).outcome, PairingOutcome.expired);
    });

    test('cancel closes the connection, which cancels the prompt on the reader', () async {
      final shown = reader.pending.first;
      final session = await client.pair(PairingOffer.parse(reader.offer())!, 'Pixel');
      await shown;
      session.cancel();
      expect((await session.result).outcome, PairingOutcome.canceled);
      for (var i = 0; i < 50 && !reader.closedWhilePending; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(reader.closedWhilePending, isTrue);
      expect(reader.paired, isEmpty);
    });

    test('a pairing code to another reader never reaches it', () async {
      final impostor = await FakeReader.start(cert: otherCert, key: otherKey);
      addTearDown(impostor.close);
      final real = PairingOffer.parse(reader.offer())!;
      final redirected = PairingOffer(
        host: impostor.host,
        port: impostor.port,
        token: real.token,
        readerFingerprint: real.readerFingerprint,
        readerName: 'x',
      );
      await expectLater(client.pair(redirected, 'Pixel'), throwsA(isA<ReaderPinMismatch>()));
      expect(impostor.requests, isEmpty);
    });

    test('the number depends on the nonce and both certificates', () {
      // Same known answer as koplugin/spec/run.lua.
      final token = List.filled(16, 0x74);
      final nonce = List.filled(16, 0x6e);
      final a = List.filled(32, 0x6b);
      final b = List.filled(32, 0x70);
      final code = pairingCode(token: token, nonce: nonce, readerFp: a, phoneFp: b);
      expect(code, '770869');
      expect(pairingCode(token: token, nonce: List.filled(16, 9), readerFp: a, phoneFp: b), isNot(code));
      expect(pairingCode(token: token, nonce: nonce, readerFp: b, phoneFp: a), isNot(code));
    });

    test('matches the plugin known-answer number', () {
      // The same inputs as koplugin/spec/run.lua: 't'x16, 'n'x16, 'k'x32, 'p'x32.
      final code = pairingCode(
        token: utf8.encode('t' * 16),
        nonce: utf8.encode('n' * 16),
        readerFp: utf8.encode('k' * 32),
        phoneFp: utf8.encode('p' * 32),
      );
      expect(code, '770869');
    });
  });

  group('pairing code parsing', () {
    final fp = b64url(List.filled(32, 1));
    final token = b64url(List.filled(16, 2));

    test('takes a valid code', () {
      final offer = PairingOffer.parse('lokokb://pair?v=1&h=192.168.1.5&p=53319&t=$token&f=$fp&n=Kindle%20Oasis')!;
      expect(offer.host, '192.168.1.5');
      expect(offer.port, 53319);
      expect(offer.readerName, 'Kindle Oasis');
    });

    for (final bad in [
      'https://example.com',
      'lokokb://pair?v=2&h=192.168.1.5&p=53319&t=$token&f=$fp',
      'lokokb://pair?v=1&h=example.com&p=53319&t=$token&f=$fp',
      'lokokb://pair?v=1&h=192.168.1.5&p=0&t=$token&f=$fp',
      'lokokb://pair?v=1&h=192.168.1.5&p=53319&t=AAAA&f=$fp',
      'lokokb://pair?v=1&h=192.168.1.5&p=53319&t=$token&f=AAAA',
      'lokokb://pair?v=1&h=192.168.1.5&p=53319&t=$token+&f=$fp',
    ]) {
      test('refuses $bad', () => expect(PairingOffer.parse(bad), isNull));
    }
  });

  group('discovery', () {
    final secret = Uint8List.fromList(List.generate(32, (i) => i));

    test('finds the reader that knows the secret', () async {
      final answerer = await FakeProbeAnswerer.start('127.0.0.2', secret);
      addTearDown(answerer.close);
      final probing = ReaderClient(identity: phoneIdentity, broadcast: InternetAddress('127.0.0.2'), probePort: answerer.port);
      expect(await probing.probe(secret), '127.0.0.2');
      expect(answerer.probes, 1);
    });

    test('a reader with another secret stays silent', () async {
      final answerer = await FakeProbeAnswerer.start('127.0.0.2', Uint8List(32));
      addTearDown(answerer.close);
      final probing = ReaderClient(identity: phoneIdentity, broadcast: InternetAddress('127.0.0.2'), probePort: answerer.port);
      expect(await probing.probe(secret), isNull);
      expect(answerer.probes, 0);
    });

    test('ignores an answer to another challenge', () async {
      final answerer = await FakeProbeAnswerer.start('127.0.0.2', secret);
      addTearDown(answerer.close);
      // A replayed answer: right secret, stale challenge.
      answerer.answer = (_) => List.filled(16, 0);
      final probing = ReaderClient(identity: phoneIdentity, broadcast: InternetAddress('127.0.0.2'), probePort: answerer.port);
      expect(await probing.probe(secret), isNull);
      expect(answerer.probes, 1);
    });

    test('answerMatches needs the exact bytes', () {
      final expected = List.filled(16, 7);
      expect(ReaderClient.answerMatches(utf8.encode(jsonEncode({'lokokb': 1, 'r': b64url(expected)})), expected), isTrue);
      expect(ReaderClient.answerMatches(utf8.encode(jsonEncode({'lokokb': 1, 'r': b64url(List.filled(16, 8))})), expected), isFalse);
      expect(ReaderClient.answerMatches(utf8.encode(jsonEncode({'lokokb': 2, 'r': b64url(expected)})), expected), isFalse);
      expect(ReaderClient.answerMatches(utf8.encode('not json'), expected), isFalse);
    });
  });

  group('splitUtf8', () {
    test('keeps short text whole', () => expect(splitUtf8('hello', maxBytes: 10), ['hello']));

    test('never splits a character', () {
      // é is 2 bytes, 😀 is 4.
      final chunks = splitUtf8('aé😀b', maxBytes: 4);
      expect(chunks, ['aé', '😀', 'b']);
      expect(chunks.every((c) => utf8.encode(c).length <= 4), isTrue);
    });

    test('a newline at the split stays a character of its own piece', () {
      final text = '${'a' * 4095}\nnext line';
      final chunks = splitUtf8(text);
      expect(chunks, ['${'a' * 4095}\n', 'next line']);
      expect(chunks.join(), text);
    });

    test('a newline starting the next piece', () {
      final text = '${'a' * 4096}\nb';
      expect(splitUtf8(text), ['a' * 4096, '\nb']);
    });
  });
}
