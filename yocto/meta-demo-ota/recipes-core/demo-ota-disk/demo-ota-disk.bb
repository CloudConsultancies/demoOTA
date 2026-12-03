SUMMARY = "demoOTA boot disk: /dev/demo-ota links and first-boot setup"
DESCRIPTION = "Finds the disk the system booted from (SD card slot or USB \
drive) and links it and its partitions as /dev/demo-ota/{disk,boot,rootfs-a, \
rootfs-b,data}, which fstab and RAUC use. On the first boot of a disk, gives \
it its own disk identifier and grows the data partition to the end of it."
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://demo-ota-disk \
           file://60-demo-ota-disk.rules \
           file://demo-ota-disk-setup \
           file://demo-ota-disk-setup.service \
          "
S = "${WORKDIR}"

inherit systemd allarch

SYSTEMD_SERVICE:${PN} = "demo-ota-disk-setup.service"

do_install() {
    install -d ${D}${libexecdir} ${D}${sbindir}
    install -m 0755 ${WORKDIR}/demo-ota-disk ${D}${libexecdir}/
    install -m 0755 ${WORKDIR}/demo-ota-disk-setup ${D}${sbindir}/

    install -d ${D}${nonarch_base_libdir}/udev/rules.d
    sed 's|@libexecdir@|${libexecdir}|' ${WORKDIR}/60-demo-ota-disk.rules \
        > ${D}${nonarch_base_libdir}/udev/rules.d/60-demo-ota-disk.rules

    install -d ${D}${systemd_system_unitdir}
    sed 's|@sbindir@|${sbindir}|' ${WORKDIR}/demo-ota-disk-setup.service \
        > ${D}${systemd_system_unitdir}/demo-ota-disk-setup.service
    chmod 0644 ${D}${nonarch_base_libdir}/udev/rules.d/60-demo-ota-disk.rules \
               ${D}${systemd_system_unitdir}/demo-ota-disk-setup.service
}

FILES:${PN} += "${nonarch_base_libdir}/udev/rules.d"

# sfdisk for the disk identifier, parted for the data partition; readlink
# and cat come with busybox
RDEPENDS:${PN} = "util-linux-sfdisk parted"
