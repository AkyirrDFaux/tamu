/// The Update page's route detection: which transport a package's target can go over, and the
/// sentence that says how that was decided.
///
/// Three transports exist and they are NOT interchangeable, because a package's manifest names a
/// target and only some transports can carry it:
///
///  * [UpdateRoute.usb] - the core over its CDC port, writing the core (`Tamu_v2_0A`) directly.
///  * [UpdateRoute.ble] - a bonded device's bootloader GATT service; it can carry the core, and a
///    node only when that node is the one answering over Bluetooth.
///  * [UpdateRoute.rsbus] - the core as a relay to the nodes on its bus; this is the only route
///    for `DAS_v0_1`.
///
/// Detection is therefore two steps, in this order:
///
/// 1. **Enumerate** - ask every transport what it reaches ([RouteProbe]): a serial port and an
///    identify answer over it, a bonded device answering on the bootloader service, the nodes the
///    core names over its bus.
/// 2. **Pick** - the first transport in [UpdateRoute.values] order (USB, then BLE, then RSBus)
///    that reports a device class the chosen package's target is built for. A transport that
///    cannot carry the target is not a candidate however available it is, so a DAS package on a
///    rig with nothing but a USB core is refused by name instead of being written somewhere else.
///
/// One round is a finite list of bounded questions and leaves nothing open: every channel the
/// live prober opens is closed again before it reports, so a page that opens, picks a package and
/// refreshes three times never holds a port between rounds.
library;

import 'package:flutter_libserialport/flutter_libserialport.dart'
    show SerialPort;

import 'ble_bootloader_transport.dart';
import 'bootloader_client.dart';
import 'connection.dart';
import 'device_db.dart';
import 'firmware_package.dart';
import 'transport.dart';
import 'types.dart';

export 'types.dart' show DeviceType;

/// The three transports the Update page can write over, in the order it prefers them.
enum UpdateRoute {
  /// The core's own bootloader, straight down its USB CDC port.
  usb('USB'),

  /// A bonded device's bootloader service, over Bluetooth.
  ble('BLE'),

  /// The core as a relay onto the nodes on its RS485 bus.
  rsbus('RSBus');

  const UpdateRoute(this.label);

  /// The transport's name in the page's sentences and its override menu.
  final String label;
}

/// The device class a bootloader's identify answer names, or null for a name this app does not
/// know.
///
/// An identify answer's name IS the device class: `MakeIdentify(OTA_APP_SIZE, SECTOR_SIZE,
/// "Tamu v2.0A")` in `firmware/src/Bootloader/CoreBootloader.cpp` and `MakeIdentify(APP_LIMIT -
/// APP_BASE, PAGE_SIZE, "DAS v0.1")` in `firmware/src/Devices/DAS_v0.1/Bootloader.cpp` - the same
/// two words [DeviceType.label] already spells for the register page.
DeviceType? deviceTypeOfIdentify(String name) {
  final wanted = name.trim().toLowerCase();
  for (final type in DeviceType.values) {
    if (type != DeviceType.unknown && type.label.toLowerCase() == wanted) {
      return type;
    }
  }
  return null;
}

/// The package target a device class is built for, or null for a class no packaged target covers.
///
/// The Valu has a bootloader of its own (`Devices/Valu_v2.0/Bootloader.cpp`) but
/// `pack_firmware.py: TARGETS` packs no image for it, so there is nothing to write to one.
String? targetOfDeviceType(DeviceType type) => switch (type) {
  DeviceType.tamuV20A => coreTarget,
  DeviceType.dualAnalogSensor => nodeTarget,
  DeviceType.valuV20 => null,
  DeviceType.unknown => null,
};

/// Whether [route] can carry a package built for [target] at all - the structural half of the
/// candidate test, independent of what happens to be plugged in.
bool routeCarriesTarget(UpdateRoute route, String target) => switch (route) {
  UpdateRoute.usb => target == coreTarget,
  UpdateRoute.ble => target == coreTarget || target == nodeTarget,
  UpdateRoute.rsbus => target == nodeTarget,
};

/// One transport, after detection asked it: what answered, or which detection failed.
class RouteProbe {
  const RouteProbe({
    required this.route,
    required this.reachable,
    required this.detail,
    this.devices = const {},
    this.openTransport,
  });

  /// A transport that answered nothing; [why] completes the sentence `USB: ...`.
  factory RouteProbe.absent(UpdateRoute route, String why) => RouteProbe(
    route: route,
    reachable: false,
    detail: '${route.label}: $why',
  );

  /// A transport that answered as [devices]; [detail] is the whole sentence the page shows.
  factory RouteProbe.reached(
    UpdateRoute route, {
    required String detail,
    required Set<DeviceType> devices,
    Future<BootloaderTransport?> Function()? openTransport,
  }) => RouteProbe(
    route: route,
    reachable: true,
    detail: detail,
    devices: devices,
    openTransport: openTransport,
  );

  final UpdateRoute route;

  /// True when something answered over this transport at all.
  final bool reachable;

  /// The sentence the page shows for this transport: `USB: /dev/ttyACM0 answered identify as
  /// Tamu v2.0A`, or the failure it hit: `USB: no serial port on this host`.
  final String detail;

  /// The device classes that answered over this transport.
  final Set<DeviceType> devices;

  /// Builds the bootloader channel a flash over this transport writes through, connecting it when
  /// the transport needs that (BLE). Null on a probe that only reports, which is what a test's
  /// fake is.
  final Future<BootloaderTransport?> Function()? openTransport;

  /// The package targets [devices] cover.
  Set<String> get targets {
    final out = <String>{};
    for (final type in devices) {
      final target = targetOfDeviceType(type);
      if (target != null) out.add(target);
    }
    return out;
  }

  /// Whether this transport reached a device the [target] is built for.
  bool carriesTarget(String target) =>
      reachable &&
      routeCarriesTarget(route, target) &&
      targets.contains(target);
}

/// What one detection round decided, and every transport's answer as it stood.
class RouteDetection {
  const RouteDetection({
    required this.target,
    required this.probes,
    this.route,
    this.error,
  });

  /// A round that could not run at all (a probe threw): named as its own failure rather than
  /// reported as "nothing is plugged in".
  factory RouteDetection.failed(String target, String error) =>
      RouteDetection(target: target, probes: const [], error: error);

  /// The target this round looked for - the chosen package's manifest target.
  final String target;

  /// Every transport's answer, in [UpdateRoute.values] order.
  final List<RouteProbe> probes;

  /// The transport the page writes over, or null when none can carry [target].
  final UpdateRoute? route;

  /// Why the round could not run, when it could not.
  final String? error;

  /// The probe of the transport the page is on, when one was chosen.
  RouteProbe? get chosen => probe(route);

  /// [route]'s answer from this round, or null when it was not asked.
  RouteProbe? probe(UpdateRoute? route) {
    if (route == null) return null;
    for (final p in probes) {
      if (p.route == route) return p;
    }
    return null;
  }

  /// The route's sentence, and how it was decided.
  ///
  /// Three shapes, because a person reads them differently: a single candidate says what answered
  /// and that it was the only one; several say which one won and why it went first; and none names
  /// EVERY transport's failure, because "no route" alone does not say what to plug in or fix.
  String get reason {
    final failure = error;
    if (failure != null) return 'Route detection failed for $target: $failure';
    final choice = chosen;
    if (choice == null) {
      return 'No route can carry $target: '
          '${probes.map(_failureClause).join(' · ')}';
    }
    final also = [
      for (final p in probes)
        if (p.route != choice.route && p.carriesTarget(target)) p.route.label,
    ];
    if (also.isEmpty) {
      // Nothing else can carry it, but a transport that answered as another device class is
      // worth naming: "USB found the core and still did not win" is the question a person asks.
      final rejected = [
        for (final p in probes)
          if (p.reachable && p.route != choice.route)
            '${p.route.label} cannot carry $target',
      ];
      final tail = rejected.isEmpty ? '' : ' (${rejected.join(', ')})';
      return '${choice.detail}; the only transport that can carry $target$tail';
    }
    return '${choice.detail}; chosen over ${also.join(', ')} '
        '(USB, then BLE, then RSBus: direct and fastest first)';
  }

  String _failureClause(RouteProbe probe) =>
      probe.reachable ? '${probe.detail} (cannot carry $target)' : probe.detail;
}

/// Asks one transport what it reaches. Returns a probe - never throws - so one dead transport
/// cannot hide the other two.
typedef RouteProber =
    Future<RouteProbe> Function(UpdateRoute route, String target);

/// Runs one detection round for [target]: ask every transport, then take the first that can carry
/// it, in [UpdateRoute.values] order.
///
/// Every transport is asked even after a candidate is found, because the sentence has to say
/// which other routes could have carried the target - "USB won" only means something when
/// something else was available.
Future<RouteDetection> detectUpdateRoute({
  required String target,
  required RouteProber prober,
}) async {
  final probes = <RouteProbe>[];
  for (final route in UpdateRoute.values) {
    probes.add(await prober(route, target));
  }
  UpdateRoute? chosen;
  for (final probe in probes) {
    if (probe.carriesTarget(target)) {
      chosen = probe.route;
      break;
    }
  }
  return RouteDetection(target: target, probes: probes, route: chosen);
}

/// Detection as the page holds it: the transports' probers fixed once, one round per call.
///
/// The app's default is a bare [RouteDetector] (the live prober over real ports and the live
/// link); a test passes its own probers so a page can be driven on a bench that has no port and no
/// radio.
class RouteDetector {
  RouteDetector({RouteProber? prober}) : _prober = prober ?? LiveRouteProber().probe;

  final RouteProber _prober;

  Future<RouteDetection> detect(String target) =>
      detectUpdateRoute(target: target, prober: _prober);
}

/// The app's own detection: the host's serial ports, the live link and its transport type, and
/// the roster the core names.
///
/// It adds no way of finding a device: the USB answer comes from the port the app's link already
/// holds, the BLE answer from the address that link is on, and the RSBus answer from the device
/// database's roster. Detection therefore cannot disturb a session (it opens no second handle on
/// a port the app is using) and cannot find a device the app itself cannot reach.
class LiveRouteProber {
  LiveRouteProber({
    ConnectionManager? link,
    DeviceDatabase? db,
    List<String>? Function()? serialPorts,
    this.identifyTimeout = const Duration(seconds: 2),
    this.bleIdentifyTimeout = const Duration(seconds: 5),
  }) : _link = link ?? ConnectionManager.instance,
       _db = db ?? DeviceDatabase.instance,
       _ports = serialPorts ?? _hostSerialPorts;

  final ConnectionManager _link;
  final DeviceDatabase _db;
  final List<String>? Function() _ports;

  /// Window for one identify answer over USB: the core answers a raw frame at once, and a device
  /// that does not answer at all is simply not in bootloader mode.
  final Duration identifyTimeout;

  /// Window for one identify answer over BLE: a connect and a service discovery come first.
  final Duration bleIdentifyTimeout;

  /// The host's serial port names, or null when the host cannot list them.
  ///
  /// `SerialPort.availablePorts` enumerates - it opens nothing - so this is the one question
  /// detection asks that no session can be disturbed by.
  static List<String>? _hostSerialPorts() {
    try {
      return SerialPort.availablePorts.toList();
    } catch (_) {
      return null;
    }
  }

  Future<RouteProbe> probe(UpdateRoute route, String target) async {
    switch (route) {
      case UpdateRoute.usb:
        return _probeUsb();
      case UpdateRoute.ble:
        return _probeBle();
      case UpdateRoute.rsbus:
        return _probeRsBus();
    }
  }

  /// The core's own bootloader, reached over the port the app's USB link already holds.
  Future<RouteProbe> _probeUsb() async {
    final ports = _ports();
    if (ports == null) {
      return RouteProbe.absent(
        UpdateRoute.usb,
        'the host cannot list its serial ports (libserialport is unavailable)',
      );
    }
    final transport = _link.isConnected ? _link.transport : null;
    if (transport is! UsbTransport) {
      if (ports.isEmpty) {
        return RouteProbe.absent(UpdateRoute.usb, 'no serial port on this host');
      }
      return RouteProbe.absent(
        UpdateRoute.usb,
        '${ports.join(', ')} present, the core is unreachable (no USB link - '
        'connect on the Connection page)',
      );
    }
    BootloaderIdentity? identity;
    try {
      identity = await DirectUsbTransport(transport).identify(identifyTimeout);
    } catch (_) {
      return RouteProbe.absent(
        UpdateRoute.usb,
        '${transport.portName} did not answer identify (not in bootloader mode?)',
      );
    }
    if (identity == null) {
      return RouteProbe.absent(
        UpdateRoute.usb,
        '${transport.portName} did not answer identify (not in bootloader mode?)',
      );
    }
    final type = deviceTypeOfIdentify(identity.name);
    return RouteProbe.reached(
      UpdateRoute.usb,
      detail:
          'USB: ${transport.portName} answered identify as '
          '${identity.name}',
      devices: {if (type != null) type},
      openTransport: () async => DirectUsbTransport(transport),
    );
  }

  /// A bonded device's bootloader service, on the address the app's BLE link is on.
  ///
  /// The probe connection is closed before it reports, so detection never holds the bootloader
  /// service open; the channel a flash uses is built by [RouteProbe.openTransport] when the user
  /// starts one.
  Future<RouteProbe> _probeBle() async {
    final transport = _link.isConnected ? _link.transport : null;
    if (transport is! BleTransport) {
      return RouteProbe.absent(
        UpdateRoute.ble,
        'no bonded device connected (connect over Bluetooth on the '
        'Connection page)',
      );
    }
    final deviceId = transport.deviceId;
    final probe = BleBootloaderTransport(deviceId: deviceId);
    BootloaderIdentity? identity;
    try {
      await probe.connect();
      identity = await probe.identify(bleIdentifyTimeout);
    } catch (_) {
      identity = null;
    } finally {
      try {
        await probe.close();
      } catch (_) {
        // A connect that never got far enough to subscribe cannot be closed; nothing is open.
      }
    }
    if (identity == null) {
      return RouteProbe.absent(
        UpdateRoute.ble,
        '$deviceId did not answer identify (not in bootloader mode?)',
      );
    }
    final type = deviceTypeOfIdentify(identity.name);
    return RouteProbe.reached(
      UpdateRoute.ble,
      detail: 'BLE: $deviceId answered identify as ${identity.name}',
      devices: {if (type != null) type},
      openTransport: () async {
        final channel = BleBootloaderTransport(deviceId: deviceId);
        try {
          await channel.connect();
        } catch (_) {
          return null;
        }
        return channel;
      },
    );
  }

  /// The nodes the core can name on its bus - the only route that reaches a DAS.
  Future<RouteProbe> _probeRsBus() async {
    if (!_link.isConnected) {
      return RouteProbe.absent(
        UpdateRoute.rsbus,
        'the core is unreachable (no link - connect on the Connection page)',
      );
    }
    final nodes = [
      for (final device in _db.all)
        if (device.id != coreId && !device.stale) device,
    ];
    if (nodes.isEmpty) {
      return RouteProbe.absent(
        UpdateRoute.rsbus,
        'via core, the core names no node on its bus',
      );
    }
    final types = {for (final node in nodes) node.type};
    return RouteProbe.reached(
      UpdateRoute.rsbus,
      detail:
          'RSBus via core: ${nodes.length} node(s), '
          '${types.map((type) => type.label).join(', ')}',
      devices: types,
      openTransport: () async => PassthroughTransport(coreId: coreId),
    );
  }
}
