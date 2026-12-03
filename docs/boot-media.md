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

### First boot

`demo-ota-disk-setup.service` runs before `/data` is mounted, as long as the
data partition doesn't reach the end of the disk yet, so once per flashing:

1. It gives the disk its own random disk identifier (`sfdisk --disk-id`).
   The PARTUUIDs, and so U-Boot's `root=`, change with it from the next boot.
2. It grows the data partition to the end of the disk (`parted`). The file
   system follows when `/data` is mounted (`x-systemd.growfs`).

## Checking on the device

```sh
ls -l /dev/demo-ota/                  # links to mmcblk0* (SD) or sd* (USB)
findmnt /boot /data                   # both on the boot disk
cat /proc/cmdline                     # root=PARTUUID=... rauc.slot=A|B
lsblk -o NAME,SIZE,PARTUUID,MOUNTPOINTS
rauc status                           # slots on /dev/demo-ota/rootfs-a|b
fw_printenv BOOT_ORDER BOOT_A_LEFT BOOT_B_LEFT
journalctl -b -u demo-ota-disk-setup  # first boot: new identifier, data grown
```

On the serial console, U-Boot prints `Booting from usb 0` or
`Booting from mmc 0` before it picks a slot.
