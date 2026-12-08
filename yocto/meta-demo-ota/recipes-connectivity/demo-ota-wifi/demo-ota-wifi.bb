SUMMARY = "demoOTA fleet Wi-Fi: wpa_supplicant on wlan0 with its config in /data/network"
DESCRIPTION = "Joins the fleet's Wi-Fi at boot. The image holds no credentials: \
CI writes /data/network/wpa_supplicant-wlan0.conf into the data partition of \
the SD card image (scripts/sdcard-data.sh, docs/wifi.md). Without that file \
the service doesn't start, and Ethernet works as before."
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://demo-ota-wifi.service \
           file://25-wlan0.network \
          "
S = "${WORKDIR}"

inherit systemd allarch

SYSTEMD_SERVICE:${PN} = "demo-ota-wifi.service"

do_install() {
    install -d ${D}${systemd_system_unitdir}
    install -m 0644 ${WORKDIR}/demo-ota-wifi.service ${D}${systemd_system_unitdir}/
    # Next to poky's 80-wired.network (systemd-conf), which keeps Ethernet on DHCP
    install -d ${D}${systemd_unitdir}/network
    install -m 0644 ${WORKDIR}/25-wlan0.network ${D}${systemd_unitdir}/network/
}

FILES:${PN} += "${systemd_unitdir}/network"

# wpa_supplicant, and the regulatory database for the country= line of the
# config (cfg80211 loads regulatory.db from /lib/firmware). The Pi 4's
# Wi-Fi firmware (linux-firmware-rpidistro-bcm43455) is machine-specific:
# demo-ota-image installs it.
RDEPENDS:${PN} = "wpa-supplicant wireless-regdb-static"
