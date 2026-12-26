import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/loko/loko_config.dart';
import 'package:localsend_app/loko/loko_discovery.dart';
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
    await ref.read(lokoDiscoveryProvider).rescan();
  } catch (e) {
    _logger.warning('Starting discovery failed', e);
  }
}
