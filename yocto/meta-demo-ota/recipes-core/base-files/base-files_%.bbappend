# Our fstab (data on p4, no /home) replaces the one of
# meta-rauc-raspberrypi. Same override as there, so the layer priority
# decides which file is found first.
FILESEXTRAPATHS:prepend:rpi := "${THISDIR}/files:"
