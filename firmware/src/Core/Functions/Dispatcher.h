#pragma once

#include "Core/Functions/Packet.h"
#include "Core/Functions/BusRepeat.h" // repeat guard: a retransmission must not execute twice
#ifdef USE_APP_INTERFACE
#include "Core/Functions/AppInterface.h"
#endif
#include "Core/Services/Device.h"
#include "Core/Services/LogHandler.h"
#include "Core/Services/Storage.h"
#include "Core/Services/Register.h"
#include "Core/Services/ScriptDevice.h" // the script service's management CIDs (ScriptManage.h)
#include "Core/Services/Subscriptions.h"
#ifdef USE_RENDER
#include "Core/Services/Render.h" // the render buffers and their nine operations (0x0600-0x0608)
#endif
// Backup/restore system needs these (not dispatched as services)
#include "Core/Services/StaticMemory.h"

#ifdef TYPE_CORE
// Log records live in RAM on core devices, on the heap (Docs/Services/Log Handler.md).
// Allocated lazily by EnsureLogStorage() on first use (declared extern in Functions/Log.h).
// LogSeq carries a per-record monotonic sequence number so "drop oldest first" is well
// defined; LogCapacity is the current number of allocated slots.
LogRecord *LogBuffer = nullptr;
bool *LogUsed = nullptr;
uint32_t *LogSeq = nullptr;
uint32_t LogCapacity = 0;
uint32_t LogCount = 0;
#endif


// The Main Packet Dispatcher: routes an incoming frame to the local service
// handler (or forwards it to the bus when it targets another device).
void DispatchPacket(const PacketFrame &Frame)
{
    // 1. Validation: Drop invalid packets
    if (Frame.IdTgt == ADDR_INVALID)
        return;

    // Router: single-bus topology is implemented (self/forward handling below).
    // Multi-bus tree topology is future work - see
    // Docs/Services/Router.md:9 ("Not to be implemented yet, no multi-bus device
    // available"). A per-RSBus-port ID table and broadcast-to-all-directions would
    // be added here if a multi-bus device appears.

    // 2. Determine "Local Interest"
    bool AllCores = false;
#ifdef TYPE_CORE
    AllCores = (Frame.IdTgt == ADDR_ALL_CORES); // 3F.1 Core-discover broadcast
#endif
    if (AllCores || (NetQualifyLocal(Frame.IdTgt, DeviceStatus.NetId) == DeviceStatus.ShortAddress) ||
        (Frame.IdTgt == ADDR_BROADCAST))
    {
        // A response echoes the request's TRID (Docs "Transaction IDs") and carries the
        // request's CMD, so GetServiceType names the replying service. A System reply
        // (0x0000-0x0FFF) therefore routes by CMD; the Subscriptions, App and Script ranges
        // route by the echoed TRID, which each owner allocated.
        ServiceType TargetSrv = GetServiceType(Frame.Cmd);
        uint8_t Cid = GetServiceCID(Frame.Cmd);
        DeviceLog("DISP", "local interest IdTgt=%d IdSrc=%d Cmd=0x%04X Trid=0x%04X -> service=%d cid=%d",
                  Frame.IdTgt, Frame.IdSrc, Frame.Cmd, Frame.Trid, TargetSrv, Cid);
#ifdef USE_APP_INTERFACE
        // A response from another device is the answer the open transaction was waiting for (a
        // reply, or the confirmation a confirm-required value update asked for): it ends the
        // transaction slot (AppInterface.h AppBusForwardPending), which is what lets the next
        // queued frame go out. The TRID match inside the call decides, so this is asked for every
        // frame from another device - not only a FLAG_TYPE one, or a value update's confirmation
        // would leave the slot open until its window expired. The CMD has to match as well
        // (BusGateIsAnswer): a provider's value update echoes the subscription TRID of the
        // 040x/1 Change that is still owed its answer, and closing the slot on that push would put
        // the next frame on the wire on top of the Change's real answer.
        if (Frame.IdSrc != DeviceStatus.ShortAddress)
            AppBusForwardSawReply(Frame.Trid, Frame.Cmd, Frame.IdSrc, PayloadBytes(Frame),
                                  Frame.Flags);
#endif
        // Only the gated routing blocks below read this, so declare it under the same guard;
        // a target with none of them enabled (a DAS node) must not carry an unused local.
#if defined(USE_SUB_REQUEST) || defined(USE_APP_INTERFACE) || defined(USE_SCRIPTS)
        bool IsResponse = (Frame.Flags & FLAG_TYPE) != 0;
#endif

        bool Handled = false;
#ifdef USE_SUB_REQUEST
        // A remote provider's value update echoes the requester's Subscriptions TRID and
        // must reach the requester, not the app link. A locally generated management reply
        // (our own id_src) or a FLAG_SUCCESS/FAIL ack stays with the app.
        if (IsResponse && (Frame.Flags & (FLAG_SUCCESS | FLAG_FAIL)) == 0 &&
            Frame.Trid >= TRID_SUB_BASE && Frame.Trid <= TRID_SUB_MAX &&
            Frame.IdSrc != DeviceStatus.ShortAddress) {
            Subscriptions.Handle(Frame);
            Handled = true;
        }
#endif
#ifdef USE_APP_INTERFACE
        // An App reply echoes the app's TRID (0xF000-0xFFFF); a subscription-management
        // reply echoes a Subscriptions TRID. Both go back over the app link, where the app
        // matches on TRID.
        if (!Handled && IsResponse &&
            (Frame.Trid >= TRID_APP_BASE ||
             (Frame.Trid >= TRID_SUB_BASE && Frame.Trid <= TRID_SUB_MAX))) {
            (void)AppInterface.Send(Frame);
            Handled = true;
        }
#endif
#ifdef USE_SCRIPTS
        // Script-instance replies (foreign register access) echo the script's TRID
        // (0x2000-0xEFFF), so they route by range instead of by ServiceType.
        if (!Handled && IsResponse &&
            Frame.Trid >= TRID_SCRIPT_BASE && Frame.Trid <= TRID_SCRIPT_MAX) {
            Script.HandleResponse(Frame);
            Handled = true;
        }
#endif
        if (!Handled) switch (TargetSrv)
        {
        case ServiceType::Device:
            DeviceSvc.Handle(Frame);
            break;

        case ServiceType::LogHandler:
            LogHandler.Handle(Frame);
            break;

        case ServiceType::Register:
            Register.Handle(Frame);
            break;

        case ServiceType::Storage:
            StorageSvc.Handle(Frame);
            break;

        case ServiceType::Subscriptions:
#if defined(USE_SUB_PROVIDE) || defined(USE_SUB_REQUEST)
            DeviceLog("DISP", "dispatch Subscriptions cid=%d", Cid);
            Subscriptions.Handle(Frame);
#endif
            break;

        case ServiceType::Script:
#ifdef USE_SCRIPTS
            DeviceLog("DISP", "dispatch Script cid=%d", Cid);
            // Management CIDs 0-7 belong to the new loader and VM
            // (Core/Services/ScriptManage.h, bound in ScriptDevice.h). The previous format's
            // service loads nothing and ticks nothing any more, and its Register exposure went
            // with the Scripts range (card t_0f9e4c89), so it answers no command at all.
            ScriptMgmt.Handle(Frame);
#endif
            break;

        // The render service is core-only and behind USE_RENDER; with the flag off the case does
        // not exist at all, so a node's dispatcher switch is the one it always compiled (the DAS
        // has 8 B of image room and an extra jump-table entry costs 16).
#if defined(USE_RENDER)
        case ServiceType::Render:
            // The render buffers (Docs/Services/Render.md "Service"): list/read/write/push/pull
            // and create/delete/save/load, addressed by buffer index.
            DeviceLog("DISP", "dispatch Render cid=%d", Cid);
            RenderSvc.Handle(Frame);
            break;
#endif

        default:
            DeviceLog("DISP", "unhandled service %u CID %u", (unsigned)TargetSrv, (unsigned)Cid);
            // An unhandled service is an error, so it goes out at the error class.
            ReportLog(MakeLog(false, (uint16_t)TargetSrv, Cid, 0), PRIORITY_ERROR);
            break;
        }
    } // end if (local interest)

    // Forwarding Rule: Always forward to physical bus if the target is external and it
    // originated locally. (The app link's frames are rewritten to our own short address
    // by AppInterfaceRouteIn, so they forward through the same path.)
    if (NetQualifyLocal(Frame.IdTgt, DeviceStatus.NetId) != DeviceStatus.ShortAddress &&
        Frame.IdSrc == DeviceStatus.ShortAddress)
    {
        // One bus transaction at a time, whoever started it: SendAndVerifyPacket asks the gate
        // before it puts the frame on the wire (AppInterface.h AppBusGateOffer), so an app forward
        // and the core's own request enter the medium through the same door. A frame that would
        // collide with an answer still owed is held there and sent by AppBusDeferredDrain when
        // that answer lands - the gate's scope is the wire, not the frame's origin, so nothing
        // has to know here whether this frame came from the app.
        //
        // A false return means the frame never got onto the wire (a gate-held frame reports true and
        // is sent later by AppBusDeferredDrain). For a frame the CORE originated - a subscription
        // install, a script's foreign register access, a confirm-required value update - nothing
        // else records the loss: the gate ring tracks app forwards only, so the request simply never
        // existed while its caller believes it was sent. Counted beside AppBusSendFails.
        const bool Sent = SendAndVerifyPacket(Frame);
        // Core only: AppBusCoreRequestLost is declared in AppInterface.h's TYPE_CORE block and
        // reported by the core's BUSGATE line. The Valu app image has the app link here too, but
        // no bus and no counter - a USE_APP_INTERFACE-only guard failed to compile there
        // (t_33904a3b). TYPE_CORE is a build flag, so this does not depend on include order.
#if defined(USE_APP_INTERFACE) && defined(TYPE_CORE)
        if (!Sent && AppFrameSource == AppLinkSource::None)
            AppBusCoreRequestLost = AppBusCoreRequestLost + 1;
#else
        (void)Sent;
#endif
    }
}

#ifdef TYPE_CORE
// Sends the frames the core held back while the medium was owed an answer (AppInterface.h
// AppBusDefer). Called from the app pump (AppInterfaceService::Pump) every pass, which runs on the
// core's main task whether or not an app is attached.
//
// One answered frame at a time: a frame that opens the transaction slot (BusGateNeedsAnswer)
// closes the loop, because the condition is re-tested before the next frame goes out. So the run
// a closed window releases is never a burst of answered unicasts - exactly the shape the gate
// exists to stop. What the drain CAN emit back to back is a run of frames that expect no answer (a
// value update, a log record): they open no slot, so nothing stops the next one. That is a property
// of this loop, not of the gate - the gate holds EVERY frame while an answer is owed, answer-less
// ones included, because a half-duplex wire in the middle of an answer has no idle moment to slip
// one into. Those holds are counted separately (AppBusDeferredNoAnswer, `noreply=` in the BUSGATE
// totals line) so a value update delayed by a Save All's window is visible rather than silent.
inline void AppBusDeferredDrain()
{
    while (AppBusDeferredCount > 0 && !AppBusForwardPending())
    {
        PacketFrame Frame = AppBusDeferred[0];
        // The link it ARRIVED on travels with it: the gate classifies the transaction by
        // AppFrameSource (BusGateWindowMs - 600 ms for an app forward, 250 ms for a core-origin
        // request), and the lost-request counter below is core-origin only. Dispatching with None
        // would give the same app request a different deadline depending on whether it had to
        // queue, and would count a lost app forward as a lost core request.
        const AppLinkSource From = AppBusDeferredFrom[0];
        for (uint8_t i = 1; i < AppBusDeferredCount; i++)
        {
            AppBusDeferred[i - 1]     = AppBusDeferred[i];
            AppBusDeferredFrom[i - 1] = AppBusDeferredFrom[i];
        }
        AppBusDeferredCount--;
        const AppLinkSource Saved = AppFrameSource;
        AppFrameSource = From;
        DispatchPacket(Frame);
        AppFrameSource = Saved;
    }
}
#endif

// Processes the bus input queue, dispatching one received frame per call to the local
// handlers (the main loop calls this repeatedly to drain the queue).
void ProcessBus()
{
    static PacketFrame RxFrame __attribute__((aligned(4)));
    int FrameSize = ReceivePacket(&RxFrame);
    if (FrameSize == 0)
    {
        return;
    }
    DispatchPacket(RxFrame);
}

// Restores every memory service from its backup file at boot (the static `.SV` space, and
// dynamic blocks when compiled in). Not core-only: nodes with Static Memory (e.g. the DAS
// restores Meas1/Meas2) reuse the same path instead of duplicating it per device.
void LoadAllBackups()
{
    // Static memory: one 1:1 mirror read of `.SV` (the whole persistent space).
    Register.StaticRecallAll();

#ifdef USE_DYNAMIC_BLOCKS
    // Per-block DT/DV files: enumerate them once (absent file = tombstone/empty). Probing every
    // slot instead costs a file-table lookup per slot - the same pattern 274a04d fixed for the
    // Recall command; the boot path was left on the probe and took seconds.
    Register.DynamicRecallAll();
#endif

#ifdef USE_SUB_REQUEST
    Subscriptions.LoadRequesterTable();
#endif
}

