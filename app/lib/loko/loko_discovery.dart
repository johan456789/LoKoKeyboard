import 'dart:io';

import 'package:localsend_app/provider/local_ip_provider.dart';
import 'package:localsend_app/provider/network/nearby_devices_provider.dart';
import 'package:localsend_app/provider/network/scan_facade.dart';
import 'package:localsend_isolates/model/device.dart';
import 'package:refena_flutter/refena_flutter.dart';

/// Every device found since the app started. Upstream never removes one.
final lokoNearbyProvider = ViewProvider<List<Device>>((ref) {
  return ref.watch(nearbyDevicesProvider).allDevices.values.where((d) => d.ip != null).toList();
});

/// Whether a subnet scan is running.
final lokoScanningProvider = ViewProvider<bool>((ref) {
  return ref.watch(nearbyDevicesProvider).runningIps.isNotEmpty;
});

final lokoDiscoveryProvider = Provider<LokoDiscovery>((ref) => LokoDiscovery(ref));

class LokoDiscovery {
  final Ref _ref;

  LokoDiscovery(this._ref);

  /// Asks every device to answer. Cheap enough to repeat.
  void announce() {
    _ref.redux(nearbyDevicesProvider).dispatch(StartMulticastScan());
  }

  /// Announces and also asks every address on the local subnets,
  /// for networks that do not carry multicast.
  Future<void> rescan() async {
    final subnets = _ref.read(localIpProvider).localIps.take(StartSmartScan.maxInterfaces).toList();
    await _ref.global.dispatchAsync(StartLegacySubnetScan(subnets: subnets));
  }

  /// Whether something still listens at the address of [device].
  /// Who it is gets verified when sending.
  Future<bool> isReachable(Device device) async {
    try {
      final socket = await Socket.connect(device.ip!, device.port, timeout: const Duration(seconds: 2));
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }
}
