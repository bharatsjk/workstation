#!/bin/bash
# Usage: scripts/test.sh [filter]   Builds once, then runs every test target in its own process, side by side.
# JOBS=2 shares the Mac with other builds. TOGETHER=2 limits how many targets run at the same time.
source "$(dirname "$0")/env.sh"
swift build --build-tests -j "$JOBS" "${TESTFLAGS[@]}" || exit 1
BIN=$(swift build --show-bin-path)
HELPER=$(dirname "$(dirname "$(xcrun -f swift)")")/libexec/swift/pm/swiftpm-testing-helper
XCT=$(ls -d "$BIN"/*PackageTests.xctest/Contents/MacOS/*PackageTests | head -1)
OUT=$(mktemp -d); export HELPER XCT OUT FILTER="${1:-}"
run() {
  t=$1; f="^${t}\\."; [ -n "$FILTER" ] && f="^${t}\\..*${FILTER}"
  "$HELPER" --test-bundle-path "$XCT" --filter "$f" "$XCT" --testing-library swift-testing > "$OUT/$t" 2>&1; echo $? > "$OUT/$t.code"
}
export -f run
ls Tests | xargs -P "${TOGETHER:-3}" -I{} bash -c 'run {}'
bad=0; ran=0
for t in $(ls Tests); do
  line=$(grep -E "Test run with" "$OUT/$t" | tail -1); code=$(cat "$OUT/$t.code")
  echo "$t: ${line:-no summary} (exit $code)"
  n=$(echo "$line" | sed -nE 's/.*with ([0-9]+) test.*/\1/p'); ran=$((ran + ${n:-0}))
  if [ -z "$line" ] && [ -z "$FILTER" ] || echo "$line" | grep -q failed || { [ "$code" != 0 ] && [ "${n:-0}" != 0 ]; }; then bad=1; grep -E "recorded an issue|✘|rror:|atal" "$OUT/$t" | head -40; fi
done
echo "$ran tests ran. Full output: $OUT"
[ $ran -gt 0 ] && exit $bad; exit 1
