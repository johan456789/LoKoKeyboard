import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/loko/loko_provider.dart';
import 'package:localsend_app/loko/loko_readers.dart';
import 'package:localsend_app/loko/reader_client.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_reader.dart';
import 'test_certs.dart';

/// The phone side against an in-process reader, over real TLS.
void main() {
  late FakeReader reader;
  late RefenaContainer ref;
  late Uint8List secret;

  ReaderClient client({int probePort = 1}) => ReaderClient(identity: phoneIdentity, broadcast: InternetAddress('127.0.0.2'), probePort: probePort);

  RefenaContainer container(ReaderClient c) => RefenaContainer(overrides: [lokoClientProvider.overrideWithValue(c)]);

  /// Pairs through the real protocol, as the match page does.
  Future<void> pair() async {
    final offer = PairingOffer.parse(reader.offer())!;
    final shown = reader.pending.first;
    final session = await ref.read(lokoClientProvider).pair(offer, 'Pixel');
    await shown;
    reader.decide(true);
    await ref.notifier(lokoProvider).addPaired(offer, await session.result);
    secret = reader.secretFor(phoneIdentity.fingerprint);
  }

  LokoNotifier notifier() => ref.notifier(lokoProvider);
  LokoState state() => ref.read(lokoProvider);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    reader = await FakeReader.start(host: '127.0.0.2');
    ref = container(client());
    await pair();
  });

  tearDown(() => reader.close());

  test('pairing stores the reader with its secret and chooses it', () async {
    expect(state().target?.name, 'Test Kindle');
    expect(state().target?.host, '127.0.0.2');
    expect(b64urlDecode(state().target!.secret), secret);

    // A restart finds it again.
    final again = container(client());
    await again.notifier(lokoProvider).restore();
    expect(again.read(lokoProvider).target?.fingerprint, readerFingerprint);
  });

  test('sends text into the field', () async {
    expect(await notifier().send('Hello\nworld'), 'Hello\nworld');
    expect(reader.inserted.toString(), 'Hello\nworld');
    expect(state().error, isNull);
  });

  test('long text goes in pieces bound to one field, split between characters', () async {
    final text = '${'a' * 4095}\n${'é' * 3000}';
    expect(await notifier().send(text), text);
    expect(reader.inserted.toString(), text);
    final texts = reader.requests.where((r) => r['op'] == 'text').toList();
    expect(texts, hasLength(3));
    expect(texts[0]['text'], '${'a' * 4095}\n');
    expect(texts[0].containsKey('session'), isFalse);
    expect(texts[1]['session'], '1');
    expect(texts[2]['session'], '1');
  });

  test('stops when the field changes between pieces and never sends again by itself', () async {
    reader.beforeText = (i) {
      if (i == 1) {
        reader.focusSerial++;
      }
    };
    final text = '${'a' * 4096}${'b' * 4096}${'c' * 10}';
    final sent = await notifier().send(text);
    expect(sent, 'a' * 4096);
    expect(reader.inserted.toString(), 'a' * 4096);
    expect(state().error, 'Sent part of the text: the text field on Test Kindle closed or changed');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(reader.requests.where((r) => r['op'] == 'text'), hasLength(2));
  });

  test('no open field sends nothing', () async {
    reader.fieldOpen = false;
    expect(await notifier().send('hi'), '');
    expect(state().error, 'Open a text field on Test Kindle');
    expect(state().readers, hasLength(1));
  });

  test('a reader that removed this phone is forgotten, with a reason', () async {
    reader.paired.clear();
    expect(await notifier().send('hi'), '');
    expect(state().error, 'Test Kindle no longer accepts this phone. Pair it again.');
    expect(state().readers, isEmpty);
  });

  test('an unreachable reader stays paired', () async {
    await reader.close();
    expect(await notifier().send('hi'), '');
    expect(state().error, 'Could not reach Test Kindle. Open a text field on it, on the same Wi-Fi as this phone.');
    expect(state().readers, hasLength(1));
  });

  test('remove asks the reader to forget this phone', () async {
    expect(await notifier().remove(state().target!), RemoveOutcome.removedOnReader);
    expect(reader.paired, isEmpty);
    expect(state().readers, isEmpty);
  });

  test('remove while the reader is away is only local', () async {
    await reader.close();
    expect(await notifier().remove(state().target!), RemoveOutcome.forgottenLocally);
    expect(state().readers, isEmpty);
  });

  group('a reader that moved', () {
    Future<void> moveTo(String host) async {
      final r = state().target!;
      await LokoReaderStore().save([r.withHost(host)], r.fingerprint);
      await notifier().restore();
    }

    test('is found by its secret and the new address is saved after it answered', () async {
      final answerer = await FakeProbeAnswerer.start('127.0.0.2', secret);
      addTearDown(answerer.close);
      ref = container(client(probePort: answerer.port));
      await notifier().restore();
      await moveTo('127.0.0.3');

      expect(await notifier().send('hi'), 'hi');
      expect(answerer.probes, 1);
      expect(state().target!.host, '127.0.0.2');
      final (saved, _) = await LokoReaderStore().load();
      expect(saved.single.host, '127.0.0.2');
    });

    test('an answer from a device without the pinned certificate changes nothing', () async {
      // Something at the answering address that is not the reader.
      final impostor = await FakeReader.start(host: '127.0.0.4', cert: otherCert, key: otherKey);
      addTearDown(impostor.close);
      final answerer = await FakeProbeAnswerer.start('127.0.0.4', secret);
      addTearDown(answerer.close);
      final c = ReaderClient(identity: phoneIdentity, broadcast: InternetAddress('127.0.0.4'), probePort: answerer.port);
      ref = container(c);
      await notifier().restore();
      final r = state().target!;
      // Same port as the impostor, so only the pin tells them apart.
      await LokoReaderStore().save([
        PairedReader(fingerprint: r.fingerprint, name: r.name, host: '127.0.0.3', port: impostor.port, secret: r.secret, pairedAt: r.pairedAt),
      ], r.fingerprint);
      await notifier().restore();

      expect(await notifier().send('secret words'), '');
      expect(impostor.requests, isEmpty);
      expect(state().target!.host, '127.0.0.3');
      expect(state().readers, hasLength(1));
    });
  });
}
