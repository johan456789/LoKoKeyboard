import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:localsend_app/loko/loko_provider.dart';
import 'package:localsend_app/loko/reader_client.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Full-screen camera that looks for a reader's pairing code.
class LokoScanPage extends StatefulWidget {
  const LokoScanPage({super.key});

  @override
  State<LokoScanPage> createState() => _LokoScanPageState();
}

class _LokoScanPageState extends State<LokoScanPage> {
  final _controller = MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  bool _done = false;
  String? _lastBad;

  @override
  void dispose() {
    unawaited(_controller.dispose());
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_done) {
      return;
    }
    for (final code in capture.barcodes) {
      final raw = code.rawValue;
      if (raw == null) {
        continue;
      }
      final offer = PairingOffer.parse(raw);
      if (offer != null) {
        _done = true;
        unawaited(Navigator.of(context).pushReplacement(MaterialPageRoute<void>(builder: (_) => LokoMatchPage(offer: offer))));
        return;
      }
      if (raw != _lastBad) {
        _lastBad = raw;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Not a LoKoKeyboard pairing code')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        leading: const CloseButton(),
        title: const Text('Scan reader code'),
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
            errorBuilder: (context, error) => _CameraError(error: error),
          ),
          // No frame over the camera error.
          ValueListenableBuilder(
            valueListenable: _controller,
            builder: (context, state, _) => state.error != null ? const SizedBox.shrink() : IgnorePointer(child: CustomPaint(painter: _Viewfinder())),
          ),
          const Positioned(
            left: 32,
            right: 32,
            bottom: 70,
            child: SafeArea(
              child: Text(
                'On the reader, open Tools › LoKoKeyboard › Pair a phone',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white, fontSize: 16, height: 1.35),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CameraError extends StatelessWidget {
  final MobileScannerException error;

  const _CameraError({required this.error});

  @override
  Widget build(BuildContext context) {
    final denied = error.errorCode == MobileScannerErrorCode.permissionDenied;
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                denied ? 'Allow camera access to scan the code on the reader.' : 'The camera could not start.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 16),
              ),
              if (denied) ...[
                const SizedBox(height: 20),
                FilledButton(onPressed: () => unawaited(openAppSettings()), child: const Text('Open settings')),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Viewfinder extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final side = size.shortestSide * 0.62;
    final rect = Rect.fromCenter(center: size.center(Offset.zero), width: side, height: side);
    final outside = Path()
      ..addRect(Offset.zero & size)
      ..addRRect(RRect.fromRectAndRadius(rect, const Radius.circular(20)))
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(outside, Paint()..color = const Color(0x8C000000));
    final p = Paint()
      ..color = Colors.white
      ..strokeWidth = 4
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    canvas.drawRRect(RRect.fromRectAndRadius(rect, const Radius.circular(20)), p..color = Colors.white70);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// The phone's name as the reader will show it.
Future<String> lokoPhoneName() async {
  if (Platform.isAndroid) {
    final info = await DeviceInfoPlugin().androidInfo;
    if (info.model.trim().isNotEmpty) {
      return info.model.trim();
    }
  }
  return 'Phone';
}

/// Shows the matching number while the reader decides.
class LokoMatchPage extends StatefulWidget {
  final PairingOffer offer;

  /// Where the phone's name comes from. Replaced in tests.
  final Future<String> Function() phoneName;

  const LokoMatchPage({required this.offer, this.phoneName = lokoPhoneName, super.key});

  @override
  State<LokoMatchPage> createState() => _LokoMatchPageState();
}

enum _Stage { connecting, waiting, done }

class _LokoMatchPageState extends State<LokoMatchPage> with Refena {
  PairingSession? _session;
  _Stage _stage = _Stage.connecting;
  String? _message;

  @override
  void initState() {
    super.initState();
    ensureRef((ref) => unawaited(_start()));
  }

  @override
  void dispose() {
    _session?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    final name = widget.offer.readerName;
    try {
      final session = await ref.read(lokoClientProvider).pair(widget.offer, await widget.phoneName());
      if (!mounted) {
        session.cancel();
        return;
      }
      setState(() {
        _session = session;
        _stage = _Stage.waiting;
      });
      final result = await session.result;
      if (!mounted || result.outcome == PairingOutcome.canceled) {
        return;
      }
      if (result.outcome == PairingOutcome.paired) {
        await ref.notifier(lokoProvider).addPaired(widget.offer, result);
        if (mounted) {
          final messenger = ScaffoldMessenger.of(context);
          Navigator.of(context).pop();
          messenger.showSnackBar(SnackBar(content: Text('Paired with ${result.readerName ?? name}')));
        }
        return;
      }
      _end(switch (result.outcome) {
        PairingOutcome.denied => 'Pairing was not allowed on $name.',
        PairingOutcome.expired => 'This code has expired. Make a new one on the reader.',
        _ => 'Pairing did not finish. Try again.',
      });
    } on ReaderPinMismatch {
      _end('Something else answered at the address in the code. Make a new code on the reader and try again.');
    } on Object {
      _end('Could not reach $name. Check that the phone and the reader are on the same Wi-Fi.');
    }
  }

  void _end(String message) {
    if (mounted) {
      setState(() {
        _stage = _Stage.done;
        _message = message;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = widget.offer.readerName;
    final code = _session?.code;
    return Scaffold(
      appBar: AppBar(leading: const CloseButton(), title: const Text('Pair a reader')),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(28, 32, 28, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Icon(Icons.chrome_reader_mode_outlined, size: 56, color: theme.colorScheme.primary),
              const SizedBox(height: 12),
              Text(name, textAlign: TextAlign.center, style: theme.textTheme.titleLarge),
              const SizedBox(height: 48),
              if (_stage == _Stage.connecting)
                const Center(child: CircularProgressIndicator())
              else if (_stage == _Stage.waiting && code != null) ...[
                Text('Tap Allow on $name if it shows this number', textAlign: TextAlign.center, style: theme.textTheme.bodyLarge),
                const SizedBox(height: 20),
                Text(
                  '${code.substring(0, 3)} ${code.substring(3)}',
                  key: const ValueKey('loko-pairing-code'),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.displayMedium?.copyWith(fontWeight: FontWeight.w500, letterSpacing: 2),
                ),
                const SizedBox(height: 36),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                    const SizedBox(width: 12),
                    Text('Waiting for $name…', style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                  ],
                ),
              ] else
                Text(_message ?? '', textAlign: TextAlign.center, style: theme.textTheme.bodyLarge),
              const Spacer(),
              if (_stage == _Stage.waiting)
                Text(
                  "Number doesn't match? Tap Deny on $name.",
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              const SizedBox(height: 12),
              Center(
                child: OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(_stage == _Stage.done ? 'Close' : 'Cancel'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
