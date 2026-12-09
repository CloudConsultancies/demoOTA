#!/usr/bin/env bash
# Tests of the health check script of demo-ota-health (make health-test),
# without root and without a device: stubs of curl, systemctl, rauc and
# sleep come first in PATH, and the script reads a fake kernel command line,
# boot ID, RAUC status file and agent marker and writes its result into a
# temporary directory. Each case checks what the script did (mark-good,
# mark-bad, reboot) and the result file the web app's /diag shows. Runs the script with busybox sh, the
# shell of the image, if busybox is installed, else with sh.
set -euo pipefail

SCRIPT=$(cd "$(dirname "$0")/../yocto/meta-demo-ota/recipes-core/demo-ota-health/files" && pwd)/demo-ota-health
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0
if command -v busybox >/dev/null; then SH=(busybox sh); else SH=(sh); fi
echo "shell: ${SH[*]}"

expect() { # expect <description> <wanted> <got>
  if [[ $2 == "$3" ]]; then
    echo "ok    $1"
  else
    echo "FAIL  $1: wanted '$2', got '$3'"
    fails=$((fails + 1))
  fi
}

# The script as the recipe installs it, with a wait of 60 s and a cloud
# wait of 300 s. sleep is a stub, called by its path: busybox sh runs its
# own sleep applet before anything in PATH.
sed -e 's/@WAIT_SECONDS@/60/g' -e 's/@CLOUD_SECONDS@/300/g' \
  -e 's|^\( *\)sleep |\1"$WORK/bin/sleep" |' "$SCRIPT" > "$work/demo-ota-health"
[[ $(grep -c '"$WORK/bin/sleep" "$\(WAIT\|POLL\)"$' "$work/demo-ota-health") == 2 ]] ||
  { echo "FAIL  the script's sleep lines changed: update this test"; exit 1; }
echo "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0" > "$work/boot_id"

# Stubs. Each logs its call to $work/calls; the case sets their answers
# through STUB_* variables.
mkdir "$work/bin"
cat > "$work/bin/curl" <<'EOF'
#!/bin/sh
echo "curl $*" >> "$WORK/calls"
exit "${STUB_CURL_RC:-0}"
EOF
cat > "$work/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >> "$WORK/calls"
[ "$1" = show ] && echo "$STUB_NRESTARTS"
exit 0
EOF
# rauc status --output-format=shell as RAUC 1.15 prints it: the slots
# numbered in no fixed order, so STUB_OTHER_FIRST swaps them
cat > "$work/bin/rauc" <<'EOF'
#!/bin/sh
echo "rauc $*" >> "$WORK/calls"
case "$*" in
  "status --output-format=shell")
    booted=$STUB_SLOT
    if [ "$booted" = A ]; then other=B; else other=A; fi
    printf "RAUC_SYSTEM_COMPATIBLE='demo-ota-rpi4'\nRAUC_SYSTEM_BOOTED_BOOTNAME='%s'\n" "$booted"
    printf "RAUC_SYSTEM_SLOTS='rootfs.0 rootfs.1'\nRAUC_SLOTS='1 2'\n"
    if [ -n "${STUB_OTHER_FIRST:-}" ]; then first=$other; second=$booted; else first=$booted; second=$other; fi
    n=1
    for name in "$first" "$second"; do
      if [ "$name" = "$booted" ]; then state=booted; boot=good; else state=inactive; boot=$STUB_OTHER_STATUS; fi
      printf "RAUC_SLOT_STATE_%s='%s'\nRAUC_SLOT_CLASS_%s='rootfs'\nRAUC_SLOT_BOOTNAME_%s='%s'\nRAUC_SLOT_BOOT_STATUS_%s='%s'\n" \
        "$n" "$state" "$n" "$n" "$name" "$n" "$boot"
      n=$((n + 1))
    done ;;
  "status mark-good booted") exit "${STUB_MARK_RC:-0}" ;;
  "status mark-bad booted") exit "${STUB_MARK_RC:-0}" ;;
esac
EOF
# sleep: notes the result file's state while the script waits. With
# STUB_CONNECT_AFTER=n, the n-th sleep "connects the agent": it creates
# the marker. With STUB_SYNC_AFTER=n, the n-th sleep "sets the clock": it
# creates systemd-timesyncd's file.
cat > "$work/bin/sleep" <<'EOF'
#!/bin/sh
echo "sleep $*" >> "$WORK/calls"
sed -n 's/^state=//p' "$WORK/health/$STUB_SLOT" > "$WORK/state-while-waiting"
sed -n 's/^time_synced=//p' "$WORK/health/$STUB_SLOT" > "$WORK/synced-while-waiting"
if [ -n "${STUB_CONNECT_AFTER:-}" ] && [ "$(grep -c '^sleep ' "$WORK/calls")" -ge "$STUB_CONNECT_AFTER" ]; then
  touch "$WORK/connected"
fi
if [ -n "${STUB_SYNC_AFTER:-}" ] && [ "$(grep -c '^sleep ' "$WORK/calls")" -ge "$STUB_SYNC_AFTER" ]; then
  touch "$WORK/synchronized"
fi
EOF
chmod +x "$work/bin/"*

# RAUC's status file as it is after an install into slot B (rootfs.1);
# slot A (rootfs.0) still holds the flashed image
TX=2f0c6a1e-8b4d-4c2a-9e7f-3a5b1d9c7e0f
raucs() { # raucs <transaction of rootfs.1>: writes $work/central.raucs
  cat > "$work/central.raucs" <<EOF
[slot.rootfs.1]
bundle.compatible=demo-ota-rpi4
bundle.version=2026.12.09+1234567.blue
status=ok
installed.transaction=$1
installed.timestamp=2026-12-09T09:30:00Z
installed.count=1

[slot.rootfs.0]
bundle.compatible=demo-ota-rpi4
status=ok
EOF
}

# run [keep] <slot> <curl rc> <NRestarts> <other slot status> [VAR=value ...]
# keep: the result files and RAUC status of earlier runs stay (the slot's
# last result); without it each case starts from a flashed disk. The
# clock is synchronized unless STUB_SYNC_AFTER is given.
run() {
  if [[ $1 == keep ]]; then shift; else rm -rf "$work/health" "$work/central.raucs"; fi
  rm -rf "$work/calls" "$work/state-while-waiting" "$work/connected" "$work/synchronized" "$work/synced-while-waiting"
  touch "$work/calls"
  [[ " $* " == *" STUB_SYNC_AFTER="* ]] || touch "$work/synchronized"
  echo "console=serial0,115200 root=PARTUUID=12345678-0$([[ $1 == A ]] && echo 2 || echo 3) rauc.slot=$1 rootwait" > "$work/cmdline"
  local slot=$1 curl_rc=$2 restarts=$3 other=$4
  shift 4
  rc=0
  env "$@" PATH="$work/bin:$PATH" WORK="$work" STUB_SLOT="$slot" STUB_CURL_RC="$curl_rc" \
    STUB_NRESTARTS="$restarts" STUB_OTHER_STATUS="$other" \
    DEMO_OTA_CMDLINE="$work/cmdline" DEMO_OTA_BOOT_ID="$work/boot_id" DEMO_OTA_HEALTH_DIR="$work/health" \
    DEMO_OTA_RAUC_STATUS="$work/central.raucs" DEMO_OTA_CONNECTED="$work/connected" \
    DEMO_OTA_TIME_SYNCED="$work/synchronized" \
    "${SH[@]}" "$work/demo-ota-health" > "$work/out" 2>&1 || rc=$?
}
sleeps() { # sleeps: how many times the script slept
  grep -c '^sleep ' "$work/calls"
}
did() { # did <call>: yes if a stub was called exactly so
  grep -qxF "$1" "$work/calls" && echo yes || echo no
}
field() { # field <slot> <key>: a value of the result file
  sed -n "s/^$2=//p" "$work/health/$1" 2>/dev/null
}

echo "--- healthy, slot B"
run B 0 0 good
expect "exit 0" 0 "$rc"
expect "waits 60 s" yes "$(did "sleep 60")"
expect "state while waiting" waiting "$(cat "$work/state-while-waiting")"
expect "asks /status" yes "$(did "curl -fsS -o /dev/null --max-time 5 http://127.0.0.1/status")"
expect "reads NRestarts" yes "$(did "systemctl show -P NRestarts demo-ota-app.service")"
expect "marks the slot good" yes "$(did "rauc status mark-good booted")"
expect "doesn't mark it bad" no "$(did "rauc status mark-bad booted")"
expect "doesn't reboot" no "$(did "systemctl reboot")"
expect "result: passed" passed "$(field B state)"
expect "result: boot ID" 0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0 "$(field B boot_id)"
expect "result: wait" 60 "$(field B wait_seconds)"
expect "result: not a new slot (flashed image)" no "$(field B new_slot)"
expect "sleeps once (no cloud wait)" 1 "$(sleeps)"
expect "no result for slot A" no "$([[ -e $work/health/A ]] && echo yes || echo no)"
expect "clock synchronized while waiting" yes "$(cat "$work/synced-while-waiting")"
expect "result: clock synchronized" yes "$(field B time_synced)"

echo "--- the clock is set during the 60 s wait (#92)"
run B 0 0 good STUB_SYNC_AFTER=1
expect "waiting written before the sync" no "$(cat "$work/synced-while-waiting")"
expect "doesn't wait for the clock: sleeps once" 1 "$(sleeps)"
expect "result: passed" passed "$(field B state)"
expect "result: clock synchronized" yes "$(field B time_synced)"

echo "--- the clock is never set (no NTP): decides anyway"
run B 0 0 good STUB_SYNC_AFTER=999
expect "doesn't wait for the clock: sleeps once" 1 "$(sleeps)"
expect "marks the slot good" yes "$(did "rauc status mark-good booted")"
expect "result: clock not synchronized" no "$(field B time_synced)"

echo "--- new slot B (RAUC installed it), the agent connected before the check"
run B 0 0 good
raucs "$TX"
run keep B 0 0 good STUB_CONNECT_AFTER=1
expect "exit 0" 0 "$rc"
expect "result: new slot" yes "$(field B new_slot)"
expect "result: cloud wait" 300 "$(field B cloud_seconds)"
expect "state while waiting" waiting "$(cat "$work/state-while-waiting")"
expect "says it waits for the cloud" yes "$(grep -q 'new slot: waits up to 300 s for AWS IoT Core' "$work/out" && echo yes || echo no)"
expect "sleeps once (marker already there)" 1 "$(sleeps)"
expect "marks the slot good" yes "$(did "rauc status mark-good booted")"
expect "result: passed" passed "$(field B state)"
expect "reason" "the web app answers /status and was not restarted; the agent connected to AWS IoT Core; slot marked good" "$(field B reason)"
expect "records the passed install" "$TX" "$(field B passed_install)"

echo "--- the same slot B on the next boot: passed already, no cloud needed"
run keep B 0 0 good
expect "result: not a new slot" no "$(field B new_slot)"
expect "sleeps once (no cloud wait)" 1 "$(sleeps)"
expect "marks the slot good" yes "$(did "rauc status mark-good booted")"
expect "keeps the passed install" "$TX" "$(field B passed_install)"
expect "reason" "the web app answers /status and was not restarted; slot marked good" "$(field B reason)"

echo "--- slot B gets the next install: new again; the agent connects late"
TX2=9d1c3b5a-7e6f-4a2b-8c0d-1e2f3a4b5c6d
raucs "$TX2"
run keep B 0 0 good STUB_CONNECT_AFTER=10
expect "result: new slot" yes "$(field B new_slot)"
expect "waits 60 s" yes "$(did "sleep 60")"
expect "then polls every 5 s" yes "$(did "sleep 5")"
expect "polls until the marker is there (60 s + 9 polls)" 10 "$(sleeps)"
expect "marks the slot good" yes "$(did "rauc status mark-good booted")"
expect "records the new install" "$TX2" "$(field B passed_install)"

echo "--- new slot B, the agent never connects; slot A good"
raucs "$TX"
run keep B 0 0 good
expect "waits until 300 s: 60 s, then 48 polls of 5 s" 49 "$(sleeps)"
expect "doesn't mark it good" no "$(did "rauc status mark-good booted")"
expect "marks it bad" yes "$(did "rauc status mark-bad booted")"
expect "reboots" yes "$(did "systemctl reboot")"
expect "result: failed" failed "$(field B state)"
expect "reason" "cloud not reached: the agent did not connect to AWS IoT Core within 300 s; slot marked bad, rebooting into slot A" "$(field B reason)"
expect "keeps the last passed install" "$TX2" "$(field B passed_install)"

echo "--- new slot B, web app broken: fails at once, no cloud wait"
run keep B 7 0 good
expect "sleeps once" 1 "$(sleeps)"
expect "reason" "the web app does not answer /status; slot marked bad, rebooting into slot A" "$(field B reason)"

echo "--- slot A holds the flashed image (RAUC installed only into B): no cloud needed"
run keep A 0 0 good
expect "result: not a new slot" no "$(field A new_slot)"
expect "sleeps once (no cloud wait)" 1 "$(sleeps)"
expect "marks the slot good" yes "$(did "rauc status mark-good booted")"
expect "result: passed" passed "$(field A state)"
expect "no passed install" "" "$(field A passed_install)"

echo "--- no installed.transaction: installed.timestamp tells the install"
printf '[slot.rootfs.1]\nstatus=ok\ninstalled.timestamp=2026-12-09T10:00:00Z\n' > "$work/central.raucs"
run keep B 0 0 good STUB_CONNECT_AFTER=1
expect "result: new slot" yes "$(field B new_slot)"
expect "records the timestamp" 2026-12-09T10:00:00Z "$(field B passed_install)"

echo "--- healthy, but mark-good fails"
run A 0 0 good STUB_MARK_RC=1
expect "exit 1" 1 "$rc"
expect "result: failed" failed "$(field A state)"
expect "doesn't reboot" no "$(did "systemctl reboot")"

echo "--- red-app-init: no answer, restarted; other slot good"
run B 7 4 good
expect "exit 0" 0 "$rc"
expect "doesn't mark it good" no "$(did "rauc status mark-good booted")"
expect "marks it bad" yes "$(did "rauc status mark-bad booted")"
expect "reboots" yes "$(did "systemctl reboot")"
expect "result: failed" failed "$(field B state)"
expect "reason" "the web app does not answer /status; systemd restarted the web app 4 times; slot marked bad, rebooting into slot A" "$(field B reason)"

echo "--- red-app-run: answers, but restarted once; other slot good (listed first)"
run A 0 1 good STUB_OTHER_FIRST=1
expect "marks it bad" yes "$(did "rauc status mark-bad booted")"
expect "reboots" yes "$(did "systemctl reboot")"
expect "reason" "systemd restarted the web app 1 times; slot marked bad, rebooting into slot B" "$(field A reason)"

echo "--- fails, other slot bad: reboot only"
run A 7 0 bad
expect "doesn't mark it bad" no "$(did "rauc status mark-bad booted")"
expect "reboots" yes "$(did "systemctl reboot")"
expect "result: failed" failed "$(field A state)"
expect "reason" "the web app does not answer /status; slot B is not good either, rebooting (boot counting decides)" "$(field A reason)"

echo "--- fails, other slot bad (listed first)"
run B 0 2 bad STUB_OTHER_FIRST=1
expect "doesn't mark it bad" no "$(did "rauc status mark-bad booted")"
expect "reboots" yes "$(did "systemctl reboot")"

echo "--- fails, other slot good, mark-bad fails: reboot anyway"
run B 7 0 good STUB_MARK_RC=1
expect "reboots" yes "$(did "systemctl reboot")"
expect "reason" "the web app does not answer /status; rauc status mark-bad failed, rebooting (boot counting decides)" "$(field B reason)"

echo "--- NRestarts unreadable: fails"
run B 0 "" good
expect "marks it bad" yes "$(did "rauc status mark-bad booted")"

echo "--- no rauc.slot on the command line"
echo "console=serial0,115200 root=/dev/sda2 rauc.slot=Ax" > "$work/cmdline"
rm -rf "$work/health" "$work/calls"; touch "$work/calls"
rc=0
env PATH="$work/bin:$PATH" WORK="$work" STUB_SLOT=B DEMO_OTA_CMDLINE="$work/cmdline" \
  DEMO_OTA_BOOT_ID="$work/boot_id" DEMO_OTA_HEALTH_DIR="$work/health" \
  "${SH[@]}" "$work/demo-ota-health" > "$work/out" 2>&1 || rc=$?
expect "exit 1" 1 "$rc"
expect "does nothing" "" "$(cat "$work/calls")"
expect "writes no result" no "$([[ -e $work/health ]] && echo yes || echo no)"

if ((fails)); then
  echo "$fails check(s) failed"
  exit 1
fi
echo "All health check tests passed."
