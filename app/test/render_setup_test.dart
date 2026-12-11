import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tamuapp/core/backup.dart';
import 'package:tamuapp/core/backup_format.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/render_client.dart';
import 'package:tamuapp/core/render_file.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/sha256.dart';
import 'package:tamuapp/core/types.dart';

import 'support/render_device.dart';
import 'support/restore_core.dart';

/// A core that answers the storage/script sweeps a restore sends AND the render service, so a
/// `.RD_XX` restore can be driven end to end without a rig.
class _RenderCore extends RestoreCore with RenderServiceModel {
  _RenderCore({this.capabilities = Capability.core | Capability.render})
    : super(modelsFileTable: true, answersFileReads: true);

  /// The `cap` word this device reports, which the plan gates the `.RD_XX` row on.
  final int capabilities;

  @override
  Future<PacketResponse> flagged(
    int targetId,
    ServiceType service,
    int functionCid,
    List<int> payload,
  ) async {
    if (service == ServiceType.render) {
      return renderReply(functionCid, payload);
    }
    return super.flagged(targetId, service, functionCid, payload);
  }
}

/// A buffer of [count] `Nop` instructions, handles 16, 32, ...
List<int> _nops(int count) => [
  for (var i = 0; i < count; i++) ...[0x00, 0x00, (16 * (i + 1)) & 0xFF, 0x00],
];

/// The setup an archive carries: one device whose `files[]` holds `.RD_00`, exactly as `.DN_` and
/// `.DI` travel.
BackupDevice _setup(List<int> fileBytes) => BackupDevice(
  type: 'Tamu v2.0A',
  typeId: 1,
  id: 1,
  name: 'Akyirr',
  blocks: const [],
  files: [
    BackupFile(name: '.RD_00', kind: 'Binary', data: base64Encode(fileBytes)),
  ],
);

LiveDevice _live({int capabilities = Capability.core | Capability.render}) =>
    LiveDevice(
      id: 1,
      name: 'Akyirr',
      capabilities: capabilities,
      blocks: const [],
    );

/// The plan the setup page would hold: the archive against the device as it is now (holding no
/// `.RD_00`, so the row is an ADD).
RestorePlan _plan(BackupDevice setup, LiveDevice live) => planFromSnapshot(
  devices: [setup],
  live: [live],
  inventories: {
    live.id: const LiveInventory(
      fileNames: <String>{},
      fileSizes: {},
      files: {},
    ),
  },
);

void main() {
  late _RenderCore core;
  late RequestChannel? previous;

  tearDown(() {
    installRequestChannel(previous);
    previous = null;
  });

  void stage(_RenderCore device) {
    core = device;
    installRequestChannel(device);
  }

  test(
    'a setup carrying .RD_00 restores it, and the picture a re-read returns '
    'is byte-identical',
    () async {
      previous = requestChannel;
      stage(_RenderCore());
      final buffer = _nops(10); // 40 bytes, handles 16..160
      final file = encodeRenderFile(buffer);
      final setup = _setup(file);

      final plan = _plan(setup, _live());
      final item = plan.items.singleWhere((i) => i.kind == RestoreKind.file);
      expect(item.file!.name, '.RD_00');
      expect(item.ready, isTrue, reason: item.issue);
      expect(item.selected, isTrue);

      final report = await applyRestorePlan(plan);
      expect(
        report.reasons.where((r) => r.subject.contains('.RD_00')),
        isEmpty,
        reason: 'the .RD_00 row reported no failure',
      );
      expect(report.written, greaterThanOrEqualTo(1));

      // The device now DRAWS it: the buffer exists and holds the stack, which is what makes a
      // fresh device show the same picture without a reboot.
      expect(core.buffers[0], buffer);
      // And it holds the file, so the picture survives a power cut: `length u16 | buffer`.
      expect(core.savedFile(0), file);

      // Re-read the buffer through the service and compare the FILE that picture spells with the
      // one the archive carried: name, length and hash.
      final client = RenderClient(
        deviceId: 1,
        capabilities: Capability.core | Capability.render,
      );
      final read = await client.readWhole(0);
      expect(read.ok, isTrue, reason: read.failureDetail);
      final reread = encodeRenderFile(read.bytes!);
      final archiveHash = sha256Hex(file);
      final rereadHash = sha256Hex(reread);
      print(
        'setup .RD_00 : ${file.length} B, sha256 $archiveHash '
        '(buffer ${buffer.length} B)',
      );
      print(
        're-read      : ${reread.length} B, sha256 $rereadHash '
        '(Read requests: ${read.requests})',
      );
      expect(reread, file);
      expect(rereadHash, archiveHash);
    },
  );

  test('a device without the render service leaves .RD_00 alone and says why', () async {
    previous = requestChannel;
    stage(_RenderCore(capabilities: Capability.core));
    final setup = _setup(encodeRenderFile(_nops(2)));

    final plan = _plan(setup, _live(capabilities: Capability.core));
    final item = plan.items.singleWhere((i) => i.kind == RestoreKind.file);
    expect(item.ready, isFalse);
    expect(item.issue, renderServiceAbsenceText);

    // An unready row is never written: the device's storage is untouched, and the run reports the
    // sentence rather than counting a silent skip as a success.
    await applyRestorePlan(plan);
    expect(core.renderRequests, isEmpty);
    expect(core.savedFile(0), isNull);
    expect(core.buffers, isEmpty);
  });
}
