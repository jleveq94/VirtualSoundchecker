#!/bin/bash
# Builds and runs the real-time core tests under ASan+UBSan and TSan, in parallel.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$(mktemp -d); trap 'rm -rf "$out"' EXIT
src=(Sources/CEngine/*.c Tests/CEngineTests/test_engine.c)
libs=(-lm -lpthread); [[ $(uname) == Darwin ]] && libs=(-framework CoreAudio)
# The Swift toolchain's TSan runtime on Linux expects libdispatch.
[[ -d /usr/lib/swift/linux ]] && libs+=(-L/usr/lib/swift/linux -ldispatch -lBlocksRuntime -Wl,-rpath,/usr/lib/swift/linux)
one() {
    clang -std=gnu11 -g -O1 -Wall -Wextra -fsanitize="$2" -fno-sanitize-recover=all \
        -ISources/CEngine/include "${src[@]}" "${libs[@]}" -o "$out/$1" 2>"$out/$1.build" || { grep -v "Cannot export" "$out/$1.build"; return 1; }
    "$out/$1" >"$out/$1.log" 2>&1
}
one asan address,undefined & a=$!
one tsan thread & t=$!
rc=0; wait $a || rc=1; wait $t || rc=1
for n in asan tsan; do echo "== $n"; tail -n 60 "$out/$n.log" 2>/dev/null || echo "did not build"; done
exit $rc
