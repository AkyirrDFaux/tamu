#include "esp_log.h"
#include "esp_random.h"
#include "esp_system.h" // esp_reset_reason(): what ended the previous boot (Core/Functions/ResetTrace.h)
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "esp_heap_caps.h"
#include "esp_ota_ops.h"
#include "esp_partition.h"
#include "esp_efuse.h"
#include "esp_efuse_table.h"

// Why this boot happened and what the previous one was last doing (card t_f77e3134). Included
// before RSBus.h, whose receive recovery marks its own esp_restart in the same record.
#include "Core/Functions/ResetTrace.h"
// The app's "enter bootloader" request, which crosses the reset in the RTC domain (card
// t_72842f84, Issues.md E93).
#include "Core/Functions/BootHandoff.h"

#ifdef DEVICE_HAS_BOOTLOADER_ENTRY
// Defined below, after the link headers it needs (Core/Functions/AppInterface.h + AppUSB.h):
// drains everything the app link still owes and waits for the port to take it.
static void CompleteAppLinkBeforeRestart();

extern "C" __attribute__((noreturn)) void DeviceEnterBootloaderJump(void)
{
    // The core's bootloader is the factory partition (a separate partition), not a stub at 0x7FC.
    // Ask for it in the only way the factory image may read (BootHandoff.h): switch the boot
    // partition to `factory`, publish the request in the RTC domain, then reset. The factory reads
    // and clears that word before its decision, so the request covers that one boot.
    //
    // ORDER MATTERS: the request is published only AFTER the partition switch succeeded. If the
    // switch fails, restarting must not leave a request behind - it would put the next boot in
    // update mode for nothing.
    const esp_partition_t *Factory = esp_partition_find_first(
        ESP_PARTITION_TYPE_APP, ESP_PARTITION_SUBTYPE_APP_FACTORY, nullptr);
    esp_err_t SelectErr = ESP_ERR_NOT_FOUND;
    if (Factory != nullptr) {
        SelectErr = esp_ota_set_boot_partition(Factory);
        if (SelectErr == ESP_OK)
            BootHandoff::Request();
    }
    // The console line names both halves: the partition switch (which decides whether the factory
    // runs at all) and the handoff (which decides whether it serves an update). A reader of the
    // previous boot's log can tell "the request was never published" from "the factory ignored it".
    ESP_LOGI("BOOTENTRY", "factory=%d select=%d handoff=%d", Factory != nullptr ? 1 : 0,
             (int)SelectErr, Factory != nullptr && SelectErr == ESP_OK ? 1 : 0);
    // The enter's ACK is only QUEUED by the Device service handler (SendDeviceReply ->
    // AppInterfaceService::Send -> the app TX ring, drained by the main loop's Pump()), so the
    // reset below would throw it away - measured on the rig as 0 app frames in a 1.0 s window on
    // seven consecutive enters (Issues.md E93). Drain it and wait for the port to take the bytes
    // before leaving. CompleteAppLinkBeforeRestart is device-side on purpose: the shared handler
    // cannot know what link its reply has to complete (the DAS's bus send already blocks).
    CompleteAppLinkBeforeRestart();
    esp_restart();
    // Noreturn: esp_restart doesn't return, but the compiler doesn't know that.
    while (1) {}
}
#endif

#include "Core/Functions/AppInterface.h"
#include "Storage.h"
#include "Log.h"
#include "Core/Functions/Device.h"
#include "Core/Functions/SNDB.h"
#include "Core/Functions/TimeSync.h"
#include "Core/Functions/Memory.h"
#include "Core/Services/StaticMemory.h" // SystemPersistent + the active-flag array sizing
#include "Core/Services/Script.h"

// Function declarations
void LoadAllBackups();

// Device identity (mandatory, see Core/Functions/Device.h).
extern const DeviceType KDeviceType = DeviceType::Tamu_v2_0A;
// Core (ID assignment, SN registry, time sync), the app link, and both user
// memory services - matching the USE_* build flags so the app shows their views.
// Subscriptions compiles both roles (USE_SUB_REQUEST + USE_SUB_PROVIDE).
// Node is advertised (Docs/Devices.md: "Tamu v2.0A ... Core and Node") but is decorative
// for now: Node is an end device (sensor/actuator/display), and no firmware behaviour reads
// the bit yet - it may matter for networking later.
//
// StorageRange: the app-link read streams the [Name][Offset][Length] range form and the write
// opens a stream with FLAG_START (Docs/Services/Storage.md at 2c430a5). Stated here so a
// requester can tell before asking - without the bit it must read from offset 0 with the
// whole-file request, which this firmware still answers.
//
// Render: the render service (0x0600-0x0608, the display's instruction stack) is compiled in by
// `-D USE_RENDER` in this env, so the device states the bit whenever the service is there - the
// app asks for it before it reads, writes or restores a `.RD_XX`, and without it every device
// read as "no render service" (Issues.md: the bit had no firmware side).
extern const uint32_t KCapabilities = Capabilities::Core |
                                        Capabilities::Node |
                                        Capabilities::DynamicMemory |
                                        Capabilities::Scripts |
                                        Capabilities::AppInterface |
                                        Capabilities::SubscriptionRequest |
                                        Capabilities::SubscriptionProvide |
                                        Capabilities::StorageRange
#ifdef USE_RENDER
                                        | Capabilities::Render
#endif
                                        ;

// Reads the factory MAC from eFuse as the 14-byte serial number (cached).
//
// The identity is the low 48 bits of that MAC (KSerialIdentityLen): the serial's first six bytes
// in printed order, e.g. E4:B0:63:C8:20:70 -> E4B063C82070, which is what the app shows and what
// the naming rule's tail (Blocks/AutoName.h: "Tamu-2070") is taken from.
const SerialNumber &GetSerialNumber()
{
    static SerialNumber Sn;
    static bool Init = false;
    if (!Init)
    {
        esp_efuse_read_field_blob(ESP_EFUSE_MAC_FACTORY, &Sn, 48);
        Init = true;
    }
    return Sn;
}


#include "Base.h"
#include "Blocks/Button.h"
#include "Blocks/PWM.h"
#include "Blocks/AccGyr.h"
#include "Blocks/BleSettings.h"
#ifdef USE_WIFI_SETTINGS
#include "Blocks/WifiSettings.h" // compile-in option, off in every shipped env (platformio.ini)
#endif
#include "Blocks/Vysi1Display.h"

// The static memory: two flat spaces (Docs/Services/Register.md "System + Static memory
// blocks"). Persistent settings (mirrored 1:1 to .SV) and volatile values, stacked in
// BlockInfo order (lowest BlockType first, instances contiguous per type). The block code
// addresses the fields through these, so the whole space is one compile-time layout.
struct StaticPersistent {
    SystemPersistent System;      // BlockType 0 (special)
    PWMPersistent Fan[2];         // BlockType 4
    AccGyrPersistent Accgyr;      // BlockType 5
    Vysi1Persistent Display[2];   // BlockType 6
    BleSettingsPersistent BleSet; // BlockType 0x0B: BLE enable/display name + the retired passkey bytes
#ifdef USE_WIFI_SETTINGS
    // BlockType 0x0C, and LAST on purpose: `.SV` is this whole space mirrored 1:1, so appending keeps
    // every other field's offset and a mirror written with the option on decodes as a valid prefix
    // without it (the WiFi fields then fall back to their compiled-in defaults).
    WifiSettingsPersistent WifiSet; // WiFi: enable + SSID (the password is in NVS, never here)
#endif
};
struct StaticVolatile {
    LEDButtonVolatile LedButton;  // BlockType 3
    PWMVolatile Fan[2];           // BlockType 4
    AccGyrVolatile Accgyr;        // BlockType 5
    Vysi1Volatile Display[2];     // BlockType 6
    // BlockType 0x0B: the passkey text, the mode, the bond list and the window countdown.
    BleSettingsVolatile BleSet;
#ifdef USE_WIFI_SETTINGS
    WifiSettingsVolatile WifiSet; // BlockType 0x0C: State/IP (read-only) + the always-empty password
#endif
};
// The System Name this build ships with: a fixed 16-char space-padded field with no terminator.
// It is the initialiser's only source, AND the naming rule's "factory value" (Blocks/AutoName.h):
// a field still holding it has never been given a name, so the first bond may fill it
// (Devices/Tamu_v2.0A/BleAutoName.h). The two must stay the same bytes - hence one constant.
constexpr SystemPersistent KFactorySystem = {
    {'T','a','m','u',' ','v','2','.','0','A',' ',' ',' ',' ',' ',' '},
#ifdef TYPE_CORE
    0, // NetId: unassigned until the boot picks one
#endif
};

StaticPersistent StaticPer = {
    .System = KFactorySystem,
    .Fan = {},
    .Accgyr = {},
    .Display = {},
    .BleSet = {},
#ifdef USE_WIFI_SETTINGS
    .WifiSet = {},
#endif
};

StaticVolatile StaticVol;

Vysi1Display Display1(StaticVol.Display[0], StaticPer.Display[0]);
Vysi1Display Display2(StaticVol.Display[1], StaticPer.Display[1]);

// Registry order is load-bearing: the app reconstructs each entry's registry index from
// its block type + per-type instance order, so keep the entries grouped by type (see
// FindStaticBlock in Core/Services/RegisterDefs.h).
const StaticBlockDescriptor StaticBlockRegistry[] = {
    {&StaticVol.LedButton, nullptr, &LEDButtonSchema, "LEDButton"},
    {&StaticVol.Fan[0], &StaticPer.Fan[0], &PWMSchema, "Fan1"},
    {&StaticVol.Fan[1], &StaticPer.Fan[1], &PWMSchema, "Fan2"},
    {&StaticVol.Accgyr, &StaticPer.Accgyr, &AccGyrSchema, "AccGyr"},
    {&StaticVol.Display[0], &StaticPer.Display[0], &Vysi1Schema, "LEDDisplay"},
    {&StaticVol.Display[1], &StaticPer.Display[1], &Vysi1Schema, "LEDDisplay2"},
    {&StaticVol.BleSet, &StaticPer.BleSet, &BleSettingsSchema, "BLE Settings"},
#ifdef USE_WIFI_SETTINGS
    // Compile-in option (platformio.ini): with the flag off this entry does not exist, so the block
    // is absent from the enumeration rather than present-but-empty, and StaticBlockNum does not grow.
    {&StaticVol.WifiSet, &StaticPer.WifiSet, &WifiSettingsSchema, "WiFi Settings"}
#endif
    };
const size_t StaticBlockNum = sizeof(StaticBlockRegistry) / sizeof(StaticBlockDescriptor);

// The Subscriptions instance the main loop calls. Pulled here (not at the top) because
// Subscriptions.h includes Register.h, whose split files name the board's StaticPer above.
#include "Core/Services/Subscriptions.h"

// The script service's device half (Core/Services/ScriptDevice.h): the management CIDs, the pass and
// the boot load all run on the new loader and VM. Pulled after Register.h, which its field hooks
// resolve a BlockInfo through, and before the boot code below that calls it.
#include "Core/Services/ScriptDevice.h"

#include "PWM.h"
#include "Button.h"
#include "AccGyr.h"
#include "LED.h"

LEDDriver LED(3, 0); // both LED strips: pins 3 (Display1) and 0 (Display2), sent in parallel

#include "AppUSB.h"
#include "AppBLE.h"
#include "BleAutoName.h"    // the first bond's auto-name: the System/Name write and its `.SV` mirror
#include "BleSettingsGlue.h" // the BLE Settings block's write triggers and read-only refresh
#include "BleResetPin.h"     // the GPIO8 BLE reset: its input, its LED and its action (AppBLEStackReset)
#ifdef USE_WIFI_SETTINGS
#include "WifiSettingsGlue.h" // the WiFi Settings block's write triggers, NVS password, per-loop state
#endif
#include "RSBus.h"

// Completes the app link before a restart (Issues.md E93).
//
// Everything the App Interface sends leaves through a RING (AppInterfaceService::Send only
// enqueues; the main loop's Pump() drains it), and esp_restart() discards whatever is still in it.
// Device CID 4 returns to its caller right after its ack is queued and then calls
// DeviceEnterBootloaderJump, so without this drain the ack never reaches the wire - measured on the
// rig: 0 app frames in a 1.0 s window on seven consecutive enters.
//
// PumpLink, not Pump: the link half of the pump (TxFlush to USB, one BLE notification per pass)
// and no dispatch - a dispatch here could put another frame on a link that is being torn down, and
// the ring is drained one chunk at a time anyway. Both transports are covered: TxFlush loops until
// the USB port stops taking bytes, and the BLE tick sends one notification per call, so repeating
// until the ring is empty drains either link.
//
// Bounded on purpose: a host that stopped reading must not hold the enter open. 250 ms is many
// frame times on both links, and a port that takes nothing is not going to be helped by waiting -
// AppUSB.h drops the ring for a stalled port on its own (Blocks/UsbTxStall.h).
static void CompleteAppLinkBeforeRestart()
{
    const uint32_t Deadline = TimeFromBoot() + 250;
    for (;;)
    {
        AppInterface.PumpLink();
        if (AppTxIdle())
            break;
        if ((int32_t)(TimeFromBoot() - Deadline) >= 0)
            break;
        // One tick, not pdMS_TO_TICKS(2): at CONFIG_FREERTOS_HZ=100 a 2 ms delay is zero ticks and
        // this would spin. 25 ticks is the whole budget, and a small ring drains in one or two.
        vTaskDelay(1);
    }
    // The driver has the bytes but has not necessarily put them on the port: wait for its TX
    // buffer to empty, then give the last USB transfer one more moment. A reset in between
    // truncates the frame, and the host's framer then resyncs inside the packet stream and loses
    // the packet that straddled the cut.
    if (AppUSBActive())
        usb_serial_jtag_wait_tx_done(pdMS_TO_TICKS(200));
    vTaskDelay(pdMS_TO_TICKS(20));
}

#ifdef TYPE_CORE
// The Device service's asynchronous bootloader passthrough poll is called from the main loop
// below. Dispatcher.h also includes Device.h, but only after this file's loop is written, so
// pull it in here (after RSBus.h, whose RS485SendRaw/ReceiveRaw the passthrough uses).
#include "Core/Services/Device.h"
#endif



// Main FreeRTOS task: initialises hardware, broadcasts its serial number to find a short address, then runs the main control loop (bus, buttons, IMU, display).
void ApplicationTask(void *PvParameters)
{
    // What ended the previous boot, and what it was doing when it ended (card t_f77e3134). Printed
    // FIRST, before anything else can reset again, and through DeviceLog so the line is in the text
    // ring whatever the link is doing - a host reads it back with the Log Handler service (CID 3
    // GetTextLogs). The console copy reaches a raw port read too, because at this point nothing has
    // been received on the app link yet.
    //
    //   boot N: this is boot N since the power was applied (a reset loop is this number rising)
    //   reason: what ended the PREVIOUS boot (esp_reset_reason; the names are ResetTraceReasonName's,
    //           the numeric code is the same value in the RTC record)
    //   prev .. at .., up .. ms: the phase that boot was in when it last marked itself
    DeviceLog("RESET", "boot %u: %s; prev %s at %s, up %u ms", (unsigned)ResetTraceNow.Boots,
              ResetTraceReasonName(ResetTraceNow.Reason),
              ResetTraceReasonName(ResetTraceNow.PrevReason),
              ResetTraceSiteName(ResetTraceNow.PrevSite), (unsigned)ResetTraceNow.PrevUptimeMs);

PinModeOutput(LED_NOTIFICATION_PIN);
    PinLow(LED_NOTIFICATION_PIN);
    DeviceStatus.ShortAddress = 0;

    ResetTraceMark(RESET_TRACE_SITE_STORAGE, TimeFromBoot());
if (!AppInterface.Connected) { ESP_LOGI("INIT","b1 storage"); }
    Storage.Init();
    ResetTraceMark(RESET_TRACE_SITE_BACKUPS, TimeFromBoot());
if (!AppInterface.Connected) { ESP_LOGI("INIT","b2 backups"); }
    LoadAllBackups(); // restores name + net-id from .SV too
    // The passkey lives in NVS, not in `.SV` (it is a secret and the Storage service streams
    // files out by name). Load it before the radio starts, and purge any key an older build left
    // in the persistent space.
    BlePasskeyInit();
#ifdef USE_WIFI_SETTINGS
    // Same rule, other secret: the WiFi password lives in NVS and the block reads it back empty, so
    // prime its presence flag after `.SV` has been recalled (Enabled/SSID) and before the loop.
    WifiSettingsInit();
#endif
    ResetTraceMark(RESET_TRACE_SITE_LAYOUT, TimeFromBoot());
    // ---- the static loads: the render stacks, then each panel's layout -------------------------
    // Owner rule (2026-12-11): "the static things have to load always first, scripts go last".
    // Both of these are static things a script reaches, so both are in place before the script
    // boot load at the bottom of this task. The render stacks are loaded HERE, from their own
    // `.RD_XX` files and not left to the app: a script that edits a stack (the xmas clock writes
    // the root Transform) is started by the same boot, and its first write has to meet the buffer
    // it edits. A file the store refuses leaves no buffer live and says so (Render.h BootLoad).
if (!AppInterface.Connected) { ESP_LOGI("INIT","b2a render"); }
    RenderSvc.BootLoad();
    // Each panel's map comes from the FILE its Layout File Name register names - the same load a
    // register write runs, done once here because the boot recall restores the field but does not
    // re-run its write trigger (owner rule, 2026-11-03: "No layout should be pre-loaded in the
    // firmware"). Nothing compiled in is applied: a panel whose name is blank or whose file cannot
    // be loaded ends up with NO map (LedCount 0), renders nothing and sends 0 pixels, which is the
    // honest state of a board nobody has given a layout to. The line below names the file read and
    // the result, so a dark panel says why.
    {
        Vysi1Display *Panels[2] = {&Display1, &Display2};
        for (uint32_t Panel = 0; Panel < 2; Panel++)
        {
            Vysi1Display &Disp = *Panels[Panel];
            const Vysi1LayoutFile::Result Applied = ApplyLayoutFromStorage(Disp);
            if (AppInterface.Connected)
                continue;
            // The field is a fixed 8-char space-padded name with no terminator.
            char Name[9];
            memcpy(Name, Disp.Per.LayoutFile, 8);
            Name[8] = '\0';
            for (int i = 7; i >= 0 && (Name[i] == ' ' || Name[i] == '\0'); i--)
                Name[i] = '\0';
            // The panel's pixel count, its cell count and the heap block those bought: the figures
            // that say what a fitted panel costs (Vysi1Display::PanelBytes = 4 B per LED + 2 B per
            // layout cell + 5 B per cell of canvas).
            ESP_LOGI("INIT", "layout %u '%s': %s, %u px, %u cell(s), %u B", (unsigned)(Panel + 1), Name,
                     Vysi1LayoutFile::ResultName(Applied), (unsigned)Disp.LedCount,
                     (unsigned)Disp.LayoutCells,
                     (unsigned)Vysi1Display::PanelBytes(Disp.LedCount, Disp.LayoutCells));
        }
    }
if (!AppInterface.Connected) { ESP_LOGI("INIT","b3 appif"); }
    ResetTraceMark(RESET_TRACE_SITE_APPIF, TimeFromBoot());
    AppInterface.Init();

    // BLE app link (Nordic UART service); advertised under the persisted System Name
    // (Docs: "If possible, the device name is shown in BLE advertising"). The Name field is
    // a fixed 16-char space-padded field with no terminator, trimmed into a C string here.
    char BleName[SYSTEM_NAME_LEN + 1];
    SystemNameCString(BleName);
if (!AppInterface.Connected) { ESP_LOGI("INIT","b4 ble"); }
    ResetTraceMark(RESET_TRACE_SITE_BLE, TimeFromBoot());
    AppBLEInit(BleName);

if (!AppInterface.Connected) { ESP_LOGI("INIT","b5 usb"); }
    ResetTraceMark(RESET_TRACE_SITE_USB, TimeFromBoot());
    AppUSBInit(); AppUSBStartTask();

    // Seed PRNG with hardware RNG for CSMA backoff randomisation.
    SeedRand(esp_random());

if (!AppInterface.Connected) { ESP_LOGI("INIT","b6 rs485"); }
    ResetTraceMark(RESET_TRACE_SITE_RS485, TimeFromBoot());
    SetupRS485();
if (!AppInterface.Connected) { ESP_LOGI("INIT","b7 pwm"); }
    ResetTraceMark(RESET_TRACE_SITE_PWM, TimeFromBoot());
    SetupFanPWM();
if (!AppInterface.Connected) { ESP_LOGI("INIT","b8 imu"); }
    ResetTraceMark(RESET_TRACE_SITE_IMU, TimeFromBoot());
    InitLSM6DS3();
LED.Setup();

    PinHigh(LED_NOTIFICATION_PIN);
    PinModeInput(LED_NOTIFICATION_PIN);

    // Bring the LED button up on the value the block carries now (its volatile default after a
    // boot - the field is a trigger, not a persistent one) so the pin matches the field from the
    // start. This is the block's own bring-up, alongside the module setups above rather than a
    // generic re-application of the fields the recall restored.
    OnLEDStateChange(StaticBlockRegistry[0], 3, (const void *)&StaticVol.LedButton.LEDState, sizeof(bool));

    // The USB-less BLE reset: GPIO8 as an input with the pull-up, sampled from the main loop below.
    // Its first sample is the boot level, so a contact held across a reset is not read as a hold.
    BleResetInit();

    // Restored net-ID (LoadAllBackups), or a random one: 0 and 0x3F are not allowed.
    if (DeviceStatus.NetId == 0 || DeviceStatus.NetId >= 0x3F)
    {
        DeviceStatus.NetId = (uint8_t)(1 + (RawRand() % 61));
    }
    if (!AppInterface.Connected)
        ESP_LOGI("INIT", "core net ID = %u", (unsigned)DeviceStatus.NetId);

    // The Tamu is always the core: its address is NetID.1 (no discovery needed, no button
    // check). Node addresses are MakeId(NetId, shortID) so id_src/id_tgt comparisons and
    // routing are net-qualified.
    DeviceStatus.ShortAddress = MakeId(DeviceStatus.NetId, 1);

    // Core discover (docs, "Core functions"): broadcast to all cores (3F.1) from NetID.1. A
    // response carrying a MATCHING net within 500 ms means this net is claimed twice on the
    // bus -> normal boot is aborted (issue logged; the main loop blinks the error LED) while
    // the core stays reachable via the app link to change the net-ID. The net is settled before
    // anything is pushed onto it.
    // The net settle below is the last long step before the loop: a reset here means the core never
    // reached its main loop (a net collision keeps it here for the whole 500 ms window).
    ResetTraceMark(RESET_TRACE_SITE_NET, TimeFromBoot());
    PacketFrame Cd;
    PacketConstruct(&Cd, ADDR_ALL_CORES,
                    MakeService(ServiceType::Device, 0x10),
                    NextSystemTrid(ServiceType::Device),
                    FLAG_REQACK | FLAG_START | FLAG_STOP,
                    (const uint8_t *)&GetSerialNumber(), sizeof(SerialNumber));
    SendAndVerifyPacket(Cd);

    uint32_t CdEnd = TimeFromBoot() + 500; // docs: responses expected within 500 ms
    while ((int32_t)(TimeFromBoot() - CdEnd) < 0)
    {
        ProcessBus();
        Sleep(10);
    }
    if (CoreCollisionFlag() && !AppInterface.Connected)
        ESP_LOGE("CORE", "Net-ID %u collides with another core - normal boot aborted",
                 (unsigned)DeviceStatus.NetId);

    // Re-register the provider side of any restored requester subscriptions now that the net is
    // settled and we have our bus address (the provider table is non-persistent per the docs).
    Subscriptions.ReRegister();

    // ---- scripts last -------------------------------------------------------------------------
    // Owner rule (2026-12-11): "the static things have to load always first, scripts go last".
    // Every static thing a script can reach is in place by now - the register recalled from `.SV`
    // (LoadAllBackups), the files, the render stacks from their `.RD_XX` files, the panel layouts,
    // and the subscription tables just re-registered - so a run-on-load script's first write cannot
    // meet a stack that is still on its way in. This order is the fix for the xmas clock's fault 11
    // (LINK at instruction 117): its first `@r0.16.0 = c` ran before the buffer it edits existed.
    // A refused write still faults the slot and the fault stays visible - this order keeps a good
    // script from faulting on a boot; it does not swallow one that would.
    ResetTraceMark(RESET_TRACE_SITE_SCRIPT, TimeFromBoot());
    ScriptMgmt.BootLoad();     // loads the SCR_XXX files flagged load-on-boot into their declared slots

    // The SNDB lists the net's devices only: local devices with net 0, other cores with
    // their NetID.1. The core does not store itself - the app models the connected core as
    // id 1 - and the Discover handler ignores a request carrying our own serial, so a stray
    // self-discover cannot mint a bogus device ID.

    // Boot announcement (code 0): an informational log, not an error.
    ReportLog(MakeLog(false, (uint16_t)ServiceType::Device, 0, 0), PRIORITY_LOG);

    static bool IdentifyPrev = false;
    while (1)
    {
        int64_t LoopStart = esp_timer_get_time();
        // The breadcrumb this loop writes (card t_f77e3134): a reset leaves the last phase that
        // marked itself, so the next boot names where it happened instead of "somewhere at runtime".
        // Five marks per pass, two RTC stores each.
        ResetTraceMark(RESET_TRACE_SITE_LOOP_TOP, (uint32_t)(LoopStart / 1000));
        // Net-ID collision (Core-discover): blink the error LED slowly (~1 Hz) until
        // the net is changed. Takes priority over identify and the LED-button state.
        if (CoreCollisionFlag())
        {
            PinModeOutput(LED_NOTIFICATION_PIN);
            gpio_set_level(LED_NOTIFICATION_PIN, ((DeviceStatus.UptimeMs / 500) & 1) ? 1 : 0);
            IdentifyPrev = false; // keep the identify restore logic in sync
        }
        else
        {
        // Identify (Device CID 2): blink the notification LED fast (~5 Hz) while a
        // host asks us to identify ourselves, then re-apply the LED-button state.
        bool Ident = DeviceIdentifyActive(DeviceStatus.UptimeMs);
        if (Ident != IdentifyPrev)
        {
            if (Ident)
                PinModeOutput(LED_NOTIFICATION_PIN);
            else
                OnLEDStateChange(StaticBlockRegistry[0], 3, (const void *)&StaticVol.LedButton.LEDState, sizeof(bool));
            IdentifyPrev = Ident;
        }
        if (Ident)
            gpio_set_level(LED_NOTIFICATION_PIN, ((DeviceStatus.UptimeMs / 100) & 1) ? 1 : 0);
        }

        ProcessBus();
        ResetTraceMark(RESET_TRACE_SITE_LOOP_BUS, TimeFromBoot());
        Subscriptions.Tick(DeviceStatus.UptimeMs); // periodic provider triggers (docs: checked from the main loop)
        ScriptMgmt.Tick(DeviceStatus.UptimeMs);    // one dispatch per active slot, in slot order
#ifdef TYPE_CORE
        DeviceSvc.PollBootloaderPassthrough();    // settles a bootloader passthrough (CIDs 0x20-0x22)
#endif
        AppInterface.Pump();
        BleSettingsSync(); // the BLE Settings block's read-only fields follow the radio
#ifdef USE_WIFI_SETTINGS
        WifiSettingsSync(); // the WiFi Settings block's State/IP follow its configuration (no radio)
#endif
        ResetTraceMark(RESET_TRACE_SITE_LOOP_INPUT, TimeFromBoot());
        ButtonUpdate();
        // The GPIO8 BLE reset: one sample of its input per pass, the LED it owns while a sequence
        // runs, and the stack restart / bond clear when a threshold is crossed. After ButtonUpdate so
        // the button's report and the sequencer's ownership are decided in the same pass.
        BleResetService();

        // Sample the IMU at its configured output data rate instead of every loop
        // (the sensor registers only change at ODR, so faster reads are wasted bus time).
        {
            // The ODR period table lives with the block (Blocks/AccGyr.h, AccGyrOdrPeriodMs): the
            // attitude estimator integrates over the same period, so one table decides both how
            // often a sample is read and how long the filter thinks it took.
            static uint32_t LastImuMs = 0;
            uint8_t Odr = StaticPer.Accgyr.SamplingRate < 8 ? StaticPer.Accgyr.SamplingRate : 3;
            if (DeviceStatus.UptimeMs - LastImuMs >= AccGyrOdrPeriodMs[Odr]) {
                LastImuMs = DeviceStatus.UptimeMs;
                ReadIMUData();
            }
        }

        // Render the render buffer each display names (Vysi1Display, driven by the LEDDisplay
        // static block's Brightness/Offset/Render Buffer Index fields) and send both LED strips
        // (pins 0,3) IN PARALLEL. Each display measures its own Refresh Rate, over the frames it
        // actually writes - the block owns that arithmetic now (Blocks/Vysi1Draw.h).
        //
        // A flash session HOLDS the frame (card t_ad936ecc). The WS2812 output is bit-banged
        // inside a critical section, so a frame masks interrupts for its whole length and that
        // pass is the quantum of every ladder round trip (2 x 11.647 ms per DAS request while the
        // wire is 0.23 ms - measured, t_76e9d2f3). While DeviceSvc reports a session, nothing is
        // rendered and nothing is latched: the strip keeps the last frame it was given - no blank,
        // no dim, no power change - and the pass answers the ladder in its own time. The session
        // is entered by the first ANSWERED ladder command and left on the jump or after
        // KPtSessionIdleMs without an answered one (Core/Services/Device.h); the first pass after
        // that renders the CURRENT state, so a buffer the session changed is applied then, never
        // replayed.
        ResetTraceMark(RESET_TRACE_SITE_LOOP_DISPLAY, TimeFromBoot());
        if (!DeviceSvc.BootloaderSessionActive())
        {
        Display1.Render();
        Display2.Render();
        // The pixel count comes from each panel's own layout file (highest LED index it carries,
        // + 1) and each panel's arrays are sized from it, so the two counts are independent: a 16x16
        // panel on Display1 does not enlarge Display2's RAM or its send. Both strips share one bit
        // timeline, so the frame lasts as long as the LONGER chain and the shorter one is fed black
        // past its own last pixel (it has no buffer there to read - the driver takes both lengths).
        // No map, no frame: a panel whose layout file was not loaded (LedCount 0, no arrays) is not
        // driven at all. A strip that was never latched - a fresh board, or one whose layout could
        // not be loaded - therefore stays dark instead of showing a frame built from nothing.
        ResetTraceMark(RESET_TRACE_SITE_LOOP_SEND, TimeFromBoot());
        if (Display1.LedCount > 0 || Display2.LedCount > 0)
            LED.SendParallel(Display1.Buffer, Display1.LedCount, Display2.Buffer, Display2.LedCount);
        }

        // Poll the bus again after the LED bit-bang (which masks interrupts for ~6 ms):
        // it halves the worst-case request->handler latency, which is the dominant term in
        // the TimeSync round-trip asymmetry (the node's clock accuracy).
        ResetTraceMark(RESET_TRACE_SITE_LOOP_TAIL, TimeFromBoot());
        ProcessBus();

        Sleep(2); // short heartbeat: BLE request/response latency scales with this loop period
        TimeUpdate();
        // RAW time: the schedule must not be affected by a clock correction (see Tick).
        CoreTimeSync.Tick(TimeFromBoot()); // core syncs ITSELF to the reference core
    }
}

extern "C"
{
    // FreeRTOS entry point: spawns the application task.
    void app_main(void)
    {
        // Why this boot happened, before anything else can reset again (card t_f77e3134). The RTC
        // record is shifted here - not in ApplicationTask - so the re-arm and the task creation
        // below are inside the breadcrumb too, and so a reset during the IDF startup is still
        // visible as "no new boot was counted".
        ResetTraceBegin((uint32_t)esp_reset_reason());
        ResetTraceMark(RESET_TRACE_SITE_BOOT_REARM, TimeFromBoot());

        // Core bootloader (B1, Docs/Services/Bootloader.md): re-arm the factory slot so the
        // bootloader runs first on the next reset and can catch the button; it boots this app
        // again when the button is released. Updates only ever write ota_0, so the factory
        // bootloader stays reachable even if this image is broken.
        const esp_partition_t *Factory = esp_partition_find_first(
            ESP_PARTITION_TYPE_APP, ESP_PARTITION_SUBTYPE_APP_FACTORY, nullptr);
        if (Factory != nullptr) {
            // A failed re-arm leaves the next reset booting THIS app instead of the bootloader,
            // so the button-catch path is unreachable and an update can strand the device. Report
            // it rather than discarding the esp_err_t.
            esp_err_t ArmErr = esp_ota_set_boot_partition(Factory);
            if (ArmErr != ESP_OK)
                ESP_LOGE("BOOT", "factory boot re-arm failed: %d", (int)ArmErr);
            // Nothing else is cleared here: the boot decision used to read a flag this path had to
            // erase on every boot, and the enter-bootloader request now dies with the reset that
            // carried it (Core/Functions/BootHandoff.h), so there is no leftover to clear.
        }

        // 16 KB: LoadAllBackups places a MEMORY_BACKUP_CAP-sized buffer on this stack and
        // ProcessBus dispatches full request/response chains recursively beneath it.
        ResetTraceMark(RESET_TRACE_SITE_TASK_START, TimeFromBoot());
        xTaskCreate(ApplicationTask, "app_task", 16384, NULL, 5, NULL);
    };
}
