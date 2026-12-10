# Boot media: SD card slot or USB drive

The demoOTA image boots the Raspberry Pi 4 from its microSD slot or from a
USB drive. It is the same image file for both, with nothing to choose per
device: flash green's card image, `demo-ota-rpi4-green-sdcard_<stamp>.wic.xz`
(the name says "sdcard" for historical reasons), to whichever medium you use.

| Medium | Supported |
|---|---|
| microSD card in the Pi's slot | yes |
| USB drive: USB SSD, USB stick, or an SD card in a USB adapter | yes, on a USB 3 (blue) or USB 2 port |
| NVMe / PCIe, network boot | no |

A USB drive is handier for the demo: flash it on the PC and plug it into the
Pi, with no card to swap.

## Flashing a USB drive

Download the image and its block map and flash them as in
[yocto/README.md, Flashing green](../yocto/README.md#flashing-green): plug
the USB drive (or the SD card in its USB adapter) into the PC and pick it
as the target. On Linux, find its device name with `lsblk`. Everything on
it is overwritten.

```sh
lsblk -o NAME,SIZE,MODEL,TRAN      # the USB drive: TRAN usb, e.g. sdb
sudo bmaptool copy demo-ota-rpi4-green-sdcard_$stamp.wic.xz /dev/sdX
```

On Windows, Raspberry Pi Imager lists the USB drive under *Choose storage*.

Plug the drive into the Pi and power it on. On the first boot, the data
partition grows to fill the drive (see [First boot](#first-boot)).

## The Pi's boot order

The Pi 4's bootloader (in its EEPROM) tries the media in the order of its
`BOOT_ORDER` setting. The default, `0xf41`, tries the SD card slot first,
then USB, and repeats. So:

- With only a USB drive plugged in, the Pi boots from it.
- With an SD card in the slot as well, the Pi boots from the SD card.

The demo device boots from USB with this default. If a Pi doesn't, update
its bootloader with Raspberry Pi Imager ("Misc utility images", "Bootloader",
then "SD Card Boot" or "USB Boot", which tries USB first).

## SD card and USB drive both present

The Pi uses only the disk it booted from: boot counters, kernel, root file
system, `/boot`, `/data` and the RAUC slots all come from that disk. The
other disk's partitions are not mounted, not even automatically, and an
update never writes to it.

U-Boot looks for a boot script on the SD card before USB. If the bootloader
started from the USB drive (boot order with USB first) and the SD card also
holds a demoOTA image, the SD card's boot script starts the USB drive's
script instead, so the boot stays on the USB drive.

Limits:

- Both disks need an image built with this change (#47). The boot script of
  older images uses the SD card whatever the Pi booted from.
- The first boot of a freshly flashed disk should be with that disk alone.
  All disks flashed from one image share a disk identifier until their
  first boot gives them their own (see [First boot](#first-boot)). Two such
  disks plugged in together could make Linux mount the root file system of
  the other one.
- Plug in at most one USB drive with a demoOTA image. With several, the
  hand-over above picks the first one U-Boot finds, which may not be the one
  the bootloader started from.

## How it works

The whole chain from boot to update and rollback, with diagrams and a table of
which component decides what: [update-and-rollback.md](update-and-rollback.md).

1. The Pi's bootloader loads the firmware, `config.txt` and U-Boot from the
   boot partition (1) of the first disk in its boot order.
2. U-Boot looks for `boot.scr` (SD card before USB) and runs the first it
   finds. It sets `devtype` and `devnum` to that disk (`mmc 0`, `usb 0`, ...).
3. `boot.scr` ([boot.cmd.in](../yocto/meta-demo-ota/recipes-bsp/rpi-u-boot-scr/files/boot.cmd.in))
   uses only that disk:
   1. If the bootloader started from the other kind of disk
      (`/chosen/bootloader/boot-mode` in the device tree), it runs that
      disk's `boot.scr` instead.
   2. It reads the boot counters (`BOOT_ORDER`, `BOOT_A_LEFT`,
      `BOOT_B_LEFT`) from `uboot.env` on this disk's boot partition, picks a
      slot, counts down its tries and writes the counters back there.
      U-Boot's own environment is fixed to the SD card when U-Boot is built,
      so the script doesn't use it.
   3. It loads the kernel from the slot's partition (2 or 3) of this disk and
      passes `root=PARTUUID=<that partition>` and `rauc.slot=A|B` to Linux.
4. Linux mounts the root file system by its PARTUUID, whatever the bus. The
   Pi's kernel has USB storage built in, so no initramfs is needed.
5. A udev rule ([demo-ota-disk](../yocto/meta-demo-ota/recipes-core/demo-ota-disk/))
   finds the disk that holds `/` and links it and its partitions:

   | Link | Partition |
   |---|---|
   | `/dev/demo-ota/disk` | the boot disk |
   | `/dev/demo-ota/boot` | 1, mounted at `/boot` (`uboot.env` for `fw_setenv`) |
   | `/dev/demo-ota/rootfs-a` | 2, RAUC slot A |
   | `/dev/demo-ota/rootfs-b` | 3, RAUC slot B |
   | `/dev/demo-ota/data` | 4, mounted at `/data` |

   `fstab`, RAUC's `system.conf` and the first-boot service use only these
   links, never a name such as `mmcblk0` or `sda`. Labels or UUIDs would be
   the same on a second demoOTA disk.

### Boot counting and marking a slot good

Each slot has 3 tries. On every boot, U-Boot takes the first slot in
`BOOT_ORDER` that has tries left, counts its tries down by one and writes
the counters to `uboot.env` on the boot disk, before Linux starts (step 3.2
above). A slot that keeps failing before Linux is up, for example a kernel
panic, runs out of tries after 3 boots, and U-Boot boots the next slot in
`BOOT_ORDER`. If no slot has tries left, it resets both to 3 and restarts.

When Linux is up, only the [health check](#health-check) marks the booted
slot good, after the web app has run healthy for a while. Marking a slot
good sets its tries back to 3. Until then the counters show U-Boot's
countdown: the booted slot has 2 tries left (fewer if earlier boots of it
failed). A slot that
fails the health check is marked bad, or uses up its tries, and the
device falls back.

`rauc install` writes the new rootfs into the other slot and makes it the
first in `BOOT_ORDER` with 3 tries. The slot that was running stays second,
as the fallback.

A slot's boot status, as `rauc status` shows it, comes from the same
counters: **good** if the slot is in `BOOT_ORDER` and has tries left,
**bad** otherwise. `rauc status mark-bad` sets its tries to 0 and takes it
out of `BOOT_ORDER`; the next `rauc install` into it puts it back first.

### Health check

`demo-ota-health.service`
([demo-ota-health](../yocto/meta-demo-ota/recipes-core/demo-ota-health/)) runs
once per boot, after the web app has started. It replaces meta-rauc's
`rauc-mark-good.service`, which marked every slot good that booted, and
which the image leaves out.

1. It waits `DEMO_OTA_HEALTH_WAIT_SECONDS` (distro config). The wait must be
   longer than `DEMO_OTA_RED_RUN_SECONDS`: an app that answers at first and
   fails later (red-app-run) has failed by then. The image recipe and `make
   image-check` refuse a shorter wait.
2. It checks once: the web app answers `http://127.0.0.1/status`, and
   systemd has not restarted it (`NRestarts` 0 in `systemctl show
   demo-ota-app`). One check is enough: red-app-init never answers, and
   red-app-run has been restarted at least once by then.
3. On a **new slot** only, and only if the web app passed: it waits until
   `DEMO_OTA_HEALTH_CLOUD_SECONDS` (distro config, 300 s) after its start
   for the device agent to have connected to AWS IoT Core with the
   device certificate during this boot (#73). The agent writes
   `/run/demo-ota-agent/connected` after each such connect; `/run` is
   emptied on every boot. No marker in time: the check fails with
   "cloud not reached". The time is counted in 5 s sleeps, not read from
   the clock, which jumps when it is set from the network.

   A slot is new when RAUC installed it (its section in
   `/data/central.raucs` has an `installed.transaction`, or at least an
   `installed.timestamp`) and that install has not passed the check yet:
   the check records the install it passed with as `passed_install` in the
   slot's result file. So the cloud is required once per update, on the
   first boot that gets this far, and never on a slot that already
   passed: a Wi-Fi outage doesn't roll back a working image. The flashed
   image has no RAUC install and never needs the cloud either: a device
   that can't register (serial number not on the allow-list, wrong
   Wi-Fi) keeps working instead of rebooting over and over, with slot B
   empty.

   The cloud wait is at least `DEMO_OTA_HEALTH_WAIT_SECONDS` and at most
   900 s, well below the 20 min the agent waits for the result; the image
   recipe and `make image-check` refuse other values. 300 s leave room for
   the Wi-Fi, the clock sync TLS needs (the Pi has no clock of its own) and
   a few of the agent's retries (10 s, doubling).
4. The result:

   | Check | Other slot | What it does | Then |
   |---|---|---|---|
   | passed | any | `rauc status mark-good booted`; a new slot's install is recorded as passed | the slot is kept |
   | failed | good | `rauc status mark-bad booted`, reboot | U-Boot boots the other slot at once |
   | failed | not good | reboot only | U-Boot counts down this slot's tries as for any failed boot |

   Not marking a slot bad when the other one is bad too keeps the device
   from going back and forth between two bad slots, for example if green
   fails right after a fallback from red. Boot counting then decides as
   for a boot failure: after 3 tries U-Boot resets the counters and starts
   again with the slots in `BOOT_ORDER`.

Every step writes its result to `/data/demo-ota-health/A` or `B`: `state`
(`waiting`, `passed`, `failed`), `reason`, `boot_id`, `time`,
`time_synced`, `wait_seconds`, `new_slot` (`yes`: the cloud wait applies),
`cloud_seconds` and `passed_install`. It is on the data partition, so it survives the reboot:
after a fallback the failed slot's reason is still there.

`time_synced` (#92) says whether systemd-timesyncd had set the clock when
the line was written (`/run/systemd/timesync/synchronized`). The Pi has no
clock of its own: after a boot it runs from the image's date until the
network sets it, so a `waiting` result is often written with that date,
and a final one too if the clock is not set within the wait. With
`time_synced=no` the `time` is not the real date. The check never waits
for the clock: it must decide without a network too. The web app shows
it (see [below](#checking-on-the-device)); the journal has the same lines.

`multi-user.target` is reached after the check, so about the wait later
than without it (on a new slot, up to the cloud wait). Nothing in the image waits for it; the web app answers
from its start.

A device that hangs silently (no kernel panic, no userspace left to
reboot it) before the check would stay hung: a production device has a
hardware watchdog for that. The demo has none, because none of its
scenarios hang (README, [Device image](../README.md#device-image)).

`make health-test` tests the script without a device, with stubs for
`curl`, `systemctl`, `rauc` and `sleep`, a fake RAUC status file and agent
marker: a new slot with and without the marker, a slot that already
passed, and the flashed image.

### First boot

`demo-ota-disk-setup.service` runs before `/data` is mounted, as long as the
data partition doesn't reach the end of the disk yet, so once per flashing:

1. It gives the disk its own random disk identifier (`sfdisk --disk-id`).
   The PARTUUIDs, and so U-Boot's `root=`, change with it from the next boot.
2. It grows the data partition to the end of the disk (`parted`). The file
   system follows when `/data` is mounted (`x-systemd.growfs`).

## Checking on the device

The image has no login (no SSH, root locked), so the checks go through the
web app over the network: `http://<the Pi's address>/` shows the boot disk,
the boot counters, each slot's boot status and the health check, and
`http://<the Pi's address>/diag` the details as JSON
([app/README.md](../app/README.md#diagnostics)).

| Check | In `/diag` |
|---|---|
| booted from the USB drive (or the SD card slot) | `boot_disk`: `sda` (`mmcblk0`); that disk's `medium`: `usb` (`sd-card`) |
| `/`, `/boot`, `/data` on the boot disk | the boot disk's partitions 2 or 3, 1 and 4 have `mounted_at` `/`, `/boot`, `/data` |
| nothing mounted from another disk | every other disk's partitions have `mounted_at: []` |
| U-Boot passed the partition by its UUID | `root_partuuid` set, `cmdline` has `rauc.slot=A` or `B` |
| the first boot grew the data partition | `data_fills_disk: true` |
| boot counters on the boot disk | `boot_counters` (read from `/boot/uboot.env`, the boot disk's partition 1): the booted slot has 3 tries once marked good, 2 (or fewer) while the health check of this boot waits |
| each slot's boot status | `slot_boot_status`: `good` or `bad` for A and B (by RAUC's rule, from the boot counters) |
| the health check of this boot | `health_check`: `not started`, `waiting`, `passed` or `failed` |
| why a slot failed, also after the fallback | `health_checks`: per slot the last `state`, `reason` and `time`; `this_boot` tells whether it is from the current boot; `time_synced` `false`: `time` was written before the clock was set and is not the real date (left out for results written before #92) |
| whether the check waits for the cloud (new slot) | `health_checks`: `new_slot` `true` and `cloud_seconds`; while it waits, the page shows "waiting (60 s; new slot: up to 300 s for AWS IoT Core)"; failed: reason "cloud not reached" |
| what RAUC installed | `rauc_status`: a `slot.rootfs.0` or `slot.rootfs.1` section per installed slot; before the first install only `system` |
