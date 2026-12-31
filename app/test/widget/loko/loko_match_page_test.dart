import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/loko/loko_pairing_page.dart';
import 'package:localsend_app/loko/loko_provider.dart';
import 'package:localsend_app/loko/reader_client.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../unit/loko/fake_reader.dart';
import '../../unit/loko/test_certs.dart';

/// The match page against an in-process reader over real TLS.
void main() {
  late FakeReader reader;
  late RefenaContainer ref;

  setUp(() => SharedPreferences.setMockInitialValues({}));

  /// Opens the match page from a home screen, so closing it can be seen.
  Future<void> open(WidgetTester tester, PairingOffer offer) async {
    ref = RefenaContainer(overrides: [lokoClientProvider.overrideWithValue(ReaderClient(identity: phoneIdentity))]);
    await tester.pumpWidget(
      RefenaScope.withContainer(
        container: ref,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () =>
                    Navigator.of(
                      context,
                    ).push(
                      MaterialPageRoute<void>(
                        builder: (_) => LokoMatchPage(offer: offer, phoneName: () async => 'Test phone'),
                      ),
                    ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
  }

  /// Alternates real time, for the sockets, with frames, for the page's
  /// fake-async zone, until [done] holds.
  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 150 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      // Also advances fake time, which the TLS layer's zero-delay timers need.
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'timed out');
    await tester.pump(const Duration(milliseconds: 500));
  }

  bool showing(String text) => find.text(text).evaluate().isNotEmpty;

  bool codeShown() => find.byKey(const ValueKey('loko-pairing-code')).evaluate().isNotEmpty;

  String shownOnPhone(WidgetTester tester) => tester.widget<Text>(find.byKey(const ValueKey('loko-pairing-code'))).data!.replaceAll(' ', '');

  tearDown(() async {
    await reader.close();
  });

  testWidgets('shows the reader number and pairs after Allow', (tester) async {
    reader = (await tester.runAsync(FakeReader.start))!;
    await open(tester, PairingOffer.parse(reader.offer())!);
    await until(tester, () => codeShown() && reader.shownCode != null);
    final code = reader.shownCode;

    expect(shownOnPhone(tester), code);
    expect(find.text('Tap Allow on Test Kindle if it shows this number'), findsOneWidget);
    expect(reader.requests.single['name'], 'Test phone');

    reader.decide(true);
    await until(tester, () => showing('Paired with Test Kindle'));
    expect(find.byType(LokoMatchPage), findsNothing);
    expect(find.text('Paired with Test Kindle'), findsOneWidget);
    expect(ref.read(lokoProvider).target?.fingerprint, readerFingerprint);
    expect(reader.paired.keys, [phoneIdentity.fingerprint]);
  });

  testWidgets('Deny on the reader is explained and nothing is stored', (tester) async {
    reader = (await tester.runAsync(FakeReader.start))!;
    await open(tester, PairingOffer.parse(reader.offer())!);
    await until(tester, () => codeShown() && reader.shownCode != null);

    reader.decide(false);
    await until(tester, () => showing('Pairing was not allowed on Test Kindle.'));
    expect(find.text('Pairing was not allowed on Test Kindle.'), findsOneWidget);
    expect(find.text('Close'), findsOneWidget);
    expect(ref.read(lokoProvider).readers, isEmpty);
  });

  testWidgets('a spent code says it expired', (tester) async {
    reader = (await tester.runAsync(FakeReader.start))!;
    final offer = PairingOffer.parse(reader.offer())!;
    reader.tokenUsed = true;
    await open(tester, offer);
    await until(tester, () => showing('This code has expired. Make a new one on the reader.'));
    expect(find.text('This code has expired. Make a new one on the reader.'), findsOneWidget);
  });

  testWidgets('Cancel closes the page and cancels the prompt on the reader', (tester) async {
    reader = (await tester.runAsync(FakeReader.start))!;
    await open(tester, PairingOffer.parse(reader.offer())!);
    await until(tester, () => codeShown() && reader.shownCode != null);

    await tester.tap(find.text('Cancel'));
    await until(tester, () => reader.closedWhilePending);
    expect(find.byType(LokoMatchPage), findsNothing);
    expect(reader.paired, isEmpty);
    expect(ref.read(lokoProvider).readers, isEmpty);
  });

  testWidgets('another certificate at the address is refused with its own message', (tester) async {
    reader = (await tester.runAsync(() => FakeReader.start(cert: otherCert, key: otherKey)))!;
    final real = PairingOffer.parse(reader.offer())!;
    final pinned = PairingOffer(
      host: real.host,
      port: real.port,
      token: real.token,
      readerFingerprint: fingerprintOf(readerCert),
      readerName: 'Test Kindle',
    );
    await open(tester, pinned);
    await until(tester, () => showing('Something else answered at the address in the code. Make a new code on the reader and try again.'));
    expect(find.text('Something else answered at the address in the code. Make a new code on the reader and try again.'), findsOneWidget);
    expect(reader.requests, isEmpty);
  });
}
