SUMMARY = "demoOTA image for the Raspberry Pi 4: A/B rootfs updated by RAUC"
LICENSE = "MIT"

inherit core-image

# The root file system is never written at run time; persistent state goes
# to the data partition (/data).
IMAGE_FEATURES += "read-only-rootfs"

IMAGE_INSTALL:append = " rauc"

# RAUC grows the written ext4 to the full slot (system.conf resize=true)
# with resize2fs, which nothing else installs (#90). RAUC runs resize2fs
# only, no e2fsck: a freshly written slot image needs no check first.
IMAGE_INSTALL:append = " e2fsprogs-resize2fs"

# Only the health check marks a slot good (#64): demo-ota-health, after the
# web app has run healthy for DEMO_OTA_HEALTH_WAIT_SECONDS. meta-rauc's
# rauc-mark-good (marks every slot good that boots) is only recommended by
# rauc, so it is left out here.
IMAGE_INSTALL:append = " demo-ota-health"
BAD_RECOMMENDATIONS:append = " rauc-mark-good"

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

# The device agent: provisioning by claim on first boot (#72). The claim
# certificate is not in the image either: CI writes it into the data
# partition of the SD card image (docs/provisioning.md).
IMAGE_INSTALL:append = " demo-ota-agent"

# The kernel lives in each rootfs slot (/boot), not in the boot partition,
# so an update replaces kernel and rootfs together.
IMAGE_INSTALL:append = " kernel-image kernel-modules"
RPI_EXTRA_IMAGE_BOOT_FILES:remove = "${KERNEL_IMAGETYPE}"

# ext4: the slot image for the RAUC bundle (#21); wic: the SD card image,
# for the green variant only (DEMO_OTA_SDCARD, #23). xz, because Raspberry
# Pi Imager on Windows opens .xz and not .bz2; bmaptool reads both.
IMAGE_FSTYPES = "ext4 ${@oe.utils.conditional('DEMO_OTA_SDCARD', '1', 'wic.xz wic.bmap', '', d)}"
WKS_FILE = "demo-ota-sdimage.wks.in"

# The variants (#23, #54): a known colour, and a known way to break red
python () {
    colour = d.getVar('DEMO_OTA_COLOUR')
    if colour not in ('green', 'blue', 'red'):
        bb.fatal(f"DEMO_OTA_COLOUR is '{colour}', not green, blue or red")
    mode = d.getVar('DEMO_OTA_RED_MODE')
    if colour == 'red' and mode not in ('app-init', 'app-run', 'boot'):
        bb.fatal(f"DEMO_OTA_RED_MODE is '{mode}', not app-init, app-run or boot "
                 "(build red as variant red-app-init, red-app-run or red-boot)")
    seconds = d.getVar('DEMO_OTA_RED_RUN_SECONDS') or ''
    if colour == 'red' and mode == 'app-run' and not (seconds.isdigit() and int(seconds) > 0):
        bb.fatal(f"DEMO_OTA_RED_RUN_SECONDS is '{seconds}', not a whole number of seconds above 0")
    # The health check's wait (#64), in every variant: longer than the time
    # red-app-run runs, or that image passes
    wait = d.getVar('DEMO_OTA_HEALTH_WAIT_SECONDS') or ''
    if not (wait.isdigit() and seconds.isdigit() and int(wait) > int(seconds)):
        bb.fatal(f"DEMO_OTA_HEALTH_WAIT_SECONDS is '{wait}', not a whole number of seconds "
                 f"above DEMO_OTA_RED_RUN_SECONDS ('{seconds}')")
    # The cloud wait of a new slot (#73): not shorter than the wait, and
    # well below the agent's 20 min for the result (healthTimeout)
    cloud = d.getVar('DEMO_OTA_HEALTH_CLOUD_SECONDS') or ''
    if not (cloud.isdigit() and int(wait) <= int(cloud) <= 900):
        bb.fatal(f"DEMO_OTA_HEALTH_CLOUD_SECONDS is '{cloud}', not a whole number of seconds "
                 f"from DEMO_OTA_HEALTH_WAIT_SECONDS ('{wait}') to 900")
}

# The red image in failure mode "boot" (#23): /sbin/init is a script that
# exits at once. The kernel panics ("Attempted to kill init"), reboots after
# 5 s (panic=5, rpi-cmdline.bbappend), and U-Boot counts down the slot's
# tries until it boots the other slot. systemd never starts.
ROOTFS_POSTPROCESS_COMMAND += "${@'demo_ota_break_init' if d.getVar('DEMO_OTA_BREAK') == 'boot' else ''}"
demo_ota_break_init() {
    rm -f ${IMAGE_ROOTFS}${base_sbindir}/init
    printf '%s\n' \
        '#!/bin/sh' \
        '# demoOTA red image, failure mode boot (#23): init exits on purpose' \
        'echo "demoOTA red image (failure mode boot): init exits on purpose; the kernel panics and reboots"' \
        'exit 1' \
        >${IMAGE_ROOTFS}${base_sbindir}/init
    chmod 0755 ${IMAGE_ROOTFS}${base_sbindir}/init
}
