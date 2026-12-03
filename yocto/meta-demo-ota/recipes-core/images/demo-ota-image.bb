SUMMARY = "demoOTA image for the Raspberry Pi 4: A/B rootfs updated by RAUC"
LICENSE = "MIT"

inherit core-image

# The root file system is never written at run time; persistent state goes
# to the data partition (/data).
IMAGE_FEATURES += "read-only-rootfs"

IMAGE_INSTALL:append = " rauc"

# The boot disk (SD card slot or USB drive) as /dev/demo-ota/*, used by
# fstab and RAUC, and its first-boot setup: own disk identifier, data
# partition grown to the end of the disk. It replaces meta-rauc-raspberrypi's
# rauc-grow-data-part, which is not installed.
IMAGE_INSTALL:append = " demo-ota-disk"

# The demo web app (port 80) and /etc/demo-ota/image, the image's colour,
# version and commit
IMAGE_INSTALL:append = " demo-ota-app"

# The fleet's Wi-Fi: wpa_supplicant on wlan0, the regulatory database and
# the Pi 4's Wi-Fi firmware. The credentials are not in the image: CI
# writes them into the data partition of the SD card image (docs/wifi.md).
IMAGE_INSTALL:append = " demo-ota-wifi linux-firmware-rpidistro-bcm43455"

# The kernel lives in each rootfs slot (/boot), not in the boot partition,
# so an update replaces kernel and rootfs together.
IMAGE_INSTALL:append = " kernel-image kernel-modules"
RPI_EXTRA_IMAGE_BOOT_FILES:remove = "${KERNEL_IMAGETYPE}"

# ext4: the slot image for the RAUC bundle (#21); wic: the SD card image
IMAGE_FSTYPES = "ext4 wic.bz2 wic.bmap"
WKS_FILE = "demo-ota-sdimage.wks.in"
