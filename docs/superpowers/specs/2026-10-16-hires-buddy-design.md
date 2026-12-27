# HiRes Buddy — design

Date: 2026-10-16. Status: the original idea, mostly implemented (stages 1–2). Where it differs from the code, the code is right.

## Why

macOS sends sound to Bluetooth headphones only as SBC or AAC. Headphones with LDAC (Sony WH-1000XM4 and others) run in AAC on a Mac. The user wants to listen to music from the Mac in LDAC (and aptX HD, if the headphones support it) from any player, with quality switching on the fly and a visible stream status.

Proven by experiment (2026-10-16, macOS 15.7.4, Apple Silicon, WH-1000XM4): an ordinary app can open AVDTP channels to the headphones, agree on LDAC and stream sound. The prototype is `player/ldacplay.m`. This document describes turning the prototype into a permanent program.

## What it is

A menu bar app in the spirit of AirBuddy. A headphones icon; clicking it opens a panel. The main action is a single "Hi-Res (LDAC)" toggle for the headphones, available from the menu bar (and from Control Center where the OS allows it).

When LDAC is on, an output device called "<Headphone name> (LDAC)" appears in the system. Any player (VOX, Spotify, a browser) plays into it, the app encodes the sound to LDAC and sends it to the headphones. The user doesn't change their players.

## Goals

1. Sound from any Mac app to the headphones over LDAC, lossless up to the encoder.
2. Switching LDAC quality (990 / 660 / 330 / Auto) on the fly, without a break in the sound, so that one can listen closely to the same passage.
3. The panel's first screen is the stream status for debugging: codec, sample rate, bitrate, packets, drops, uptime.
4. Any headphones with LDAC; aptX HD as the second codec.
5. The Mac's volume keys work.

## Non-goals (for now)

- ANC, equalizer and other proprietary settings from Sony or anyone else.
- Microphone / calls over LDAC. HFP stays with the system as is.
- Support for Intel Macs and macOS < 15 (not tested; may work).
- Link quality statistics (RSSI, retransmissions): a separate section later, once the stream is stable.
- Volume buttons on the headphones (AVRCP): second stage.

## Anti-goals

- The app must not leave the headphones in a "half-dead" state (HFP without A2DP) after LDAC is switched off or the app quits: switching off must bring the system A2DP back (dropping and restoring the baseband connection is enough).
- It must not break the headphones' work with a phone or other devices.
- No resampling or sound processing except applying the system volume and downsampling >96 kHz (LDAC's limit).

## How it works

### Components

```
┌─────────────────────┐   PCM (CoreAudio)   ┌──────────────────┐   L2CAP   ┌────────────┐
│ Virtual audio       │ ───────────────────▶│ HiRes Buddy.app  │ ─────────▶│ Headphones │
│ device              │                     │ menubar+streamer │           │ (LDAC)     │
│ (BlackHole, driver) │                     │ + helper process │           └────────────┘
└─────────────────────┘                     └──────────────────┘
```

1. **Virtual audio device.** A fork of BlackHole (GPL-3; personal use). Built as a separate HAL driver with its own name and bundle id, 2 channels, 24-bit/float32, sample rates 44.1/48/88.2/96 kHz, with volume control. Installed into `/Library/Audio/Plug-Ins/HAL/` (once, with a password prompt through the app). The device's name in the system: "<Headphone name> (LDAC)"; if the name can't be changed dynamically in the HAL, "HiRes Buddy (LDAC)".
2. **Streamer** (inside the .app, Swift + an ObjC bridge to the existing code): reads PCM from the virtual device (BlackHole's CoreAudio input side), applies the device's volume, encodes with libldac, packs RTP, writes to the L2CAP transport socket. The AVDTP logic (DISCOVER → GET_CAP → SET_CONF → OPEN → START, SUSPEND/CLOSE) is ported from `ldacplay.m`.
3. **Helper process** `hiresbuddy-transport` (inside the bundle): opens the second L2CAP channel on PSM 0x19 (the transport) and passes the socket to the app over a unix socket + SCM_RIGHTS. Needed because bluetoothd gives one XPC session one channel per PSM.
4. **Panel** (SwiftUI, `MenuBarExtra`).

### Key mechanisms (already proven in the prototype — don't reinvent)

- Opening L2CAP on an already connected device: **only** through the private `CBClassicPeer`: `[[dev classicPeer] setConnectL2CAPCallback:^(CBL2CAPChannel *ch, long code)]` + `[peer openL2CAPChannel:0x19]`. On a connected device the public `IOBluetoothL2CAPChannel` opens the channel and immediately closes it (see the comments in `player/ldacplay.m`).
- `CBL2CAPChannel` has `_socketFD` (SOCK_STREAM). Each `write()` = one L2CAP SDU, which is exactly how the headphones accept RTP packets, but only while the socket is empty: `bluetoothd` takes up to the MTU at a time and would cut waiting packets in the wrong places (found 2026-12-27; `TransportWriter` keeps at most one in it).
- Taking A2DP over from macOS: `closeConnection` on the device, then `openL2CAPChannel:` right away — bluetoothd brings the ACL up and sends our connect first, before its own A2DP. If the first attempt gives 704/454, retry every 2 s up to 8 times.
- During the stream bluetoothd tries to bring up its own A2DP about every 10 s; the headphones refuse it, but the reply may land in our signaling channel — ignore it, don't break the stream.
- Info.plist must contain `NSBluetoothAlwaysUsageDescription`.

### Stream, quality and Auto

- Encoder: libldac (AOSP, Apache 2.0), `ldacBT_init_handle_encode(mtu=679, eqmid, STEREO, fmt, sf)`. Switching 990/660/330 is `ldacBT_set_eqmid`, on the fly, without interrupting the stream.
- **Auto**: starts at HQ (990). The sign of a drop is the socket overflowing (`write` blocks/EAGAIN for longer than N ms) or the queue growing; 3 drops in 10 s → one step down. 60 s without drops → one step up. The current bitrate is visible in the panel.
- Buffer lead: 250 ms.
- **The sample rate follows the source**: the virtual device's rate = whatever the player (or the system) set; the streamer agrees on the same rate with the headphones (44.1/48/88.2/96). A rate change = re-initializing the encoder and reconfiguring AVDTP (a short pause, acceptable). Above 96 kHz, the system downsamples to 96.
- **aptX HD**: the `aptx_hd` encoder from FFmpeg (libavcodec, LGPL). Chosen if the headphones announced the Qualcomm vendor codec (vendor 0x00D7, codec 0x0024) and the user picked it. Not tested on the XM4 (no support). Implemented after LDAC.

### Panel

First screen (stream status):
- Headphones: name, connected or not, battery level (if available through IOBluetooth battery or AVRCP — otherwise don't show it).
- LDAC: on/off toggle.
- Codec and mode: "LDAC · 96 kHz · 990 kbps" / "AAC (system)".
- Quality: a 990 / 660 / 330 / Auto segmented control.
- Session statistics: packets, drops (switches down), uptime, current buffer delay.
- Device choice: a list of paired headphones with LDAC/aptX HD.

Settings (second tab/window): automatic takeover on connection, default quality, launch at login, installing/removing the driver.

### Volume

The Mac's keys change the virtual device's volume; the streamer reads it and applies it before the encoder (float, 24-bit — no audible loss). The headphones' buttons are second stage (AVRCP, PSM 0x17; the risk is that bluetoothd won't give up the channel).

### Switching off / quitting

LDAC off: SUSPEND+CLOSE AVDTP, close the channels, `closeConnection` + let the system reconnect (or `openConnection`) — macOS brings AAC up by itself. Put the previous output device back. Quitting the app does the same.

## Limitations

- Private CoreBluetooth API; may break with a macOS update. The app must say "couldn't open the channel" explicitly, with a code, and not hang.
- No App Store, no notarization — a local build with an ad-hoc signature.
- GPL for the driver (BlackHole) — acceptable for personal use; take it into account when publishing.

## What I decided (open to challenge)

- The virtual device is always present in the system under the fixed name "HiRes Buddy" (BlackHole is a static HAL plug-in; appearing/renaming dynamically is a separate project).
- The sample rate changes only when the player itself switches the device's nominal sample rate (VOX, Audirvana). A change = CLOSE → a new handshake, a pause of ~2 s, acceptable. Sources without rate control (Spotify, a browser) are resampled by macOS to the current rate. AVDTP RECONFIGURE without a break is an optional spike on the XM4.
- SCO (a call, FaceTime, Siri) during LDAC: SUSPEND on the SCO-open event, START on SCO-close; Auto mode is off for that interval.
- aptX HD is tested on HUAWEI FreeBuds Pro 4 (the user has them), if they announce the Qualcomm codec in GET_CAP; if not, aptX HD stays behind a flag, with no guarantee.

- Swift + SwiftUI for the UI, ObjC for Bluetooth/the encoder. An Xcode project, not SPM-only (a bundle with the helper and the driver is needed).
- BlackHole as the driver's base, rather than writing a HAL driver from scratch.
- A helper process for the transport channel (rather than trying a second XPC session in one process).
- Auto mode driven by how full the socket is, not by RSSI (RSSI doesn't show losses on the link).

## What is left to the builder

- The Xcode project's structure, target naming.
- How to read PCM from BlackHole (AudioUnit HAL input vs. AudioDeviceIOProc).
- The exact Auto mode thresholds.
- The format for storing settings (UserDefaults).

## Stages

1. The streamer as a library + CLI (ported from `ldacplay.m`, tests on the XM4).
2. The driver (a BlackHole fork) + reading PCM → streamer. Sound from VOX in LDAC.
3. Menubar panel: toggle, quality, status.
4. Auto mode, following the sample rate, volume.
5. Multiple devices, aptX HD.
6. AVRCP volume, link statistics.
7. A widget/button in Control Center. On macOS 15 third-party controls in Control Center aren't available; they are from macOS 26 (WidgetKit controls). Until then, only the menu bar icon and a global hotkey.
