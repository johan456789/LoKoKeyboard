import 'package:flutter/material.dart';
import 'package:localsend_app/config/theme.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart';
import 'package:localsend_app/util/native/platform_check.dart';
import 'package:localsend_app/widget/dialogs/local_network_dialog.dart';
import 'package:refena_flutter/refena_flutter.dart';
import 'package:routerino/routerino.dart';

/// The parts of upstream `postInit` that sending needs. The phone connects to
/// paired readers itself, so the LocalSend server and discovery do not run.
Future<void> lokoInit(BuildContext context, Ref ref) async {
  await updateSystemOverlayStyle(context);

  if (checkPlatform([TargetPlatform.android])) {
    // Android 17+ blocks LAN connections until this permission is granted.
    if (!await requestLocalNetworkPermissionAndroid() && context.mounted) {
      await context.pushBottomSheet(() => const LocalNetworkDialog());
    }
  }
}
