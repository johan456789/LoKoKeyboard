import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/loko/loko_page.dart';
import 'package:localsend_app/loko/loko_provider.dart';
import 'package:localsend_app/loko/loko_readers.dart';
import 'package:localsend_app/loko/loko_readers_page.dart';
import 'package:localsend_app/loko/reader_client.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

PairedReader _reader(String fp, String name) =>
    PairedReader(fingerprint: fp, name: name, host: '192.168.0.2', port: readerPort, secret: b64url(Uint8List(32)), pairedAt: DateTime(2026, 12, 28));

final _kindle = _reader('aa' * 32, 'Kindle');
final _kobo = _reader('bb' * 32, 'Kobo');

/// Requests wait until the test answers them.
class _Client extends ReaderClient {
  final requests = <({String pin, Map<String, dynamic> body, Completer<ReaderReply> reply})>[];

  _Client()
    : super(
        identity: const PhoneIdentity(certificatePem: '', privateKeyPem: ''),
      );

  @override
  Future<ReaderReply> request(String host, int port, String pin, Map<String, dynamic> body) {
    final reply = Completer<ReaderReply>();
    requests.add((pin: pin, body: body, reply: reply));
    return reply.future;
  }

  @override
  Future<String?> probe(Uint8List secret) async => null;

  void answer(Map<String, dynamic> json) => requests.last.reply.complete(ReaderReply(json));

  void unreachable() => requests.last.reply.completeError(const ReaderUnreachable('test'));
}

void main() {
  late RefenaContainer ref;
  late _Client client;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Future<void> mount(WidgetTester tester, {List<PairedReader> readers = const [], String? selected}) async {
    await LokoReaderStore().save(readers, selected);
    client = _Client();
    ref = RefenaContainer(overrides: [lokoClientProvider.overrideWithValue(client)]);
    await tester.pumpWidget(
      RefenaScope.withContainer(
        key: UniqueKey(),
        container: ref,
        child: MaterialApp(
          home: LokoPage(key: UniqueKey(), onStart: (context, ref) async {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openMenu(WidgetTester tester) async {
    await tester.tap(find.byIcon(Icons.arrow_drop_down));
    await tester.pumpAndSettle();
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
  }

  Future<void> tapSend(WidgetTester tester) async {
    await tester.tap(find.text('Send'));
    await tester.pump();
  }

  String text(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField)).controller!.text;

  bool sendEnabled(WidgetTester tester) =>
      tester.widget<ButtonStyleButton>(find.ancestor(of: find.text('Send'), matching: find.byWidgetPredicate((w) => w is FilledButton))).enabled;

  group('reader menu', () {
    testWidgets('with nothing paired, offers pairing only', (tester) async {
      await mount(tester);
      expect(find.text('Pair a reader'), findsOneWidget);
      await type(tester, 'hello');
      expect(sendEnabled(tester), isFalse);

      await openMenu(tester);
      expect(find.text('Pair a reader…'), findsOneWidget);
      expect(find.text('Manage readers'), findsNothing);
    });

    testWidgets('lists paired readers, marks the chosen one and remembers a new choice', (tester) async {
      await mount(tester, readers: [_kindle, _kobo], selected: _kindle.fingerprint);
      expect(find.text('Kindle'), findsOneWidget);

      await openMenu(tester);
      expect(find.widgetWithText(MenuItemButton, 'Kobo'), findsOneWidget);
      expect(find.text('Manage readers'), findsOneWidget);
      final kindleItem = tester.widget<MenuItemButton>(find.widgetWithText(MenuItemButton, 'Kindle'));
      expect(kindleItem.trailingIcon, isNotNull);

      await tester.tap(find.widgetWithText(MenuItemButton, 'Kobo'));
      await tester.pumpAndSettle();
      expect(ref.read(lokoProvider).target, isNotNull);
      final (_, selected) = await LokoReaderStore().load();
      expect(selected, _kobo.fingerprint);
    });
  });

  group('sending', () {
    Future<void> mountAndSend(WidgetTester tester, String text) async {
      await mount(tester, readers: [_kindle], selected: _kindle.fingerprint);
      await type(tester, text);
      await tapSend(tester);
    }

    testWidgets('sends to the pinned reader and clears the box only after success', (tester) async {
      await mountAndSend(tester, 'hello');
      expect(client.requests.single.pin, _kindle.fingerprint);
      expect(client.requests.single.body, {'op': 'text', 'text': 'hello'});
      expect(text(tester), 'hello');

      client.answer({'ok': true, 'session': '1'});
      await tester.pumpAndSettle();
      expect(text(tester), '');
    });

    testWidgets('blocks a second send while one is in flight', (tester) async {
      await mountAndSend(tester, 'hello');
      expect(find.text('Send'), findsNothing);
      expect(find.text('Cancel'), findsOneWidget);
    });

    testWidgets('keeps what was typed while sending', (tester) async {
      await mountAndSend(tester, 'hello');
      await type(tester, 'hello world');
      client.answer({'ok': true, 'session': '1'});
      await tester.pumpAndSettle();
      expect(text(tester), ' world');
    });

    testWidgets('keeps everything when the sent text was edited while sending', (tester) async {
      await mountAndSend(tester, 'hello');
      await type(tester, 'Hello there');
      client.answer({'ok': true, 'session': '1'});
      await tester.pumpAndSettle();
      expect(text(tester), 'Hello there');
    });

    testWidgets('after a partial send keeps only what did not arrive', (tester) async {
      final long = '${'a' * maxChunkBytes}tail';
      await mountAndSend(tester, long);
      client.answer({'ok': true, 'session': '1'});
      await tester.pump();
      expect(client.requests.last.body, {'op': 'text', 'text': 'tail', 'session': '1'});
      client.answer({'ok': false, 'error': 'field_changed'});
      await tester.pumpAndSettle();

      expect(text(tester), 'tail');
      expect(find.text('Sent part of the text: the text field on Kindle closed or changed'), findsOneWidget);
      expect(client.requests, hasLength(2));
    });

    for (final (reply, message) in [
      ({'ok': false, 'error': 'no_field'}, 'Open a text field on Kindle'),
      ({'ok': false, 'error': 'too_long'}, 'Could not send to Kindle'),
    ]) {
      testWidgets('keeps the text and explains ${reply['error']}', (tester) async {
        await mountAndSend(tester, 'hello');
        client.answer(reply);
        await tester.pumpAndSettle();
        expect(text(tester), 'hello');
        expect(find.text(message), findsOneWidget);
        expect(sendEnabled(tester), isTrue);
      });
    }

    testWidgets('keeps the text and the pairing when the reader is away', (tester) async {
      await mountAndSend(tester, 'hello');
      client.unreachable();
      await tester.pumpAndSettle();
      expect(text(tester), 'hello');
      expect(find.text('Could not reach Kindle. Open a text field on it, on the same Wi-Fi as this phone.'), findsOneWidget);
      expect(ref.read(lokoProvider).readers, hasLength(1));
    });

    testWidgets('a reader that removed this phone is forgotten', (tester) async {
      await mountAndSend(tester, 'hello');
      client.answer({'ok': false, 'error': 'not_paired'});
      await tester.pumpAndSettle();
      expect(text(tester), 'hello');
      expect(find.text('Kindle no longer accepts this phone. Pair it again.'), findsOneWidget);
      expect(find.text('Pair a reader'), findsOneWidget);
    });

    testWidgets('cancel stops before the next piece', (tester) async {
      await mountAndSend(tester, '${'a' * maxChunkBytes}tail');
      await tester.tap(find.text('Cancel'));
      await tester.pump();
      client.answer({'ok': true, 'session': '1'});
      await tester.pumpAndSettle();
      expect(client.requests, hasLength(1));
      expect(text(tester), 'tail');
      expect(find.text('Canceled after part of the text was sent'), findsOneWidget);
    });
  });

  group('readers page', () {
    Future<void> openReaders(WidgetTester tester) async {
      await mount(tester, readers: [_kindle], selected: _kindle.fingerprint);
      await openMenu(tester);
      await tester.tap(find.text('Manage readers'));
      await tester.pumpAndSettle();
      expect(find.byType(LokoReadersPage), findsOneWidget);
      expect(find.text('Paired 28 Dec'), findsOneWidget);
      await tester.tap(find.byTooltip('Remove'));
      await tester.pumpAndSettle();
      expect(find.text('Remove Kindle?'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Remove'));
      await tester.pump();
      expect(client.requests.single.body, {'op': 'unpair'});
    }

    testWidgets('remove confirmed by the reader', (tester) async {
      await openReaders(tester);
      client.answer({'ok': true});
      await tester.pumpAndSettle();
      expect(find.text('Removed. Kindle no longer accepts this phone.'), findsOneWidget);
      expect(find.text('No readers paired'), findsOneWidget);
    });

    testWidgets('remove while the reader is away says it is only on this phone', (tester) async {
      await openReaders(tester);
      client.unreachable();
      await tester.pumpAndSettle();
      expect(
        find.text('Removed on this phone only: Kindle could not be reached. It still lists this phone until you remove it there.'),
        findsOneWidget,
      );
      expect(find.text('No readers paired'), findsOneWidget);
    });
  });

  group('buttons', () {
    testWidgets('Clear empties the box', (tester) async {
      await mount(tester);
      await type(tester, 'hello');
      await tester.tap(find.text('Clear'));
      await tester.pump();
      expect(text(tester), '');
    });

    testWidgets('Send needs both text and a paired reader', (tester) async {
      await mount(tester, readers: [_kindle], selected: _kindle.fingerprint);
      expect(sendEnabled(tester), isFalse, reason: 'no text');
      await type(tester, 'hello');
      expect(sendEnabled(tester), isTrue);
      await type(tester, '  \n ');
      expect(sendEnabled(tester), isFalse, reason: 'only spaces');
    });
  });
}
