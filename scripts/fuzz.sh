#!/bin/bash
# libFuzzer runs over the code that reads bytes from the headphones (AVDTP parsers, the AVDTP session) and the aptX HD
# encoder shim. Usage: scripts/fuzz.sh [seconds per target, default 60] [target...]
# Targets: avdtp_parsers avdtp_session aptx_encode. Seeds: Tests/Fixtures/fuzz/<target>/ (scripts/fuzz-seeds.py).
# Working corpus and logs: .build/fuzz/. A crash is copied to Tests/Fixtures/fuzz/crashes/ and the script exits 1.
#
# Compiled by Xcode's clang (-fsanitize=fuzzer-no-link,address,undefined). Xcode's clang does not ship the
# libFuzzer runtime (libclang_rt.fuzzer_osx.a), so the link takes it from $FUZZER_LIB, else from Homebrew's llvm
# (brew install llvm). Homebrew's clang itself is not used: its ObjC objects do not link with Xcode's ld.
set -euo pipefail
cd "$(dirname "$0")/.."
SECONDS_PER_TARGET=${1:-60}
shift || true
TARGETS=("$@")
[ ${#TARGETS[@]} -gt 0 ] || TARGETS=(avdtp_parsers avdtp_session aptx_encode)

SDK=$(xcrun --show-sdk-path)
CC=$(xcrun -f clang)
pick_fuzzer_lib() {
    if [ -n "${FUZZER_LIB:-}" ]; then echo "$FUZZER_LIB"; return; fi
    local f
    for f in "$("$CC" -print-resource-dir)/lib/darwin/libclang_rt.fuzzer_osx.a" \
             "$(brew --prefix llvm 2>/dev/null)"/lib/clang/*/lib/darwin/libclang_rt.fuzzer_osx.a \
             /opt/homebrew/opt/llvm*/lib/clang/*/lib/darwin/libclang_rt.fuzzer_osx.a; do
        if [ -f "$f" ]; then echo "$f"; return; fi
    done
    echo "no libFuzzer runtime (libclang_rt.fuzzer_osx.a): brew install llvm, or set FUZZER_LIB" >&2
    exit 2
}
FUZZER=$(pick_fuzzer_lib)
OUT=.build/fuzz
mkdir -p "$OUT"
FLAGS=(-isysroot "$SDK" -mmacosx-version-min=15.0 -g -O1 -fno-omit-frame-pointer
       -fsanitize=fuzzer-no-link,address,undefined -fno-sanitize-recover=undefined)

build() {
    case "$1" in
    avdtp_parsers|avdtp_session)
        "$CC" "${FLAGS[@]}" -fobjc-arc -ISources/BTStream/include -ISources/BTStream \
            "Tests/Fuzz/fuzz_$1.m" Sources/BTStream/HBAVDTP.m Sources/BTStream/HBAVDTPSession.m \
            Sources/BTStream/HBL2CAPChannel.m Sources/BTStream/HBTransportHelperClient.m \
            -framework Foundation -framework IOBluetooth -framework CoreBluetooth "$FUZZER" -lc++ -o "$OUT/$1" ;;
    aptx_encode)
        "$CC" "${FLAGS[@]}" -ISources/CAptX/include -ISources/CAptX/compat -Ithird_party/ffmpeg-aptx \
            Tests/Fuzz/fuzz_aptx_encode.c Sources/CAptX/aptx_shim.c Sources/CAptX/aptx.c "$FUZZER" -lc++ -o "$OUT/$1" ;;
    *) echo "unknown target $1" >&2; exit 2 ;;
    esac
}

echo "clang: $CC ($("$CC" --version | head -1)); libFuzzer: $FUZZER"
failed=0
for t in "${TARGETS[@]}"; do
    build "$t"
    mkdir -p "$OUT/corpus/$t" "$OUT/artifacts/$t"
    echo "== $t: ${SECONDS_PER_TARGET} s"
    set +e
    ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 UBSAN_OPTIONS=print_stacktrace=1 \
        "$OUT/$t" -max_total_time="$SECONDS_PER_TARGET" -timeout=10 -rss_limit_mb=4096 -print_final_stats=1 \
        -artifact_prefix="$OUT/artifacts/$t/" "$OUT/corpus/$t" "Tests/Fixtures/fuzz/$t" >"$OUT/$t.log" 2>&1
    rc=$?
    set -e
    grep -E '^(#[0-9]+[[:space:]]+DONE|stat::number_of_executed_units|stat::peak_rss_mb|stat::new_units_added)|^Done ' "$OUT/$t.log" || true
    echo "corpus: $(ls "$OUT/corpus/$t" | wc -l | tr -d ' ') files"
    crashes=("$OUT/artifacts/$t"/*)
    if [ $rc -ne 0 ] || [ -e "${crashes[0]}" ]; then
        failed=1
        mkdir -p Tests/Fixtures/fuzz/crashes
        for c in "${crashes[@]}"; do [ -e "$c" ] && cp "$c" "Tests/Fixtures/fuzz/crashes/$t-$(basename "$c")"; done
        echo "!! $t: exit $rc, see $OUT/$t.log"; grep -m5 -E 'ERROR|runtime error|SUMMARY' "$OUT/$t.log" || true
    fi
done
exit $failed
