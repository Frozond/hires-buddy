#!/bin/bash
# The whole XCTest suite under ThreadSanitizer, then AddressSanitizer (+ UBSan). Separate build dirs so the
# instrumented builds do not evict the normal one. Usage: scripts/test-sanitized.sh [thread|address ...]
set -uo pipefail
cd "$(dirname "$0")/.."
SANITIZERS=("$@")
[ ${#SANITIZERS[@]} -gt 0 ] || SANITIZERS=(thread address)
failed=0
for s in "${SANITIZERS[@]}"; do
    extra=()
    [ "$s" = address ] && extra=(--sanitize=undefined)
    log=".build/sanitize-$s.log"
    echo "== swift test --sanitize=$s ${extra[*]+${extra[*]}}"
    TSAN_OPTIONS=second_deadlock_stack=1 ASAN_OPTIONS=detect_leaks=0:halt_on_error=1 \
        UBSAN_OPTIONS=print_stacktrace=1:suppressions=$PWD/scripts/ubsan.supp \
        swift test --scratch-path ".build/sanitize-$s" --sanitize="$s" ${extra[@]+"${extra[@]}"} >"$log" 2>&1
    rc=$?
    grep -E 'Executed [0-9]+ tests|Test run with [0-9]+ tests' "$log" | tail -2
    if grep -qE 'WARNING: ThreadSanitizer|ERROR: AddressSanitizer|runtime error:' "$log" || [ $rc -ne 0 ]; then
        failed=1
        echo "!! $s: exit $rc, see $log"
        grep -m5 -E 'WARNING: ThreadSanitizer|ERROR: AddressSanitizer|runtime error:|error:' "$log"
    fi
done
exit $failed
