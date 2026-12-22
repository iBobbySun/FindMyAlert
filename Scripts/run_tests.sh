#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT_DIR="$(pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/findmyalert-tests.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> [1/5] Running DetectionEngineTests"
clang -fobjc-arc -Wall -Werror -framework Foundation \
    "$ROOT_DIR/Daemon/DetectionEngine.m" \
    "$ROOT_DIR/Tests/DetectionEngineTests.m" \
    -o "$TMP_DIR/DetectionEngineTests"
"$TMP_DIR/DetectionEngineTests"

echo "==> [2/5] Running LiveLogStreamFilterTests"
clang -fobjc-arc -Wall -Werror -framework Foundation \
    "$ROOT_DIR/Daemon/LiveLogStream.m" \
    "$ROOT_DIR/Tests/LiveLogStreamFilterTests.m" \
    -o "$TMP_DIR/LiveLogStreamFilterTests"
"$TMP_DIR/LiveLogStreamFilterTests"

echo "==> [3/5] Running NotifierAndStateTests"
clang -fobjc-arc -Wall -Werror \
    -framework Foundation \
    -framework CoreFoundation \
    -framework UserNotifications \
    "$ROOT_DIR/Daemon/DetectionEngine.m" \
    "$ROOT_DIR/Daemon/Notifier.m" \
    "$ROOT_DIR/Tests/NotifierAndStateTests.m" \
    -o "$TMP_DIR/NotifierAndStateTests"
"$TMP_DIR/NotifierAndStateTests"

echo "==> [4/5] Running ConfigParityTest (Swift <-> ObjC)"
clang -fobjc-arc -Wall -Werror -c \
    "$ROOT_DIR/Daemon/DetectionEngine.m" \
    -o "$TMP_DIR/DetectionEngine.o"
swiftc -parse-as-library \
    -import-objc-header "$ROOT_DIR/Tests/ConfigParityBridgingHeader.h" \
    "$TMP_DIR/DetectionEngine.o" \
    "$ROOT_DIR/FindMyAlert/Core/SharedConfig.swift" \
    "$ROOT_DIR/Tests/ConfigParityTest.swift" \
    -framework Foundation \
    -o "$TMP_DIR/ConfigParityTest"
"$TMP_DIR/ConfigParityTest"

echo "==> [5/5] Building & smoke-testing ReplayCapture"
clang -fobjc-arc -Wall -Werror -framework Foundation \
    "$ROOT_DIR/Daemon/DetectionEngine.m" \
    "$ROOT_DIR/Daemon/LiveLogStream.m" \
    "$ROOT_DIR/Tools/ReplayCapture.m" \
    -o "$TMP_DIR/ReplayCapture"

REPLAY_OUT="$("$TMP_DIR/ReplayCapture" "$ROOT_DIR/Tests/Fixtures/synthetic_capture.jsonl" --quiet)"
echo "$REPLAY_OUT"
echo "$REPLAY_OUT" | grep -q "summary: 10 events, 2 triggered, 4 changed"

REPLAY_KW_OUT="$("$TMP_DIR/ReplayCapture" "$ROOT_DIR/Tests/Fixtures/synthetic_capture.jsonl" --extra-keyword "Received Location Command Push" --diff-only)"
echo "$REPLAY_KW_OUT" | grep -q "extraKeywords=1"

# Verify SpringBoard non-FrontBoard subsystem lines are filtered by ReplayCapture just like LiveLogStream.
SB_FIXTURE="$TMP_DIR/sb_subsystem.jsonl"
cat > "$SB_FIXTURE" <<'EOF'
{"type":"header","createdAt":"2026-12-22T00:00:00.000Z","version":"test","captureUntil":0,"config":{"sensitivity":1,"cooldownSeconds":10,"ignoreSelfFindMy":true,"includeDebugLogs":false}}
{"type":"event","timestamp":"2026-12-22T00:00:01.000Z","process":"SpringBoard","subsystem":"com.apple.SpringBoard","category":"App","message":"Activating foreground application com.apple.findmy","relevant":true,"verdict":"self-open-marker"}
{"type":"event","timestamp":"2026-12-22T00:00:02.000Z","process":"SpringBoard","subsystem":"com.apple.FrontBoard","category":"Process","message":"Activating foreground application com.apple.findmy","relevant":true,"verdict":"self-open-marker"}
EOF
SB_OUT="$("$TMP_DIR/ReplayCapture" "$SB_FIXTURE" --quiet)"
echo "$SB_OUT"
echo "$SB_OUT" | grep -q "summary: 2 events, 0 triggered, 1 changed"
echo "$SB_OUT" | grep -q "filtered.*1"
echo "$SB_OUT" | grep -q "self-open-marker.*1"

echo "==> ALL TESTS PASSED"
