import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/loko/loko_discovery.dart';
import 'package:localsend_app/loko/loko_init.dart';
import 'package:localsend_app/loko/loko_page.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/model/state/send/send_session_state.dart';
import 'package:localsend_app/provider/network/send_provider.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:localsend_isolates/model/session_status.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

Device _device(String fingerprint, String alias, {String ip = '192.168.0.2'}) => Device(
  signalingId: null,
  ip: ip,
  version: '2.1',
  port: 53317,
  https: true,
  fingerprint: fingerprint,
  alias: alias,
  deviceModel: null,
  deviceType: DeviceType.mobile,
  download: false,
  channels: const [],
);

final _kindle = _device('kindle-print', 'Kindle');
final _desktop = _device('desktop-print', 'Desktop');

final _nearby = StateProvider<List<Device>>((ref) => []);

class _Discovery implements LokoDiscovery {
  final unreachable = <String>{};
  int announcements = 0;
  int rescans = 0;
  void Function()? onRescan;

  @override
  void announce() => announcements++;

  @override
  Future<void> rescan() async {
    rescans++;
    onRescan?.call();
  }

  @override
  Future<bool> isReachable(Device device) async => !unreachable.contains(device.fingerprint);
}

/// Sessions stay open until the test decides how they end.
class _Sender extends SendNotifier {
  final sent = <({Device target, String text})>[];
  final canceled = <String>[];
  Completer<void>? _pending;

  String get _id => 'session-${sent.length}';

  @override
  Future<void> startSession({required Device target, required List<CrossFile> files, required bool background}) {
    expect(background, isTrue);
    sent.add((target: target, text: utf8.decode(files.single.bytes!)));
    state = {
      ...state,
      _id: SendSessionState(
        sessionId: _id,
        remoteSessionId: null,
        background: background,
        status: SessionStatus.waiting,
        target: target,
        files: const {},
        hashedFileCount: 0,
        startTime: null,
        endTime: null,
        sendingTasks: const [],
        errorMessage: null,
      ),
    };
    _pending = Completer<void>();
    return _pending!.future;
  }

  void succeed() {
    state = {...state}..remove(_id);
    _pending!.complete();
  }

  void fail(SessionStatus status) {
    state = {...state, _id: state[_id]!.copyWith(status: status)};
    _pending!.complete();
  }

  @override
  void cancelSession(String sessionId) {
    canceled.add(sessionId);
    state = {...state}..remove(sessionId);
  }
}

void main() {
  late RefenaContainer ref;
  late _Sender sender;
  late _Discovery discovery;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    discovery = _Discovery();
  });

  Future<void> mount(WidgetTester tester, {List<Device> nearby = const []}) async {
    sender = _Sender();
    ref = RefenaContainer(
      overrides: [
        sendProvider.overrideWithNotifier((ref) => sender),
        lokoNearbyProvider.overrideWithBuilder((ref) => ref.watch(_nearby)),
        lokoScanningProvider.overrideWithBuilder((ref) => false),
        lokoDiscoveryProvider.overrideWithValue(discovery),
      ],
    );
    ref.notifier(_nearby).setState((_) => nearby);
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

  Future<void> choose(WidgetTester tester, String alias) async {
    await tester.tap(find.byIcon(Icons.arrow_drop_down));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(MenuItemButton, alias));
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

  group('first scan', () {
    Future<void> firstScan() => lokoFirstScan(ref, attempts: 4, pause: Duration.zero);

    testWidgets('scans again until something is found, as early scans can be skipped', (tester) async {
      await mount(tester);
      discovery.onRescan = () {
        if (discovery.rescans == 3) {
          ref.notifier(_nearby).setState((_) => [_kindle]);
        }
      };

      await tester.runAsync(firstScan);

      expect(discovery.rescans, 3);
    });

    testWidgets('scans once even when a device has already answered', (tester) async {
      await mount(tester, nearby: [_desktop]);

      await tester.runAsync(firstScan);

      expect(discovery.rescans, 1);
    });

    testWidgets('gives up after a few scans', (tester) async {
      await mount(tester);

      await tester.runAsync(firstScan);

      expect(discovery.rescans, 4);
    });

    testWidgets('keeps looking for the chosen device when only others are found', (tester) async {
      await mount(tester, nearby: [_kindle]);
      await choose(tester, 'Kindle');
      ref.notifier(_nearby).setState((_) => [_desktop]);
      await tester.pump();

      await tester.runAsync(firstScan);

      expect(discovery.rescans, 4);
    });
  });

  group('device drop-down', () {
    testWidgets('lists devices as they come and go, and rescans', (tester) async {
      await mount(tester);
      ref.notifier(_nearby).setState((_) => [_kindle, _desktop]);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_drop_down));
      await tester.pumpAndSettle();
      expect(find.text('Kindle'), findsOneWidget);
      expect(find.text('Desktop'), findsOneWidget);

      discovery.unreachable.add(_desktop.fingerprint);
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('Desktop'), findsNothing);

      discovery.unreachable.clear();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(find.text('Desktop'), findsOneWidget);

      await tester.tap(find.text('Rescan'));
      await tester.pumpAndSettle();
      expect(discovery.rescans, 1);
    });

    testWidgets('remembers the device by fingerprint across restarts', (tester) async {
      await mount(tester, nearby: [_kindle]);
      await choose(tester, 'Kindle');

      // The app restarts and the device has another address.
      await mount(
        tester,
        nearby: [
          _desktop,
          _device(_kindle.fingerprint, 'Kindle', ip: '192.168.0.9'),
        ],
      );
      await type(tester, 'hello');
      await tapSend(tester);

      expect(sender.sent.single.target.ip, '192.168.0.9');
    });

    testWidgets('keeps an absent device chosen and picks it up when it appears', (tester) async {
      await mount(tester, nearby: [_kindle]);
      await choose(tester, 'Kindle');
      await mount(tester, nearby: [_desktop]);
      await type(tester, 'hello');

      expect(find.text('Kindle (not found)'), findsOneWidget);
      expect(sendEnabled(tester), isFalse);
      await tester.pump(const Duration(seconds: 3));
      expect(discovery.announcements, greaterThan(0));

      ref.notifier(_nearby).setState((_) => [_desktop, _kindle]);
      await tester.pumpAndSettle();

      expect(find.text('Kindle'), findsOneWidget);
      expect(sendEnabled(tester), isTrue);
    });
  });

  group('send', () {
    Future<void> mountAndSend(WidgetTester tester, String message) async {
      await mount(tester, nearby: [_kindle]);
      await choose(tester, 'Kindle');
      await type(tester, message);
      await tapSend(tester);
    }

    testWidgets('clears the box only after success', (tester) async {
      await mountAndSend(tester, 'hello');
      expect(sender.sent.single.text, 'hello');
      expect(text(tester), 'hello');

      sender.succeed();
      await tester.pumpAndSettle();

      expect(text(tester), '');
      expect(find.byType(LokoPage), findsOneWidget);
    });

    testWidgets('blocks a second send while one is in flight', (tester) async {
      await mountAndSend(tester, 'hello');

      expect(find.text('Send'), findsNothing);
      expect(sender.sent, hasLength(1));
    });

    testWidgets('keeps what was typed while sending', (tester) async {
      await mountAndSend(tester, 'hello');
      await type(tester, 'hello world');

      sender.succeed();
      await tester.pumpAndSettle();

      expect(text(tester), ' world');
    });

    testWidgets('keeps everything when the sent text was edited while sending', (tester) async {
      await mountAndSend(tester, 'hello');
      await type(tester, 'Hello there');

      sender.succeed();
      await tester.pumpAndSettle();

      expect(text(tester), 'Hello there');
    });

    for (final (status, message) in [
      (SessionStatus.declined, 'Kindle declined the text'),
      (SessionStatus.recipientBusy, 'Kindle is busy'),
      (SessionStatus.finishedWithErrors, 'Could not send to Kindle'),
      (SessionStatus.canceledBySender, 'Not sent'),
    ]) {
      testWidgets('keeps the text, shows an error and closes the session when ${status.name}', (tester) async {
        await mountAndSend(tester, 'hello');

        sender.fail(status);
        await tester.pumpAndSettle();

        expect(text(tester), 'hello');
        expect(find.text(message), findsOneWidget);
        expect(sender.canceled, ['session-1']);
        expect(sendEnabled(tester), isTrue);
      });
    }

    testWidgets('can be canceled, and a late answer changes nothing', (tester) async {
      await mountAndSend(tester, 'hello');

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      expect(sender.canceled, ['session-1']);
      expect(text(tester), 'hello');
      expect(find.text('Canceled'), findsOneWidget);

      sender._pending!.complete();
      await tester.pumpAndSettle();
      expect(text(tester), 'hello');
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

    testWidgets('Send needs both text and an available device', (tester) async {
      await mount(tester, nearby: [_kindle]);
      await type(tester, 'hello');
      expect(sendEnabled(tester), isFalse, reason: 'no device chosen');

      await choose(tester, 'Kindle');
      expect(sendEnabled(tester), isTrue);

      await type(tester, '  \n ');
      expect(sendEnabled(tester), isFalse, reason: 'no text');
    });
  });
}
