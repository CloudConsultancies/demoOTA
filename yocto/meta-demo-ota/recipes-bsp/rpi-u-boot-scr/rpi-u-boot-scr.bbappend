# Our boot.cmd.in (boots only from the disk U-Boot loaded it from: SD card
# or USB drive, #47) replaces the one of meta-rauc-raspberrypi. Same
# override as there, so the layer priority decides which file is found
# first.
FILESEXTRAPATHS:prepend:rauc-integration := "${THISDIR}/files:"
