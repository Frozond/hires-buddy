# HiRes Buddy

LDAC and aptX HD Bluetooth audio output for macOS.

macOS only sends audio to Bluetooth headphones as SBC or AAC. This project streams any app's audio
to LDAC or aptX HD headphones from a menu bar app — a thing macOS itself can't do.

**Status: stage 2 in progress — menu bar app with Auto quality, rate following and aptX HD.**
`HiRes Buddy.app` lives in the menu bar: a «Hi-Res» toggle sends everything the Mac plays to the selected
headphones over LDAC or aptX HD, at the rate the player sets (LDAC 44.1–96 kHz, aptX HD 44.1/48 kHz); LDAC
quality is 990/660/330 kbps or «Авто» and switches on the fly, the panel shows the stream stats (codec,
rate, bitrate, packets, drops, uptime, buffer); see [Codecs, quality, sample rate](#codecs-quality-sample-rate).
Switching off (or quitting) hands the headphones back to macOS (AAC/SBC) and puts the previous output back.
Tested on Sony WH-1000XM4 (LDAC), macOS 15 / Apple Silicon; aptX HD awaits its first hardware check. Design:
[`docs/superpowers/specs/2026-10-16-hires-buddy-design.md`](docs/superpowers/specs/2026-10-16-hires-buddy-design.md).

## Build and run

Requires Xcode (Swift 6.1) and the BlackHole submodule (`git submodule update --init`).

```sh
driver/build.sh                 # the "HiRes Buddy" virtual audio device → driver/build/HiResBuddy.driver
scripts/bundle.sh               # swift build -c release → build/HiResBuddy.app (helper + driver inside)
open build/HiResBuddy.app
```

The driver can be installed from the app ("Установить драйвер…", asks for the administrator
password) or by hand: `sudo driver/install.sh` (root cannot read `~/Downloads`/`~/Desktop`/`~/Documents`
— if the checkout is there, copy `driver/install.sh` and `driver/build/` to `/tmp` first).
`driver/uninstall.sh` removes it.

First launch asks for Bluetooth access; the first switch-on asks for Microphone access — the app
reads system audio from the virtual device's input, which macOS counts as microphone use (without it
the stream is silence). Logs: `log show --predicate 'subsystem == "HiResBuddy"' --last 10m`.

Using it: pair and connect the headphones in macOS, open the panel, pick them, flip the toggle. The
headphones disconnect and reconnect once (the takeover), then the default output is "HiRes Buddy"
and any app plays through LDAC; the Mac's volume keys keep working.

## Codecs, quality, sample rate

- **Codec.** LDAC (Sony, 44.1–96 kHz, 990/660/330 kbps) or aptX HD (Qualcomm, 24-bit, 44.1/48 kHz,
  constant 576 kbps at 48 kHz). Which ones the headphones offer is learned from the first stream (the
  session logs every endpoint's codec from GET_ALL_CAPABILITIES / GET_CAPABILITIES) and remembered per headphones; the list shows
  it («WH-1000XM4 — LDAC»). The default is LDAC when the headphones have it, else aptX HD; on headphones
  never streamed to the first try is LDAC, and if they turn out to have aptX HD only the app retries with
  aptX HD by itself (the headphones go back to macOS for a moment in between: the failed try returns
  them). The «LDAC | aptX HD» picker appears only for headphones that offer both; the choice is remembered
  per headphones. Switching it while streaming renegotiates the stream on the same link (AVDTP CLOSE, then
  a new SET_CONFIGURATION / OPEN / START) — the headphones stay with HiRes Buddy, a short gap in the sound.
  The status line shows «aptX HD · 48 kHz · 576 kbps» / «LDAC · 96 kHz · 990 kbps».
- **Quality (LDAC only).** 990/660/330 kbps or «Авто» (the default on a fresh install): Auto runs Sony's
  LDAC ABR (libldac's `ldac_ABR_Proc`, the algorithm Android uses), fed every 100 ms with a transmit-queue
  depth built from our own link evidence (packets overdue in the send queue, the socket backlog, refused
  writes, pacer drops, and the headphones' Delay Reports when they send them). It starts at 990 and moves
  along libldac's ladder 990 → 660 → 492 → 396 → 330 (492/396 are ABR-only steps; the panel's caption
  shows them) — down at once when the queue backs up, back up one step after a few clean seconds. After a
  drop (the sender stalled and its backlog was thrown away) Auto stays at least one step below the quality
  that dropped for 60 s. When ABR cannot be set up, a simpler controller (step down on backlog/drops, up
  after a quiet minute) runs instead. The labels follow the stream's rate (909/606/303 at 44.1/88.2 kHz).
  aptX HD has no quality levels: the picker is hidden and the saved Авто is kept for LDAC.
- **Sample rate.** The stream follows the rate the player sets on the "HiRes Buddy" device (VOX, Audirvana,
  Music with lossless switch it per track): LDAC renegotiates to 44.1/48/88.2/96 kHz (AVDTP RECONFIGURE,
  or CLOSE and renegotiate when the headphones refuse it); above 96 kHz the device is set to 96 kHz. aptX HD
  runs at 44.1/48 kHz only: an 88.2/96 kHz source sets the device back to 48 kHz (macOS resamples) and the
  stream stays at 48 kHz; a 44.1 ↔ 48 kHz change closes and renegotiates the stream (no RECONFIGURE).
- **Stats.** «Провалы» counts pacer drops (the sender stalled); «Выброшено» is the audio lost to the
  listener — the queue thrown away at a drop, a rate/codec switch or a resume, or trimmed by its cap — not
  what was drained while the headphones had paused the stream themselves (nothing plays then anyway).

CLI: `hiresbuddy-cli play|system --codec ldac|aptxhd` (default `ldac`; `--quality` is LDAC's; `play`
refuses an 88.2/96 kHz file with aptX HD — there is no resampler).

If the sink rejects the setup, the session renegotiates by itself. After switching off, the headphones
take a few seconds to come back to macOS; the panel shows "Возвращаю наушники системе…" meanwhile, and
Quit waits for it (pressing «Выход» again quits at once). If the headphones go away by themselves
(switched off, out of range), the panel says «Наушники отключились», the output goes back at once and
nothing tries to page them.

## Release notes / migration

- **Stage 1 → stage 2: the quality setting.** Stage 1 saved a manual quality (`defaultQuality`); stage 2
  adds «Авто» and makes it the default for new installs. An existing stage-1 choice is kept as that manual
  quality (not switched to Auto); pick «Авто» in the panel to try it.
- **Codec cache.** Codecs are now remembered per headphones (`codecCaps.<addr>`); the stage-1 LDAC cache
  (`ldacRates.<addr>`) is still read for the list. A stream's start replaces the cache with what it found
  when every endpoint answered; later renegotiations (rate change, codec switch) only add to it.
- **Transport helper.** `hiresbuddy-transport` now sends the channel's MTU with the socket; the app reads
  an older helper's message as "MTU unknown" (packets keep the 679-byte size). Rebuild the bundle
  (`scripts/bundle.sh`) so app and helper match.

## Known issues

- **About 0.5 s of added latency.** The streamer pre-rolls 0.5 s of audio before the first packet
  (0.25 s is sent at once as the headphones' cushion, 0.25 s stays queued to absorb jitter). Fine for
  music, noticeable for video and games.
- **Any SCO on the headphones kills the stream.** A call, Siri, or any app opening the headphones'
  microphone switches them to the hands-free profile; A2DP (and with it the LDAC stream) ends.
- **Radio stutter at 990 kbps.** HQ needs a clean 2.4 GHz channel and short range; with Wi-Fi traffic or
  a body in the way, 660 kbps (the default) is the stable choice.
- **One glitch 10–20 s into a stream.** `bluetoothd` retries its own A2DP connection and the headphones
  reject it; there may be one short dropout when that happens.
- **Microphone permission is asked again after each rebuild.** The bundle is ad-hoc signed, so TCC sees
  a new code hash (cdhash) every build; grant it again (or reset with `tccutil reset Microphone`).
- **No driver uninstall in the app.** Use `sudo driver/uninstall.sh`.
- **Recovery after a crash.** If the app dies mid-stream, the default output stays "HiRes Buddy"
  (silence) and the headphones stay away from macOS. Relaunch the app: it puts the previous output back
  (it is remembered in the app's defaults). If A2DP does not come back to the headphones, power-cycle
  them (or disconnect/reconnect them in the Bluetooth menu).

- **Codec support is learned, not probed.** The app never queries headphones it is not streaming to; the
  list shows «LDAC не проверено» until the first stream. A stream remembers the codecs it saw; one whose
  free endpoints have neither LDAC nor aptX HD says «Наушники не поддерживают Hi-Res кодеки» and the panel
  keeps that as a hint, but the toggle stays available for a retry. When every endpoint is busy (e.g.
  another host), nothing is remembered. Every stream asks all free endpoints for their codecs before
  configuring one (one extra round trip each), so what is remembered is the headphones' whole offer. An
  endpoint that refuses or does not answer is skipped (the stream still starts on a fitting one); such a
  discovery only adds to what is remembered.
- **aptX HD is not yet confirmed on hardware.** The encoder matches FFmpeg bit for bit and the negotiation
  follows bluez/Android; the first check is HUAWEI FreeBuds Pro 4 (whether they offer aptX HD to a Mac at
  all is part of the check).

`hiresbuddy-cli` (`swift run hiresbuddy-cli probe | play <wav> | system`) is the command-line
equivalent, used for hardware testing. **Do not run `probe` while macOS is playing to (owns A2DP on) the
headphones:** opening the AVDTP signaling channel next to macOS's own makes the headphones drop the
Bluetooth link about 5 s later, and they do not reconnect by themselves.

## Capturing a dump for a bug report

```
scripts/hci-capture.sh -d 120 -o ~/Desktop/bt
python3 scripts/hci-report.py ~/Desktop/bt/bt-*.log
```

The script records the `bluetoothd` and app logs; the report shows macOS's own repeated AVDTP
connections, ACL drops, Auto-quality steps and other devices' audio during the stream. Details and
what to attach to a bug report: [docs/measurements/README.md](docs/measurements/README.md).

## The original prototype

`player/ldacplay` streams a WAV/FLAC file to the headphones over LDAC at 44.1–96 kHz:

```sh
cd player
L=../third_party/libldac
clang -O2 -fobjc-arc -I$L/inc -I$L/src ldacplay.m $L/src/ldaclib.c $L/src/ldacBT.c \
  -framework Foundation -framework IOBluetooth -framework CoreBluetooth \
  -Wl,-sectcreate,__TEXT,__info_plist,../spike/Info.plist -o ldacplay

# headphone address: System Information → Bluetooth
LDAC_ADDR=00-11-22-33-44-55 LDAC_Q=sq ./play.sh "/path/to/track.flac"
```

`LDAC_Q` is `hq` (990/909 kbps), `sq` (660/606) or `mq` (330/303).

## How it works (the non-obvious parts)

- **AVDTP from user space.** The player opens L2CAP PSM 0x19 to the headphones, does
  DISCOVER / GET_CAPABILITIES / SET_CONFIGURATION (Sony vendor codec `0x012D:0x00AA`) / OPEN /
  START, and writes RTP packets with `libldac` frames. `bluetoothd` neither blocks nor helps.
- **The public `IOBluetoothL2CAPChannel` is broken for this.** On an already-connected device it
  opens the channel and immediately closes it (`CBClassicPeer` keeps channels in a weak hash table
  and has no connect callback set, so the `CBL2CAPChannel` is deallocated on arrival). The working
  path is the private CoreBluetooth API: `[[device classicPeer] setConnectL2CAPCallback:]` then
  `[peer openL2CAPChannel:0x19]`. The resulting `CBL2CAPChannel` exposes a `SOCK_STREAM` socket;
  one `write()` per L2CAP SDU is what the sink expects.
- **One channel per PSM per process.** `bluetoothd` refuses a second channel on the same PSM from the
  same XPC session, so the AVDTP transport channel is opened by a helper process and handed over
  with `SCM_RIGHTS`.
- **Taking A2DP from macOS.** Drop the baseband link, then request the L2CAP channel while the link
  is down: `bluetoothd` brings the ACL up and sends our connect request before its own A2DP logic
  runs. It retries its A2DP every ~10 s; the sink rejects it, and the stray reject on our signaling
  channel is ignored.

Tested only on WH-1000XM4 (LDAC). Other LDAC headphones should negotiate the same way; aptX HD
(Qualcomm vendor codec `0x00D7:0x0024`, no media payload header — codewords straight after the RTP header)
awaits its first hardware check — reports welcome.

## Layout

- `Sources/HiResBuddy/` — the menu bar app (SwiftUI `MenuBarExtra`); `Sources/HiResBuddyCore/` — session
  controller, streamer, capture, device switching, headphone discovery; `Sources/BTStream/` — AVDTP
  session and L2CAP (Objective-C); `Sources/hiresbuddy-transport/` — the transport-channel helper;
  `Sources/LDACEncoder/` — Swift wrapper over libldac; `Sources/AptXEncoder/` — aptX HD encoder;
  `Sources/hiresbuddy-cli/` — the CLI.
- `driver/` — the "HiRes Buddy" virtual audio device (BlackHole fork) build/install scripts.
- `scripts/bundle.sh` — assembles `build/HiResBuddy.app`; `scripts/hci-capture.sh`, `scripts/hci-report.py` — measurement tooling (tests: `scripts/test-tools.sh`).
- `player/`, `spike/` — the original prototype and probes.
- `third_party/libldac/` — Sony's LDAC encoder from AOSP, Apache 2.0, vendored unchanged.
- `third_party/ffmpeg-aptx/` — FFmpeg's aptX / aptX HD encoder (`aptx.c`, `aptx.h`, `aptxenc.c`), LGPL-2.1+,
  vendored unchanged; `Sources/CAptX/` builds it against a small libavcodec stand-in, `Sources/AptXEncoder/`
  wraps it in Swift.
- `docs/superpowers/specs/` — design.

## License

GPL-3.0 (see `LICENSE`). The virtual audio device is a fork of
[BlackHole](https://github.com/ExistentialAudio/BlackHole) (GPL-3.0); `third_party/libldac` is
Apache-2.0 and keeps its own `LICENSE`/`NOTICE`; `third_party/ffmpeg-aptx` is LGPL-2.1-or-later
(`LICENSE.LGPL`).

This project uses private CoreBluetooth API and may break with any macOS update.
