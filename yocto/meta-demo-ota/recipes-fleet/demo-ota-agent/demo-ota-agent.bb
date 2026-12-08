SUMMARY = "demoOTA device agent: fleet provisioning by claim and update jobs with AWS IoT"
DESCRIPTION = "On first boot it makes the device's own key, gets a certificate \
for it through a CSR and registers the thing demo-ota-<serial number> with \
the claim certificate CI wrote into /data/fleet; afterwards it connects with \
that identity and carries out IoT jobs (rauc install, reboot, result after the \
health check). Source: agent/ of the demoOTA repository. See \
docs/provisioning.md and docs/fleet-jobs.md."
# The agent itself (MIT) and its vendored dependencies: paho.mqtt.golang
# (EPL-2.0 or EDL-1.0, which is BSD-3-Clause), gorilla/websocket
# (BSD-2-Clause), golang.org/x/net and x/sync (BSD-3-Clause)
LICENSE = "MIT & (EPL-2.0 | BSD-3-Clause) & BSD-2-Clause & BSD-3-Clause"
AGENT_VENDOR = "src/${GO_IMPORT}/vendor"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302 \
    file://${AGENT_VENDOR}/github.com/eclipse/paho.mqtt.golang/LICENSE;md5=dcdb33474b60c38efd27356d8f2edec7 \
    file://${AGENT_VENDOR}/github.com/eclipse/paho.mqtt.golang/edl-v10;md5=3adfcc70f5aeb7a44f3f9b495aa1fbf3 \
    file://${AGENT_VENDOR}/github.com/gorilla/websocket/LICENSE;md5=c007b54a1743d596f46b2748d9f8c044 \
    file://${AGENT_VENDOR}/golang.org/x/net/LICENSE;md5=5d4950ecb7b26d2c5e4e7b4e0dd74707 \
    file://${AGENT_VENDOR}/golang.org/x/sync/LICENSE;md5=5d4950ecb7b26d2c5e4e7b4e0dd74707 \
"

# The source is agent/ of this repository, like the web app's (see
# demo-ota-app.bb): FILESEXTRAPATHS adds the repository root, a change in
# agent/ rebuilds the recipe.
FILESEXTRAPATHS:prepend := "${THISDIR}/../../../..:"
SRC_URI = "file://agent;subdir=go/src/github.com/CloudConsultancies/demoOTA \
           file://demo-ota-agent.service \
           file://demo-ota-agent.conf \
          "
S = "${WORKDIR}/go"

# The module path in agent/go.mod. Its dependencies are in agent/vendor/
# (make agent-vendor): bitbake allows no network in do_compile, so the
# build uses them and downloads nothing.
GO_IMPORT = "github.com/CloudConsultancies/demoOTA/agent"
GOBUILDFLAGS:append = " -mod=vendor"
inherit go-mod systemd

# Jobs run rauc install and systemctl reboot
RDEPENDS:${PN} += "rauc"

SYSTEMD_SERVICE:${PN} = "demo-ota-agent.service"

do_install:append() {
    # go install names the binary after the last element of GO_IMPORT
    mv ${D}${bindir}/agent ${D}${bindir}/${BPN}

    install -d ${D}${systemd_system_unitdir}
    install -m 0644 ${WORKDIR}/demo-ota-agent.service ${D}${systemd_system_unitdir}/

    install -d ${D}${nonarch_libdir}/tmpfiles.d
    install -m 0644 ${WORKDIR}/demo-ota-agent.conf ${D}${nonarch_libdir}/tmpfiles.d/
}

FILES:${PN} += "${nonarch_libdir}/tmpfiles.d/demo-ota-agent.conf"
