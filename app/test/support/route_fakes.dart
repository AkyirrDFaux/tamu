/// Transport fakes for the Update page's route detection.
///
/// The page's detection asks three transports what they reach; these build a [RouteDetector] whose
/// answers a test states, so a page can be driven on a bench that has no port and no radio. The
/// detail sentences are the live prober's own shapes (`lib/core/route_detection.dart`), so a test
/// asserting on the page reads what the app would actually print.
library;

import 'package:tamuapp/core/bootloader_client.dart';
import 'package:tamuapp/core/route_detection.dart';

export 'package:tamuapp/core/route_detection.dart';

/// A detector whose transports answer as given; a route left out is a transport with nothing on
/// it, answering with the reason the live prober would give on a quiet host.
RouteDetector fakeRouteDetector({
  RouteProbe? usb,
  RouteProbe? ble,
  RouteProbe? rsbus,
}) {
  final probes = <UpdateRoute, RouteProbe>{
    UpdateRoute.usb:
        usb ??
        RouteProbe.absent(UpdateRoute.usb, 'no serial port on this host'),
    UpdateRoute.ble:
        ble ??
        RouteProbe.absent(UpdateRoute.ble, 'no bonded device connected'),
    UpdateRoute.rsbus:
        rsbus ??
        RouteProbe.absent(
          UpdateRoute.rsbus,
          'the core is unreachable (no link)',
        ),
  };
  return RouteDetector(prober: (route, _) async => probes[route]!);
}

/// A transport that answered identify as [type], with the sentence the live probe writes for it.
RouteProbe answers(
  UpdateRoute route,
  DeviceType type, {
  String? detail,
  Future<BootloaderTransport?> Function()? openTransport,
}) => RouteProbe.reached(
  route,
  detail: detail ?? _defaultDetail(route, type),
  devices: {type},
  openTransport: openTransport,
);

/// The detail sentence a fake transport reports for [type] over [route] - the shape the live
/// prober writes, so a test asserting on the page reads what the app would print.
String _defaultDetail(UpdateRoute route, DeviceType type) => switch (route) {
  UpdateRoute.usb => 'USB: /dev/ttyACM0 answered identify as ${type.label}',
  UpdateRoute.ble =>
    'BLE: 11:22:33:44:55:66 answered identify as ${type.label}',
  UpdateRoute.rsbus => 'RSBus via core: 4 node(s), ${type.label}',
};
