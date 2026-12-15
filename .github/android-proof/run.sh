#!/usr/bin/env bash
# Drives the Android thread action sheet on a booted emulator and saves screenshots.
set -uo pipefail
OUT="$RUNNER_TEMP/proof"; mkdir -p "$OUT"
DEV=$(adb devices | awk 'NR>1 && /emulator/ {print $1; exit}')
A="adb -s $DEV"
HOME_DIR="$RUNNER_TEMP/proof-home"; FIX="$RUNNER_TEMP/fixtures"
log(){ echo "== $*" | tee -a "$OUT/results.txt"; }
shot(){ $A exec-out screencap -p > "$OUT/$1.png"; log "shot $1"; }
dump(){ $A shell uiautomator dump /sdcard/u.xml >/dev/null 2>&1; $A exec-out cat /sdcard/u.xml; }
# Center of the first node whose text or content-desc equals $1.
center(){ dump | python3 -c '
import re,sys
t=re.escape(sys.argv[1]); x=sys.stdin.read()
for node in re.findall(r"<node [^>]*>", x):
    if re.search(r"(text|content-desc)=\""+t+r"\"", node):
        b=re.search(r"bounds=\"\[(\d+),(\d+)\]\[(\d+),(\d+)\]\"", node)
        print((int(b[1])+int(b[3]))//2, (int(b[2])+int(b[4]))//2); sys.exit(0)
sys.exit(1)' "$1"; }
has(){ center "$1" >/dev/null; }
tap(){ local p; p=$(center "$1") || { log "MISSING $1"; return 1; }; $A shell input tap $p; }
THREAD="Retry failed checkout payments with backoff"
open_sheet(){ local p; p=$(center "$THREAD") || { log "MISSING row"; return 1; }; $A shell input swipe $p $p 900; sleep 2.5; }
check(){ if has "$2"; then r=yes; else r=no; fi; log "$1: '$2' visible=$r (want $3)"; }

log "device $DEV"
vp run mobile:install android "$DEV" > "$OUT/install.log" 2>&1; tail -n 1 "$OUT/install.log" | tee -a "$OUT/results.txt"

# setsid gives each server its own process group, so the EXIT trap can stop vp and its children.
setsid vp run dev --home-dir "$HOME_DIR" --no-seed > "$OUT/backend.log" 2>&1 & BACKEND=$!
trap 'kill -- -$BACKEND ${METRO:+-$METRO} 2>/dev/null' EXIT
for _ in $(seq 120); do grep -q "serverPort=" "$OUT/backend.log" && break; sleep 2; done
PORT=$(grep -o "serverPort=[0-9]*" "$OUT/backend.log" | head -1 | cut -d= -f2); log "server port $PORT"
for _ in $(seq 60); do curl -sf "http://127.0.0.1:$PORT" >/dev/null && break; sleep 2; done

for p in acme-web billing-service; do mkdir -p "$FIX/$p"; (cd "$FIX/$p" && git init -q -b main && echo "# $p" > README.md && git add . && git -c user.name=f -c user.email=f@x commit -qm init); done
export T3CODE_PORT=$PORT
P=$(node apps/server/src/bin.ts project add --base-dir "$HOME_DIR" --title acme-web "$FIX/acme-web" 2>&1 | grep -oE '[0-9a-f-]{36}' | head -1)
Q=$(node apps/server/src/bin.ts project add --base-dir "$HOME_DIR" --title billing-service "$FIX/billing-service" 2>&1 | grep -oE '[0-9a-f-]{36}' | head -1)
log "projects $P $Q"
t(){ local o; o=$(node apps/server/src/bin.ts thread start --base-dir "$HOME_DIR" --provider devReplay --model "$1" "${@:2}" 2>&1); echo "$o" >> "$OUT/seed.log"; [[ $o == *mcp:* ]]; }
# The replay agent advertises its scenarios only after its first probe finishes.
for _ in $(seq 40); do t showcase --title "$THREAD" --worktree main --branch feat/checkout-retry-backoff "$P" "Add exponential backoff to checkout payment retries" && break; sleep 3; done
t todo-list --title "Audit bundle size of the product page" "$P" "Audit bundle size of the product page"
t command-output --title "Round invoice totals to cents before tax" "$Q" "Round invoice totals to cents before tax"

cd apps/mobile; CI=1 setsid vp run dev:client > "$OUT/metro.log" 2>&1 & METRO=$!; cd - >/dev/null
for _ in $(seq 90); do curl -sf http://127.0.0.1:8081/status >/dev/null && break; sleep 2; done
curl -s -m 900 'http://127.0.0.1:8081/apps/mobile/index.ts.bundle?platform=android&dev=true&hot=false&lazy=true&transform.engine=hermes&transform.routerRoot=app&transform.reactCompiler=true&unstable_transformProfile=hermes-stable' -o /dev/null
$A reverse tcp:8081 tcp:8081; $A reverse tcp:"$PORT" tcp:"$PORT"
$A shell am start -a android.intent.action.VIEW -d "'t3code-dev://expo-development-client/?url=http%3A%2F%2Flocalhost%3A8081&disableAutoLaunch=1&disableFab=1'" com.t3tools.t3code.dev
# The app requests its own bundle, which takes minutes on a cold Metro; a pairing link sent earlier is lost.
for _ in $(seq 120); do has Chats && break; sleep 3; done
cat > "$RUNNER_TEMP/adb-open.sh" <<'SHIM'
#!/bin/bash
# pair-client.sh calls this as an AgentDevice launcher: open <package> <url> <target args...>.
adb -s "$DEV" shell am start -a android.intent.action.VIEW -d "'$3'" "$2"
SHIM
chmod +x "$RUNNER_TEMP/adb-open.sh"; export DEV
for attempt in 1 2 3; do
  log "pair attempt $attempt"
  .agents/skills/test-t3-mobile/scripts/pair-client.sh "$PORT" "$HOME_DIR" "http://10.0.2.2:$PORT" "$RUNNER_TEMP/adb-open.sh" --dummy >> "$OUT/pair.log" 2>&1
  for _ in $(seq 30); do has "$THREAD" && break 2; sleep 3; done
done
shot 00-list
has "$THREAD" || { log "FAIL: thread row never appeared"; dump > "$OUT/last-ui.xml"; exit 1; }

open_sheet && shot 01-sheet-light
tap Snooze; sleep 1.5; shot 02-snooze-submenu
$A shell input keyevent KEYCODE_BACK; sleep 1.5; shot 03-back-key-in-submenu
check "back key in submenu" "Copy thread" "yes: sheet stays at top level"
$A shell input keyevent KEYCODE_BACK; sleep 1.5; shot 04-back-key-top-level
check "back key at top level" "Copy thread" "no: sheet closed"

open_sheet; tap Snooze; sleep 1.5
$A shell input swipe 1 1200 500 1200 200; sleep 1.5; shot 05-back-gesture-in-submenu
check "back gesture in submenu" "Copy thread" "yes: sheet stays at top level"
$A shell input keyevent KEYCODE_BACK; sleep 1

$A shell cmd uimode night yes; sleep 3
open_sheet && shot 06-sheet-dark; $A shell input keyevent KEYCODE_BACK; sleep 1
$A shell cmd uimode night no; sleep 3

$A shell settings put system font_scale 2.0; sleep 4
open_sheet && shot 07-large-font-top; $A shell input keyevent KEYCODE_BACK; sleep 1
$A shell settings put system font_scale 1.0; sleep 4

open_sheet; tap Snooze; sleep 1.5; tap "Custom…"; sleep 0.3; shot 08a-custom-250ms; sleep 2; shot 08b-custom-snooze
$A shell input keyevent KEYCODE_BACK; sleep 1.5
open_sheet; tap Delete; sleep 0.3; shot 09a-delete-250ms; sleep 2; shot 09b-delete-confirm
$A shell input keyevent KEYCODE_BACK; sleep 1
dump > "$OUT/last-ui.xml"
log done
