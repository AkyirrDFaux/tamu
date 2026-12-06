/// Script service client (Docs/Services/Script.md, management commands 0x050X) plus the
/// Register access to a loaded script's block (the Scripts range 0x3F4-0x3F7).
library;

import 'dart:typed_data';

import 'protocol.dart';
import 'register_client.dart';
import 'request_channel.dart';
import 'script_emitter.dart' show ScriptRefusalCode;
import 'script_file.dart';
import 'script_functions.dart';
import 'service_request.dart';
import 'types.dart';

/// A loaded-script register entry (ValueInfo + value).
class ScriptEntry {
  final ValueInfo meta;
  final List<int> value;

  const ScriptEntry({required this.meta, required this.value});
}

/// What the Script service answered to a management command, read the way the service defines it
/// (Docs/Services/Script.md, "Management Commands (050x)").
///
/// CIDs 1, 2, 4, 6 and 7 answer with a CODE, not with the packet's SUCCESS flag: CID 1 sends
/// `Refusal code (uint8), Item (uint16)`, the others `Result code (uint8)`, and 0 means the request
/// was carried out. A carried-out answer therefore carries NO packet flag - the firmware renders it
/// through `SendResponse`, whose status defaults to 0 - so `PacketResponse.ok` (success && !fail)
/// cannot decide these verbs, and used to report every carried-out one as a failure while the
/// device had performed it (card t_48d638ad). Only a hard refusal goes through
/// `RespondStatus(Frame, false)`, which sets FLAG_FAIL and carries no payload.
class ScriptReply {
  /// The code the reply carried, or [ScriptRefusalCode.none] (0) when it carried none - a
  /// FLAG_FAIL, an answer with no code byte, or no answer at all.
  final int code;

  /// CID 1's item - the file id or slot the refusal names. 0 for the commands whose reply is a
  /// bare result code, and for a carried-out load.
  final int item;

  /// The bytes the device answered with, so a caller can quote the code as it arrived.
  final List<int> bytes;

  /// True when the device answered at all. False for no link, a busy link and a timeout - the
  /// request layer's own failures, which it records on the trace.
  final bool answered;

  /// True when the answer arrived with FLAG_FAIL: a refusal the device reported as one, carrying
  /// no code to read.
  final bool failedByFlag;

  const ScriptReply({
    required this.answered,
    required this.failedByFlag,
    required this.code,
    required this.item,
    required this.bytes,
  });

  /// A request that reached no device.
  const ScriptReply.unanswered()
    : answered = false,
      failedByFlag = false,
      code = ScriptRefusalCode.none,
      item = 0,
      bytes = const [];

  /// Reads the answer a management command sends: a bare `Result code` (CIDs 2, 4, 6, 7), or CID
  /// 1's `Refusal code, Item` when [carriesItem] is set.
  factory ScriptReply.from(PacketResponse response, {bool carriesItem = false}) {
    final bytes = response.payload;
    final failedByFlag = response.fail;
    final hasCode = !failedByFlag && bytes.isNotEmpty;
    return ScriptReply(
      answered: true,
      failedByFlag: failedByFlag,
      code: hasCode ? bytes[0] : ScriptRefusalCode.none,
      item: hasCode && carriesItem && bytes.length >= 3
          ? bytes[1] | (bytes[2] << 8)
          : 0,
      bytes: bytes,
    );
  }

  /// True when the reply carried the code these commands answer with: it arrived, without
  /// FLAG_FAIL, and held at least the code byte.
  bool get carriesCode => answered && !failedByFlag && bytes.isNotEmpty;

  /// True when the device carried the request out: an arrived answer whose code is 0. FLAG_FAIL,
  /// an answer with no code, and no answer are all false.
  bool get carriedOut => carriesCode && code == ScriptRefusalCode.none;

  /// What the device said, in one phrase - `SCRIPT_REFUSE_OCCUPIED (4), item 3` - or null when the
  /// request was carried out. This is the distinction a caller needs: the code the device refused
  /// with, kept apart from FLAG_FAIL and from the request layer's own failures.
  String? get refusal {
    if (carriedOut) return null;
    if (!answered) return 'no answer';
    if (failedByFlag) return 'FLAG_FAIL, no code';
    if (bytes.isEmpty) return 'an answer with no result code';
    final name = ScriptRefusalCode.name(code);
    return item == 0 ? '$name ($code)' : '$name ($code), item $item';
  }
}

/// CID 4 action enum (Docs/Services/Script.md management command 4: "Script ID, action ...
/// The action enum drives start, stop, pause and resume; clears the error").
///
/// The members correspond to the Service state-op instructions (Start 9 .. Resume 12) and to
/// the app's Start / Pause / Continue / Stop buttons, so the instruction set and the action
/// enum stay aligned. There is no Error action: the Service `Error` instruction (opcode 13,
/// inside a script) is not something the app commands over CID 4.
class ScriptAction {
  static const start = 9;
  static const stop = 10;
  static const pause = 11;
  static const resume = 12;

  static String label(int action) => switch (action) {
    start => 'Start',
    stop => 'Stop',
    pause => 'Pause',
    resume => 'Resume',
    _ => 'Action $action',
  };
}

/// A CID 3 report record (Docs/Services/Script.md "Report Record"): `State (u8) | Depth (u8) |
/// Line (u16)` = 4 bytes, with `Instruction (u32) | Error (u32)` appended only on an error =
/// 12 bytes. The depth byte pads the record so `line` sits on a 2-byte boundary and the error's
/// two 32-bit fields land on 4-byte boundaries (line at offset 2, instruction at 4, error at 8).
class ScriptReport {
  /// The script state ([ScriptState]).
  final int state;

  /// The call depth (the number of active frames).
  final int depth;

  /// The instruction counter - the deepest frame's position, where execution actually is.
  final int line;

  /// The offending instruction's own encoding, `1 + ((category << 8) | opcode)`, or 0 when the
  /// record names no instruction (an engine-level fault, or no error).
  final int instruction;

  /// The instruction-specific error code, or 0 for no error. Its meaning is defined by the
  /// instruction named by [instruction].
  final int error;

  const ScriptReport({
    required this.state,
    required this.depth,
    required this.line,
    this.instruction = 0,
    this.error = 0,
  });

  /// True when the record names an error (it carried the instruction/error fields).
  bool get hasError => instruction != 0 || error != 0;

  /// Decodes the [instruction] encoding `1 + ((category << 8) | opcode)` back into
  /// `(category, opcode)`, so the UI can look the instruction up. Returns null when the encoding
  /// is 0 - a fault not attributable to an instruction (engine-level), or no fault at all.
  /// This maps the encoding only; naming the instruction, its register and the error is
  /// [ScriptFault]'s job (`script_fault.dart`).
  static (int category, int opcode)? decodeInstruction(int instruction) {
    if (instruction == 0) return null;
    final encoded = instruction - 1;
    return (encoded >> 8, encoded & 0xFF);
  }
}

class ScriptClient {
  final int deviceId;

  ScriptClient({required this.deviceId});

  /// The first failure of this client's requests since the caller last cleared it, so a caller that
  /// must report WHY a load, an unload or a script-file write did not land can say what the device
  /// answered (see [RequestTrace]).
  final RequestTrace trace = RequestTrace();

  Future<List<int>?> _request(
    ServiceType service,
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
  }) => serviceRequest(
    deviceId,
    service,
    cid,
    payload: payload,
    timeout: timeout,
    tag: 'script',
    trace: trace,
  );

  /// Sends one management command and reads the reply the service defines for it: a result code
  /// (CIDs 2, 4, 6, 7) or CID 1's refusal code with its item.
  ///
  /// The packet's flags are NOT the answer here (see [ScriptReply]): a carried-out command answers
  /// code 0 and sets no flag. A refusal the device reports as a code is recorded on [trace] as
  /// [RequestFaultKind.codeRefused] with the code bytes, so a caller that has to report WHY the
  /// device refused - the archive reload - can name the code; FLAG_FAIL is recorded as
  /// [RequestFaultKind.refused] by [serviceRequestWithFlags], and an answer with no code at all as
  /// [RequestFaultKind.unusable].
  Future<ScriptReply> _requestReply(
    int cid, {
    List<int> payload = const [],
    Duration? timeout,
    bool carriesItem = false,
  }) async {
    final response = await serviceRequestWithFlags(
      deviceId,
      ServiceType.script,
      cid,
      payload: payload,
      timeout: timeout,
      tag: 'script',
      trace: trace,
    );
    if (response == null) return const ScriptReply.unanswered();
    final reply = ScriptReply.from(response, carriesItem: carriesItem);
    if (!reply.failedByFlag && !reply.carriedOut) {
      if (reply.carriesCode) {
        trace.record(
          RequestFault(
            kind: RequestFaultKind.codeRefused,
            deviceId: deviceId,
            service: ServiceType.script,
            cid: cid,
            payload: reply.bytes,
            detail: reply.refusal,
          ),
        );
      } else {
        trace.unusable(
          deviceId,
          service: ServiceType.script,
          cid: cid,
          detail: 'the answer carried no result code',
        );
      }
    }
    return reply;
  }

  // ---- Management commands (0x0500-0x0507) ----

  /// CID 0: the whole slot map, in slot order - one uint16 file id per slot, [scriptSlotEmpty]
  /// (`0xFFFF`) for an empty slot.
  ///
  /// The payload length IS the device's slot count (Docs/Services/Script.md CID 0: "the stream
  /// length gives the slot count"), so a caller that has to PICK a slot needs this form:
  /// [slotMap] folds "no reply" into an empty list, and a page that then says "no free script
  /// slot" is presenting a failed read as device state (Akyirr, 2026-11-05).
  Future<List<int>?> readSlotMap() async {
    final reply = await _request(ServiceType.script, 0);
    if (reply == null) return null;
    return [
      for (var i = 0; i + 1 < reply.length; i += 2)
        reply[i] | (reply[i + 1] << 8),
    ];
  }

  /// [readSlotMap] with "the device did not answer" folded into an empty list.
  ///
  /// Only for callers whose answer to "no reply" and "no slots" is the same. A page must read
  /// [readSlotMap] (or [readLoadedSlotMap]) so it can say which of the two it saw.
  Future<List<int>> slotMap() async => await readSlotMap() ?? const [];

  /// CID 0: the file ids of the currently loaded scripts, in slot order (empty slots dropped).
  /// Built from [slotMap], so the count follows the device rather than [maxScripts].
  Future<List<int>> loadedScripts() async {
    final map = await slotMap();
    return [
      for (final id in map)
        if (id != scriptSlotEmpty) id,
    ];
  }

  /// CID 0: the occupied slots as `slot -> file id`. The complement of this set within
  /// [slotMap] is the free slots a load may take.
  Future<Map<int, int>> loadedSlotMap() async =>
      await readLoadedSlotMap() ?? const {};

  /// CID 0 as [loadedSlotMap], but NULL when the device did not answer.
  ///
  /// [slotMap] folds "no reply" and "an empty reply" into the same empty list, which is fine for
  /// a caller that only wants to know whether it can load. A caller that has to tell "the device
  /// holds nothing loaded" from "the device could not be asked" - a sweep that would otherwise
  /// report a clean device it never read - needs the difference, and this is it.
  Future<Map<int, int>?> readLoadedSlotMap() async {
    final map = await readSlotMap();
    if (map == null) return null;
    return {
      for (var slot = 0; slot < map.length; slot++)
        if (map[slot] != scriptSlotEmpty) slot: map[slot],
    };
  }

  /// CID 1: loads `SCR_<fileId>` (uint16) into slot `loadedId` (uint8). True when the device
  /// carried it out - a reply whose `Refusal code` is 0 ([ScriptReply]); a refusal code, a
  /// FLAG_FAIL or no answer is false, with the reason on [trace]. The file id and the slot are
  /// independent: many files (SCR_XXX) exist, at most [maxScripts] load at once.
  Future<bool> load(int fileId, int loadedId) async {
    return (await _requestReply(
      1,
      carriesItem: true,
      payload: [fileId & 0xFF, (fileId >> 8) & 0xFF, loadedId & 0xFF],
    )).carriedOut;
  }

  /// CID 1: loads `SCR_<fileId>` into the lowest free slot - the request names no slot, so it
  /// is only the 2-byte file id (Docs/Services/Script.md CID 1: "a load that names no slot takes
  /// the lowest free one"; the request is then "Script File ID (uint16)"). The reply is the
  /// refusal code only, so the caller learns which slot was chosen from the CID 0 slot map.
  Future<bool> loadLowestFree(int fileId) async {
    return (await _requestReply(
      1,
      carriesItem: true,
      payload: [fileId & 0xFF, (fileId >> 8) & 0xFF],
    )).carriedOut;
  }

  /// CID 2: unloads a loaded script. True when the device carried it out (result code 0); a
  /// refusal code (`SCRIPT_REFUSE_ID` for a slot that holds no script) is false.
  Future<bool> unload(int loadedId) async {
    return (await _requestReply(2, payload: [loadedId & 0xFF])).carriedOut;
  }

  /// CID 3: a loaded script's report record (Docs "Report Record"). 4 bytes normally -
  /// state, call depth and the deepest frame's line - or 12 bytes on an error, which appends
  /// the offending instruction and the instruction-specific error code. Returns null when the
  /// device does not answer (fewer than the 4-byte base record).
  Future<ScriptReport?> readState(int loadedId) async {
    final reply = await _request(
      ServiceType.script,
      3,
      payload: [loadedId & 0xFF],
    );
    if (reply == null || reply.length < 4) return null;
    final onError = reply.length >= 12;
    return ScriptReport(
      state: reply[0],
      depth: reply[1],
      line: reply[2] | (reply[3] << 8),
      instruction: onError ? uint32FromBytes(reply, 4) : 0,
      error: onError ? uint32FromBytes(reply, 8) : 0,
    );
  }

  /// CID 4: sets a loaded script's state. The wire carries the action enum (Docs
  /// CID 4: "Script ID, action ... drives start, stop, pause and resume; clears the error"),
  /// so this convenience maps a target [ScriptState] to its matching action.
  Future<bool> setState(int loadedId, int state) async {
    final action = switch (state) {
      ScriptState.stopped => ScriptAction.stop,
      ScriptState.running => ScriptAction.start,
      ScriptState.paused => ScriptAction.pause,
      _ => null,
    };
    if (action == null) return false;
    return setAction(loadedId, action);
  }

  /// CID 4: applies a [ScriptAction] to a loaded script (Docs CID 4: "Script ID, action ...
  /// drives start, stop, pause and resume; clears the error"). True when the device carried it out
  /// (result code 0); a refusal code, a FLAG_FAIL or no answer is false.
  Future<bool> setAction(int loadedId, int action) async {
    return (await _requestReply(
      4,
      payload: [loadedId & 0xFF, action & 0xFF],
    )).carriedOut;
  }

  /// CID 5: the variable RAM and the entire instruction-counter call stack (editor debug),
  /// replacing the single instruction counter (which moved to CID 3's report record). Streamed
  /// as `Depth (u8) | variable RAM | Depth x Line (u16)`: the leading depth byte mirrors the
  /// report record and delimits the two variable-length parts, so both decode from the reply
  /// alone (Docs: "Variable RAM, instruction-counter stack (stream)").
  ///
  /// Returns null when the reply is too short to hold the depth byte and its stack entries.
  Future<({List<int> callStack, List<int> variables})?> readInternalState(
    int loadedId,
  ) async {
    final reply = await _request(
      ServiceType.script,
      5,
      payload: [loadedId & 0xFF],
    );
    if (reply == null) return null;
    // A fixed-size instruction-counter stack (one u16 per frame) precedes the variable RAM,
    // which is the remainder (Docs/Services/Script.md CID 5).
    final stackBytes = 2 * scriptMaxCallDepth;
    if (reply.length < stackBytes) return null;
    final callStack = <int>[];
    for (var i = 0; i < scriptMaxCallDepth; i++) {
      final off = 2 * i;
      callStack.add(reply[off] | (reply[off + 1] << 8));
    }
    final variables = reply.sublist(stackBytes);
    return (callStack: callStack, variables: variables);
  }

  /// CID 6: moves the instruction counter (editor debug). True when the device carried it out
  /// (result code 0).
  Future<bool> moveToInstruction(int loadedId, int instruction) async {
    final payload = <int>[loadedId & 0xFF, ...uint32ToBytes(instruction)];
    return (await _requestReply(6, payload: payload)).carriedOut;
  }

  /// CID 7: writes a variable (editor debug). True when the device carried the write out (result
  /// code 0); `SCRIPT_REFUSE_OPERAND` for a cell range outside the script's space is false.
  Future<bool> writeVariable(
    int loadedId,
    int variableId,
    List<int> value,
  ) async {
    final payload = <int>[loadedId & 0xFF, variableId & 0xFF, ...value];
    return (await _requestReply(7, payload: payload)).carriedOut;
  }

  // ---- Register access (the Scripts range 0x3F4-0x3F7, addressed by the global slot) ----

  static Uint8List _bi(int inst, int field, int key) => blockInfoBytes(
    scriptTypeForIndex(inst),
    scriptInstanceForIndex(inst),
    field,
    key,
  );

  /// The keys (entity indexes) of a script field: the block's Field&Key list (Register CID 0),
  /// filtered to that field.
  late final RegisterClient _reg = RegisterClient(deviceId: deviceId);

  Future<List<int>> enumerateKeys(int inst, int field) async {
    return (await _reg.enumerateKeys(
          scriptTypeForIndex(inst),
          scriptInstanceForIndex(inst),
          field,
        )) ??
        const [];
  }

  /// Reads one Register entry (CID 1). Returns null when the entry does not exist.
  Future<ScriptEntry?> readEntry(int inst, int field, int key) async {
    final reply = await _request(
      ServiceType.register,
      RegisterCid.read,
      payload: _bi(inst, field, key),
    );
    if (reply == null || reply.length < 8) return null;
    final meta = ValueInfo.fromBytes(reply, 4, key);
    return ScriptEntry(
      meta: meta,
      value: RegisterClient.valueSlice(reply, meta.size),
    );
  }

  /// Reads the block meta of a loaded script (field 0xFF): snapshot name + field count.
  Future<({ValueInfo meta, String name})?> readBlockMeta(int inst) async {
    final reply = await _request(
      ServiceType.register,
      RegisterCid.read,
      payload: _bi(inst, 0xFF, 0),
    );
    if (reply == null || reply.length < 8) return null;
    final meta = ValueInfo.fromBytes(reply, 4);
    final name = decodePaddedString(reply.sublist(8));
    return (meta: meta, name: name);
  }

  /// Writes one Register entry (CID 2), e.g. a script input (field 1) or variable (3).
  Future<bool> writeEntry(
    int inst,
    int field,
    int key,
    ValueInfo meta,
    List<int> value,
  ) async {
    final payload = <int>[
      ..._bi(inst, field, key),
      ...meta.toBytes(),
      ...value,
    ];
    final reply = await _request(
      ServiceType.register,
      RegisterCid.write,
      payload: payload,
    );
    // A failure replies with a single 0xFF status; a success echoes the request payload
    // (BlockInfo + ValueInfo + value). The echoed BlockInfo starts with the key byte, so it
    // is not a reliable success flag (a successful key-0 write echoes 0x00 too).
    return reply != null && reply.length >= 8;
  }
}
