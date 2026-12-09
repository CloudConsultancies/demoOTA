SUMMARY = "demoOTA health check: marks the booted RAUC slot good, or falls back"
DESCRIPTION = "Once per boot, DEMO_OTA_HEALTH_WAIT_SECONDS after the web app \
has started: if the app answers /status and systemd has not restarted it, \
marks the booted slot good (rauc status mark-good). Otherwise marks it bad \
and reboots into the other slot if that one is good, or only reboots. \
A new slot (installed by RAUC, not passed yet) also needs the agent to \
have connected to AWS IoT Core within DEMO_OTA_HEALTH_CLOUD_SECONDS (#73). \
Replaces meta-rauc's rauc-mark-good (#64)."
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://demo-ota-health \
           file://demo-ota-health.service \
          "
S = "${WORKDIR}"

inherit systemd allarch

SYSTEMD_SERVICE:${PN} = "demo-ota-health.service"

# The waits are set once, in the distro config; the unit may run 60 s
# longer than the longer one (the cloud wait is never shorter)
DEMO_OTA_HEALTH_TIMEOUT = "${@max(int(d.getVar('DEMO_OTA_HEALTH_WAIT_SECONDS')), int(d.getVar('DEMO_OTA_HEALTH_CLOUD_SECONDS'))) + 60}"

do_install() {
    install -d ${D}${sbindir} ${D}${systemd_system_unitdir}
    sed -e 's|@WAIT_SECONDS@|${DEMO_OTA_HEALTH_WAIT_SECONDS}|g' \
        -e 's|@CLOUD_SECONDS@|${DEMO_OTA_HEALTH_CLOUD_SECONDS}|g' \
        ${WORKDIR}/demo-ota-health > ${D}${sbindir}/demo-ota-health
    sed -e 's|@sbindir@|${sbindir}|g' \
        -e 's|@WAIT_SECONDS@|${DEMO_OTA_HEALTH_WAIT_SECONDS}|g' \
        -e 's|@TIMEOUT_SECONDS@|${DEMO_OTA_HEALTH_TIMEOUT}|g' \
        ${WORKDIR}/demo-ota-health.service \
        > ${D}${systemd_system_unitdir}/demo-ota-health.service
    chmod 0755 ${D}${sbindir}/demo-ota-health
    chmod 0644 ${D}${systemd_system_unitdir}/demo-ota-health.service
}

# rauc marks the slot, curl asks the web app; sed, grep, date and mkdir
# come with busybox
RDEPENDS:${PN} = "rauc curl"
