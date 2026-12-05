/// A device that holds one stored script and serves it whole.
///
/// The editor's read-only body path is reached only over a real read: the file table has to list
/// the script and the file read has to answer its bytes with the padded-name echo the Storage
/// service puts in front of each 64-byte fragment. Both the row test and the screenshot build
/// their device from here, so the two cannot disagree about what "the device served this file"
/// means.
library;

import 'dart:math' as math;

import 'package:tamuapp/core/fragment_reassembler.dart';
import 'package:tamuapp/core/protocol.dart';
import 'package:tamuapp/core/request_channel.dart';
import 'package:tamuapp/core/storage_client.dart';

import 'fake_channel.dart';
import 'fake_core.dart';

/// A device with one stored `SCR_XXX`, nothing loaded into a slot, and no other answers.
class ScriptBodyDevice extends FakeTolerantChannel {
  ScriptBodyDevice(this.fileName, this.bytes);

  final String fileName;
  final List<int> bytes;

  /// How many times the page asked for the file itself (the table read is not counted).
  int fileSends = 0;

  @override
  Future<PacketResponse> answer(
    int targetId,
    ServiceType service,
    int functionCid, {
    List<int> payload = const [],
    Duration timeout = const Duration(seconds: 2),
  }) async {
    if (service == ServiceType.script && functionCid == 0) {
      // Nothing loaded into a slot: this script is stored, not running.
      return wholeReply(List<int>.filled(32, 0xFF));
    }
    if (service == ServiceType.storage && functionCid == 5) {
      final asked = StorageClient.unpadName(payload);
      if (asked == '.TABLE') {
        // `tableReply` is the reply BODY (the 8-byte name echo included), not just the records.
        return wholeReply(tableReply([fileName], (_) => bytes.length));
      }
      if (asked.toUpperCase() == fileName.toUpperCase()) {
        fileSends++;
        final chunks = <FragmentChunk>[];
        for (var off = 0; off < bytes.length; off += 64) {
          chunks.add(
            FragmentChunk(chunks.length, [
              ...StorageClient.padName(fileName),
              ...bytes.sublist(off, math.min(off + 64, bytes.length)),
            ]),
          );
        }
        return PacketResponse(
          payload: [for (final c in chunks) ...c.body],
          success: true,
          fail: false,
          chunks: chunks,
          missing: const [],
          stopped: true,
          total: chunks.length,
        );
      }
    }
    return const PacketResponse(payload: [], success: true, fail: false);
  }
}
