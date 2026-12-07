#!/usr/bin/env bash
# Tests of the health check script of demo-ota-health (make health-test),
# without root and without a device: stubs of curl, systemctl, rauc and
# sleep come first in PATH, and the script reads a fake kernel command line
# and boot ID and writes its result into a temporary directory. Each case
# checks what the script did (mark-good, mark-bad, reboot) and the result
# file the web app's /diag shows. Runs the script with busybox sh, the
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

# The script as the recipe installs it, with a wait of 60 s. sleep is a
# stub, called by its path: busybox sh runs its own sleep applet before
# anything in PATH.
sed -e 's/@WAIT_SECONDS@/60/g' -e 's|^sleep |"$WORK/bin/sleep" |' "$SCRIPT" > "$work/demo-ota-health"
grep -q '^"$WORK/bin/sleep" "$WAIT"$' "$work/demo-ota-health" || { echo "FAIL  the script's sleep line changed: update this test"; exit 1; }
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
# sleep: notes the result file's state while the script waits
cat > "$work/bin/sleep" <<'EOF'
#!/bin/sh
echo "sleep $*" >> "$WORK/calls"
sed -n 's/^state=//p' "$WORK/health/$STUB_SLOT" > "$WORK/state-while-waiting"
EOF
chmod +x "$work/bin/"*

run() { # run <slot> <curl rc> <NRestarts> <other slot status> [VAR=value ...]
  rm -rf "$work/health" "$work/calls" "$work/state-while-waiting"
  touch "$work/calls"
  echo "console=serial0,115200 root=PARTUUID=12345678-0$([[ $1 == A ]] && echo 2 || echo 3) rauc.slot=$1 rootwait" > "$work/cmdline"
  local slot=$1 curl_rc=$2 restarts=$3 other=$4
  shift 4
  rc=0
  env "$@" PATH="$work/bin:$PATH" WORK="$work" STUB_SLOT="$slot" STUB_CURL_RC="$curl_rc" \
    STUB_NRESTARTS="$restarts" STUB_OTHER_STATUS="$other" \
    DEMO_OTA_CMDLINE="$work/cmdline" DEMO_OTA_BOOT_ID="$work/boot_id" DEMO_OTA_HEALTH_DIR="$work/health" \
    "${SH[@]}" "$work/demo-ota-health" > "$work/out" 2>&1 || rc=$?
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
expect "no result for slot A" no "$([[ -e $work/health/A ]] && echo yes || echo no)"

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
