# Architecture

HiRes Buddy adds its own output device to the Mac, takes whatever plays into it, and streams that to Bluetooth headphones in LDAC or aptX HD. Commands are in `AGENTS.md`. The README's "How it works" explains the Bluetooth tricks behind it.

## How the sound flows

1. The driver adds an output device called "HiRes Buddy". What plays into it comes back out on its input side.
2. `AudioCapture` reads that input and hands the samples to `Streamer`.
3. `Streamer` encodes them (`LDACEncoder` or `AptXHDEncoder`), wraps them with `RTPPacketizer` and sends them at the pace `StreamPacer` sets. `TransportWriter` hands them to Bluetooth one at a time, so that each arrives whole, and `TransportWatch` says when the next can go.
4. `HBAVDTPSession` takes the headphones over from macOS and agrees on the codec. The `hiresbuddy-transport` helper opens the channel the audio goes through.

Every 100 ms `Streamer` takes a `LinkSample`. On Auto, `StreamQuality` judges it and moves the encoder to another quality when needed.

`SessionController` runs all of this. Switching on asks for microphone access, makes "HiRes Buddy" the Mac's output and starts the stream; switching off undoes it. `PanelView` shows its state.

## Where to look

| To change | Open |
|---|---|
| The panel's look and text | `Sources/HiResBuddy/PanelView.swift` |
| Switching on and off, errors, giving the headphones back | `Sources/HiResBuddyCore/SessionController.swift` |
| Sending, buffering and the stats | `Sources/HiResBuddyCore/Streamer.swift` |
| Handing packets to Bluetooth whole | `Sources/HiResBuddyCore/TransportWriter.swift` |
| When Auto changes quality | `Sources/HiResBuddyCore/StreamQuality.swift`, fed by `Sources/HiResBuddyCore/ABRQueueDepth.swift` |
| Codecs and the rates they allow | `Sources/HiResBuddyCore/AudioCodec.swift` |
| Capturing the Mac's sound | `Sources/HiResBuddyCore/AudioCapture.swift` |
| Which output device the Mac uses | `Sources/HiResBuddyCore/OutputDeviceSwitcher.swift` |
| The list of headphones | `Sources/HiResBuddyCore/HeadphoneDiscovery.swift` |
| Installing the driver from the app | `Sources/HiResBuddyCore/DriverInstaller.swift`, which runs `driver/install.sh` |
| The conversation with the headphones (AVDTP) | `Sources/BTStream/HBAVDTPSession.m` for the steps, `Sources/BTStream/HBAVDTP.m` for the bytes |
| Opening Bluetooth channels | `Sources/BTStream/HBL2CAPChannel.m`. Apple's private Bluetooth API is used only in this folder |

## What starts where

- The app: `Sources/HiResBuddy/HiResBuddyApp.swift`
- The command line (`probe`, `play`, `system`): `Sources/hiresbuddy-cli/main.swift`
- The transport helper: `Sources/hiresbuddy-transport/main.m`. It's a separate program because macOS lets each one open a single channel of this kind.

## Folders

- `Sources/`: the modules above, plus `Sources/LDACEncoder/` and `Sources/AptXEncoder/` (Swift wrappers) over `Sources/CLDAC/` and `Sources/CAptX/` (which compile the C encoders)
- `Tests/`: one folder for each tested module, `Tests/fake-transport/` (stands in for the helper), `Tests/Fuzz/` and `Tests/Fixtures/`
- `driver/`: builds, installs and removes the output device, which is the BlackHole submodule under another name
- `scripts/`: makes the app, captures and reports Bluetooth logs, runs the sanitizers and fuzzing, checks the paths named here
- `third_party/`: Sony's LDAC encoder and FFmpeg's aptX encoder
- `player/` and `spike/`: the first prototype. The build doesn't use them.
- `docs/measurements/`: how to capture a Bluetooth log, and what is still to check on real headphones
- `docs/superpowers/specs/` and `docs/superpowers/plans/archive/`: the original design and the finished plans
