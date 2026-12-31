import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localsend_app/loko/loko_discovery.dart';
import 'package:localsend_app/loko/loko_init.dart';
import 'package:localsend_app/loko/legacy_provider.dart';
import 'package:localsend_app/util/device_type_ext.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:refena_flutter/refena_flutter.dart';

const _presenceInterval = Duration(seconds: 3);

/// The only screen of LoKoKeyboard: choose a device, type, send.
class LokoPage extends StatefulWidget {
  /// Starts the server and discovery. Replaced in tests.
  final Future<void> Function(BuildContext context, Ref ref) onStart;

  const LokoPage({this.onStart = lokoInit, super.key});

  @override
  State<LokoPage> createState() => _LokoPageState();
}

class _LokoPageState extends State<LokoPage> with Refena, WidgetsBindingObserver {
  final _text = TextEditingController();
  final _focus = FocusNode();
  Timer? _presenceTimer;
  Timer? _keyboardTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startPresenceTimer();
    ensureRef((ref) async {
      _showKeyboard();
      await ref.notifier(lokoProvider).restoreDevice();
      if (mounted) {
        await widget.onStart(context, ref);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startPresenceTimer();
      _showKeyboard();
    } else if (state == AppLifecycleState.paused) {
      _presenceTimer?.cancel();
    }
  }

  void _startPresenceTimer() {
    _presenceTimer?.cancel();
    _presenceTimer = Timer.periodic(_presenceInterval, (_) => unawaited(ref.notifier(lokoProvider).checkPresence()));
  }

  /// Autofocus alone does not open the keyboard when the app starts or returns:
  /// Android drops the request until the window is ready, so ask until it shows.
  void _showKeyboard([int attempts = 10]) {
    _keyboardTimer?.cancel();
    _keyboardTimer = Timer(const Duration(milliseconds: 300), () {
      // A dialog on top, such as the PIN prompt, keeps the focus.
      final covered = !(ModalRoute.of(context)?.isCurrent ?? true);
      if (covered || View.of(context).viewInsets.bottom > 0 || attempts == 0) {
        return;
      }
      _focus.requestFocus();
      unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.show'));
      _showKeyboard(attempts - 1);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _presenceTimer?.cancel();
    _keyboardTimer?.cancel();
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _sendText(Device target) async {
    final sent = _text.text;
    if (!await ref.notifier(lokoProvider).send(target, sent) || !mounted) {
      return;
    }

    // Only remove what was sent: the receiver appends, and newer typing must survive.
    final current = _text.value;
    if (current.text == sent) {
      _text.clear();
    } else if (current.text.startsWith(sent)) {
      _text.value = TextEditingValue(
        text: current.text.substring(sent.length),
        selection: TextSelection.collapsed(offset: (current.selection.extentOffset - sent.length).clamp(0, current.text.length - sent.length)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch(lokoProvider);
    final nearby = context.watch(lokoNearbyProvider);
    final theme = Theme.of(context);
    final target = state.target(nearby);

    return Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _DeviceMenu(state: state, nearby: nearby),
              ),
            ),
            Expanded(
              child: TextField(
                controller: _text,
                focusNode: _focus,
                autofocus: true,
                expands: true,
                maxLines: null,
                keyboardType: TextInputType.multiline,
                textCapitalization: TextCapitalization.sentences,
                textAlignVertical: TextAlignVertical.top,
                style: theme.textTheme.bodyLarge?.copyWith(fontSize: 18),
                onChanged: (_) => ref.notifier(lokoProvider).dismissError(),
                decoration: const InputDecoration(
                  hintText: 'Type here',
                  filled: false,
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  contentPadding: EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                ),
              ),
            ),
            if (state.error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Text(state.error!, style: TextStyle(color: theme.colorScheme.error)),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 16, 8),
              child: ValueListenableBuilder(
                valueListenable: _text,
                builder: (context, value, _) => Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    TextButton(
                      onPressed: value.text.isEmpty
                          ? null
                          : () {
                              _text.clear();
                              ref.notifier(lokoProvider).dismissError();
                              _focus.requestFocus();
                            },
                      child: const Text('Clear'),
                    ),
                    if (state.sending)
                      FilledButton.tonalIcon(
                        onPressed: () => ref.notifier(lokoProvider).cancel(),
                        icon: const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                        label: const Text('Cancel'),
                      )
                    else
                      FilledButton.icon(
                        onPressed: target == null || value.text.trim().isEmpty ? null : () => unawaited(_sendText(target)),
                        icon: const Icon(Icons.send),
                        label: const Text('Send'),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DeviceMenu extends StatelessWidget {
  final LokoState state;
  final List<Device> nearby;

  const _DeviceMenu({required this.state, required this.nearby});

  @override
  Widget build(BuildContext context) {
    final target = state.target(nearby);
    final scanning = context.watch(lokoScanningProvider);
    final label = switch ((target, state.fingerprint)) {
      (final Device device, _) => device.alias,
      (null, null) => 'Choose a device',
      _ => '${state.alias} (not found)',
    };

    return MenuAnchor(
      menuChildren: [
        for (final device in state.available(nearby))
          MenuItemButton(
            leadingIcon: Icon(device.deviceType.icon),
            trailingIcon: device.fingerprint == state.fingerprint ? const Icon(Icons.check) : null,
            onPressed: () => unawaited(context.ref.notifier(lokoProvider).selectDevice(device)),
            child: Text(device.alias),
          ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.refresh),
          onPressed: scanning ? null : () => unawaited(context.ref.read(lokoDiscoveryProvider).rescan()),
          child: Text(scanning ? 'Scanning…' : 'Rescan'),
        ),
      ],
      builder: (context, menu, _) => TextButton.icon(
        style: TextButton.styleFrom(
          foregroundColor: target == null ? Theme.of(context).colorScheme.outline : Theme.of(context).colorScheme.onSurface,
          textStyle: Theme.of(context).textTheme.titleMedium,
        ),
        onPressed: () => menu.isOpen ? menu.close() : menu.open(),
        icon: const Icon(Icons.arrow_drop_down),
        iconAlignment: IconAlignment.end,
        label: Text(label, overflow: TextOverflow.ellipsis),
      ),
    );
  }
}
