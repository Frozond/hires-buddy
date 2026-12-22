# HiRes Buddy

A macOS menu bar app that streams the Mac's sound to Bluetooth headphones over LDAC or aptX HD. Swift, with Objective-C for Bluetooth and C for the codecs.

- `ARCHITECTURE.md` shows where things live and how the sound flows. Open it before searching for code.
- `GLOSSARY.md` defines the words for Auto's quality rules (collapse, ceiling, hold, retired). Open it before naming or describing anything there.

## Commands

- Build: `swift build -c release`
- Test: `swift test --skip testSwitchToCurrentAndRestoreIsNoop --skip testCaptureDeliversSilenceWhenNothingPlays --skip testPairedA2DPDevicesDoesNotThrow`. Those three use the Mac's real audio and Bluetooth, and macOS ends the whole run if Bluetooth permission is missing.
- Test the scripts: `scripts/test-tools.sh`
- Make the app: `driver/build.sh`, then `scripts/bundle.sh`, which writes `build/HiResBuddy.app`. Only the driver needs the BlackHole submodule, and `driver/build.sh` fetches it.
- Build and start the app: `launch.command`, which can also be double-clicked in Finder. It quits a copy that is already running.
- After changing code that reads bytes from the headphones: `scripts/test-sanitized.sh` and `scripts/fuzz.sh`
- After moving or renaming files: `scripts/check-doc-paths.py`. It fails if this file or `ARCHITECTURE.md` still names an old path. CI runs it too.

## Things to know first

- **Headphones:** opening an AVDTP channel while macOS is playing to the headphones makes them drop the Bluetooth link about 5 seconds later, and they don't reconnect by themselves. Run `hiresbuddy-cli probe` only when macOS isn't playing to them. The app learns codecs from its own streams, so keep `HeadphoneDiscovery.probeLDAC` out of it.
- **Ending a stream:** however it ends, the previous output device comes back, and headphones that are still in range return to macOS. That includes errors, quitting, and the next launch after a crash.
- **Language:** everything is in English: text in the app, code, comments, docs and commit messages.
- **Other people's code:** leave `third_party/` and `driver/BlackHole/` unchanged. Adapt them in `Sources/CLDAC/`, `Sources/CAptX/` and `driver/build.sh`.
- **Driver:** `sudo driver/uninstall.sh` removes it. Installing and removing both restart the Mac's audio service.
- **Bluetooth captures:** stop `scripts/hci-capture.sh` with Ctrl-C or a plain `kill`, so the last log lines are written; `kill -9` leaves its logger running. Give `scripts/hci-report.py` the headphones' address with `--addr`; otherwise it guesses.
- **Pull requests:** open them on the fork with `gh pr create --repo Frozond/hires-buddy`. Without `--repo`, `gh` picks the parent project.
- **Throwaway files:** put them in `.scratch/`, which Git ignores.
