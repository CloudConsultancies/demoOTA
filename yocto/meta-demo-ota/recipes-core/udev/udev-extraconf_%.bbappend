# Our mount ignore list replaces the one of meta-rauc-raspberrypi: udev
# automounts no partition of an SD card or a USB drive. fstab mounts /boot
# and /data of the boot disk, and the partitions of a second disk with a
# demoOTA image must not be mounted at all (#47). Each line is a prefix
# of the device name (udev-extraconf's mount.sh).
FILESEXTRAPATHS:prepend:rpi := "${THISDIR}/files:"
