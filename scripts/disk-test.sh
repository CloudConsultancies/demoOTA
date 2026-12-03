#!/usr/bin/env bash
# Tests of the boot-disk scripts of demo-ota-disk (make disk-test), without
# root and without a device:
#   demo-ota-disk        on a fake sysfs with an SD card (mmcblk0) and a USB
#                        drive (sda), booted from either
#   demo-ota-disk-setup  on a disk image file: new disk identifier and data
#                        partition grown to the end, once
# Needs sfdisk, parted and jq. Runs the scripts with busybox sh, the shell
# of the image, if busybox is installed, else with sh.
set -euo pipefail

FILES=$(cd "$(dirname "$0")/../yocto/meta-demo-ota/recipes-core/demo-ota-disk/files" && pwd)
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

# --- demo-ota-disk ---------------------------------------------------------
sys=$work/sys
disk() { # disk <name> <major> <partition prefix>
  local dir=$sys/devices/platform/bus/block/$1 n
  mkdir -p "$dir" "$sys/class/block" "$sys/dev/block"
  ln -s "$dir" "$sys/class/block/$1"
  ln -s "$dir" "$sys/dev/block/$2:0"
  for n in 1 2 3 4; do
    mkdir "$dir/$3$n"
    echo "$n" > "$dir/$3$n/partition"
    ln -s "$dir/$3$n" "$sys/class/block/$3$n"
    ln -s "$dir/$3$n" "$sys/dev/block/$2:$n"
  done
}
disk mmcblk0 179 mmcblk0p
disk sda 8 sda
mkdir -p "$sys/devices/virtual/block/loop0"
ln -s "$sys/devices/virtual/block/loop0" "$sys/class/block/loop0"

link() { # link <root major:minor> <kernel name>: the link name or "-"
  printf '20 1 %s / / ro,relatime - ext4 /dev/root ro\n' "$1" > "$work/mountinfo"
  DEMO_OTA_SYSFS=$sys DEMO_OTA_MOUNTINFO=$work/mountinfo "${SH[@]}" "$FILES/demo-ota-disk" "$2" || echo -
}

for dev in mmcblk0:disk mmcblk0p1:boot mmcblk0p2:rootfs-a mmcblk0p3:rootfs-b mmcblk0p4:data \
           sda:- sda1:- sda4:- loop0:-; do
  expect "booted from the SD card (root 179:2): ${dev%%:*} -> ${dev#*:}" "${dev#*:}" "$(link 179:2 "${dev%%:*}")"
done
for dev in sda:disk sda1:boot sda2:rootfs-a sda3:rootfs-b sda4:data mmcblk0:- mmcblk0p4:-; do
  expect "booted from USB, slot B (root 8:3): ${dev%%:*} -> ${dev#*:}" "${dev#*:}" "$(link 8:3 "${dev%%:*}")"
done

# --- demo-ota-disk-setup ---------------------------------------------------
img=$work/img
truncate -s 64M "$img"
sfdisk --quiet "$img" <<'EOF'
label: dos
label-id: 0x12345678
start=8192, size=8192, type=c
size=16384, type=83
size=16384, type=83
size=8192, type=83
EOF

# Fake /dev/demo-ota links and the sysfs values the script reads
fake() {
  local json p4
  json=$(sfdisk --json "$img")
  p4=$(jq '.partitiontable.partitions[3]' <<<"$json")
  rm -rf "${work:?}/dev" "${work:?}/sys2"
  mkdir -p "$work/dev" "$work/sys2/class/block/img" "$work/sys2/class/block/img4"
  ln -s "$img" "$work/dev/disk"
  touch "$work/img4"
  ln -s "$work/img4" "$work/dev/data"
  echo $(($(stat -c %s "$img") / 512)) > "$work/sys2/class/block/img/size"
  jq .start <<<"$p4" > "$work/sys2/class/block/img4/start"
  jq .size <<<"$p4" > "$work/sys2/class/block/img4/size"
}
setup() { fake; DEMO_OTA_DEV=$work/dev DEMO_OTA_SYSFS=$work/sys2 "${SH[@]}" "$FILES/demo-ota-disk-setup" >/dev/null; }
id() { sfdisk --json "$img" | jq -r .partitiontable.id; }
end4() { sfdisk --json "$img" | jq '.partitiontable.partitions[3] | .start + .size'; }

setup
id1=$(id)
expect "first boot: the disk gets a new identifier" new "$([[ $id1 != 0x12345678 ]] && echo new || echo "$id1")"
expect "first boot: data partition ends at the end of the disk" $((64 * 2048)) "$(end4)"
expect "first boot: partitions 1-3 unchanged" "8192 16384 32768" \
  "$(sfdisk --json "$img" | jq -r '[.partitiontable.partitions[0:3][].start] | join(" ")')"
setup
expect "next boot: identifier kept" "$id1" "$(id)"
expect "next boot: data partition unchanged" $((64 * 2048)) "$(end4)"

if ((fails)); then
  echo "$fails test(s) failed"
  exit 1
fi
echo "All disk tests passed."
