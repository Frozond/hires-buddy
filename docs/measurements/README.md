# Measurements: Bluetooth capture and report

Use this to answer "where is audio lost?" with data (bluetoothd retries, ACL drops, our own queue)
and to attach evidence to a bug report.

## Capture

```
scripts/hci-capture.sh -d 120 -o ~/Desktop/bt     # 120 s; omit -d to run until Ctrl-C
```

It writes `bt-<timestamp>.log`: the unified log of `bluetoothd` (`com.apple.bluetooth`) and of the app
(`HiResBuddy`), including INFO level (the Auto-quality decisions are INFO). `log` buffers file output, so the last lines appear when the capture is stopped; the script waits 1 s and
interrupts `log` gracefully (Ctrl-C is fine; closing the terminal or `kill` does the same stop). While it
runs, the pid of `log` is in `<dir>/.capture.pid`; if the script itself was killed with SIGKILL, the next
capture into the same directory stops the leftover `log` first. Start it, then start the
stream and reproduce the problem (a glitch 10-20 s in, 990 kbps with interference, etc.).

Optional HCI trace: if `/Applications/PacketLogger.app` exists (Additional Tools for Xcode) the script
prints how to record a `.pklg` next to the log. `tshark` (Wireshark) is needed to read it.

## Report

```
python3 scripts/hci-report.py bt-20261018-120000.log [--addr 38:18:4c:aa:bb:cc]
python3 scripts/hci-report.py bt-20261018-120000.pklg     # needs tshark
```

`--addr` is the headphones' address; without it the most frequent address in the ACL/L2CAP/A2DP/AVDTP
lines is used (marked "inferred"). Lines from another address are marked `[OTHER DEVICE]`.

The timeline is in seconds from the first event. Kinds: `app-*` (our takeover, signaling attempts,
stream start/end), `auto-down/up` (Auto quality), `avdtp-connect/-discover/-state/-result` (bluetoothd
opening its own A2DP connection), `acl-up/down`, `l2cap-up/down`, `sco-hfp`, `a2dp-delay`,
`link-quality` (SNR, retransmissions). The `.pklg` mode prints AVDTP signal ids and L2CAP PSM/CID per packet.

## Stream window

Metrics are counted inside the stream window. Start: an explicit `[app] streaming` line if one exists;
otherwise the last `signaling attempt` / `LDAC endpoint` line of that stream's negotiation, meaning after
its `enable:` / `taking over` and before the first `disable` / `reconnect for system audio` (the report
labels this "stream start (assumed from negotiation)"); otherwise `taking over`, then `enable:`. End: the
first `disable` or `reconnect for system audio` after the start, else the end of the log. `restore: link
down` is an event (`app-restore`), not an end. With no app line at all the whole log is counted and the
report says so.

A log with several streams (each `enable:` up to the next `disable`, `reconnect for system audio` or
`enable:`; the app logs `enable:` before `taking over`, so a takeover opens a stream only when none is open) gets a "Streams" block with one line per stream; the summary is for the last stream,
or for the one chosen with `--stream N` (1-based).

## Metrics

| Metric | Meaning |
|---|---|
| bluetoothd A2DP retries during our stream | Count of `AVDTP_Connect(` by bluetoothd between our stream start and end. macOS tries to take the headphones back; the headphones reject (`DISCOVER - REJECT`, `STATUS 559`). Each can cause a short dropout. |
| stream start to first retry | Seconds from our first "streaming" line to the first retry. A stable value (10-20 s) points at a bluetoothd timer, not at radio conditions. |
| auto step-downs / step-ups | Number of Auto quality changes (hq to sq is a step-down). Many step-downs with `overdue`/`drops` in the line mean the link, not the encoder, is the limit. Captures from older builds may carry their own controller's lines (`auto quality:` without `(ABR)`); they count too. |
| other-device audio during the stream | A2DP delay report or SCO/HFP event from a different address while we stream. Flagged `!!`: another device's audio can compete for the radio, and SCO on the headphones ends A2DP. |

`SNR` and `Retransmission Rx` lines (printed by bluetoothd at disconnect) are in the timeline: high
retransmissions with low SNR indicate radio loss; no retransmissions with a growing app backlog indicate
our side.

## Attaching to a bug report

Attach the `.log` (and `.pklg` if any) plus the report output. The log contains Bluetooth addresses of
nearby devices; edit them out if that matters to you, and say which address is the headphones. Mention
the headphones model, codec, quality (or Auto), sample rate, and whether Wi-Fi was busy. Name real
measurement write-ups `YYYY-MM-DD-<device>.md` in this directory.

Tests for the tooling: `scripts/test-tools.sh` (fixtures in `Tests/Fixtures/hci/` are synthetic,
modelled on the real line formats).

## Still to check on real headphones

Left over from the stage 2 plan. None of these has a written result in this folder yet.

- **XM4, Auto:** it holds 990 kbps in clean air, and steps down without an audible gap when Wi-Fi is busy.
- **XM4, sample rate:** a player going 44.1 → 96 → 44.1 kHz causes only a short pause.
- **XM4, losses:** whether packets go missing on the radio or in our own queue, at 990 kbps with interference and at 660 kbps.
- **XM4, the glitch 10–20 s into a stream:** whether `hiresbuddy-cli system --start-delay 12` removes it.
- **FreeBuds Pro 4:** whether they offer aptX HD to a Mac, and whether it plays cleanly.
- **Outside confirmation:** Sony's and Huawei's own apps show the codec and rate our panel shows, and the SET_CONFIGURATION bytes in a capture match Android's.
- **Sound:** a spectrogram of LDAC at 96 kHz recorded from the headphones, if a measuring microphone is at hand.

## Fuzzing and sanitizers

Code that reads bytes from the headphones, and the aptX HD encoder, run under libFuzzer; the whole XCTest suite
runs under ThreadSanitizer and AddressSanitizer. Neither needs hardware.

```
scripts/fuzz.sh [seconds per target, default 60] [target...]
scripts/test-sanitized.sh [thread|address ...]
```

Fuzz targets (`Tests/Fuzz/`, built by `scripts/fuzz.sh` with ASan + UBSan):

| Target | What it feeds |
|---|---|
| `avdtp_parsers` | `+[HBAVDTP parseHeader:…]`, `parseDiscover:`, `parseCapabilities:into:`, `acceptResponseForCommand:`, and `HBCodecConfig` built from the same bytes (rate/mode accessors, `fitsEndpoint:`, SET_CONFIGURATION/RECONFIGURE payloads). |
| `avdtp_session` | `HBAVDTPSession` (opener test init, fake signaling channel): a script of sink answers (optionally carrying the label/signal of the session's last command), sink commands, channel closes, app calls (suspend, resume, reconfigure, codec switch, stop) and main-queue turns with all deadlines at 0 s. |
| `aptx_encode` | `aptx_hd_encode_block` and FFmpeg's encoder under it: any frame count (negative, 0, not a multiple of 4, several 1024-frame chunks), output buffers of exactly `out_cap` bytes, full-scale samples, state carried over 8 blocks; checks the documented return value. |

Seeds are in `Tests/Fixtures/fuzz/<target>/` (written by `python3 -I scripts/fuzz-seeds.py` from the BTStream
test vectors, i.e. the XM4 captures, and from session scripts that reach Streaming, reconfigure and the aptX HD
path). The working corpus and logs go to `.build/fuzz/`. A crash is copied to `Tests/Fixtures/fuzz/crashes/` and
the script exits 1; reproduce with `.build/fuzz/<target> <file>` (`HB_FUZZ_TRACE=1` prints the session log for
`avdtp_session`).

Toolchain notes (Xcode 16.3, Apple clang 17, Swift 6.1):

- Xcode's clang instruments (`-fsanitize=fuzzer-no-link`) but does not ship the libFuzzer runtime
  (`libclang_rt.fuzzer_osx.a`). `scripts/fuzz.sh` compiles with Xcode's clang and links the runtime from Homebrew's
  llvm (`brew install llvm`) or `$FUZZER_LIB`. Building everything with Homebrew's clang does not work: its
  Objective-C objects fail Xcode's linker (`invalid r_symbolnum`).
- No Swift fuzz target: `Sources/HiResBuddyCore/AudioCodec.swift` has no byte parser (`CodecCapabilities` is built
  from the session's discovered-capabilities dictionary), and `swiftc -sanitize=fuzzer` needs the same missing
  runtime.
- `swift test --sanitize=thread` and `--sanitize=address` (plus `undefined`) instrument the C and Objective-C
  targets too (CAptX, CLDAC, BTStream); no extra `-Xcc` flags are needed. `scripts/test-sanitized.sh` uses separate
  scratch paths (`.build/sanitize-<name>`) and fails on any sanitizer report, not only on test failures.
- UBSan reports a left shift of a negative value in vendored libldac (`pack_store_ldac`, `pack_ldac.c`); it is
  upstream AOSP code doing two's-complement packing, suppressed in `scripts/ubsan.supp` rather than patched.

First run, 2026-10-18 (60 s per target, M-series Mac): `avdtp_parsers` 4.46 M execs, `avdtp_session` 512 k,
`aptx_encode` 6.8 k (large blocks); no crashes, no sanitizer reports. TSan and ASan+UBSan: 219 tests passed,
no reports (besides the suppressed libldac shift).
