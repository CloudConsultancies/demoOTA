# Our mount ignore list (also the data partition p4) replaces the one of
# meta-rauc-raspberrypi, so udev does not automount what fstab mounts.
FILESEXTRAPATHS:prepend:rpi := "${THISDIR}/files:"
