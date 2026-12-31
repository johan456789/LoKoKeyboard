import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/loko/loko_config.dart';
import 'package:localsend_app/loko/loko_discovery.dart';
import 'package:localsend_app/loko/legacy_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/server/server_provider.dart';
import 'package:localsend_app/provider/settings_provider.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/util/ui/snackbar.dart';
import 'package:localsend_app/widget/dialogs/local_network_dialog.dart';
import 'package:logging/logging.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

final _logger = Logger('LoKoInit');

/// The parts of upstream `postInit` that sending needs. Share intents, startup
/// arguments and the what's new page are left out, as they open LocalSend screens.
Future<void> lokoInit(BuildContext context, Ref ref) async {
  await updateSystemOverlayStyle(context);

  if (checkPlatform([TargetPlatform.android])) {
    // Android 17+ blocks discovery and LAN connections until this permission is granted.
    if (!await requestLocalNetworkPermissionAndroid() && context.mounted) {
      await context.pushBottomSheet(() => const LocalNetworkDialog());
    }
  }

  await ref.notifier(settingsProvider).setDiscoveryTimeout(lokoDiscoveryTimeoutMs);

  try {
    // The server answers discovery, so devices can tell us that they exist.
    final settings = ref.read(settingsProvider);
    await ref.notifier(serverProvider).startServer(alias: settings.alias, port: lokoHttpPort, https: settings.https);
  } catch (e) {
    if (context.mounted) {
      context.showSnackBar(e.toString());
    }
  }

  try {
    unawaited(ref.redux(nearbyDevicesProvider).dispatchAsync(StartDiscoveryListener()));
    // The listener has to run before a scan can use it.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await lokoFirstScan(ref);
  } catch (e) {
    _logger.warning('Starting discovery failed', e);
  }
}

/// Discovery starts in the background without saying when it is ready, and a
/// scan asked for before that does nothing. So scan a few times, one after the
/// other, until the chosen device (or any device, if none is chosen) is found.
/// The first scan always runs, so that early answers do not leave out devices
/// that only a scan can find.
Future<void> lokoFirstScan(Ref ref, {int attempts = 5, Duration pause = const Duration(seconds: 2)}) async {
  for (var i = 0; i < attempts; i++) {
    if (i > 0) {
      await Future<void>.delayed(pause);
    }
    final state = ref.read(lokoProvider);
    final nearby = ref.read(lokoNearbyProvider);
    final found = state.fingerprint == null ? nearby.isNotEmpty : state.target(nearby) != null;
    if (found && i > 0) {
      return;
    }
    // The user may have asked for a scan in the meantime.
    if (!ref.read(lokoScanningProvider)) {
      await ref.read(lokoDiscoveryProvider).rescan();
    }
  }
}
