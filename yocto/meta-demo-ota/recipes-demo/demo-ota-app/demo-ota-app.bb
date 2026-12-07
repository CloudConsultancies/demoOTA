SUMMARY = "demoOTA web app: image colour, version, commit, active slot, uptime and diagnostics"
DESCRIPTION = "HTTP service on port 80: a page in the image colour and the \
same values as JSON at /status, read-only diagnostics at /diag. Source: app/ of the demoOTA repository."
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

# The source is app/ of this repository, not a download: the build uses the
# commit the image is built from. FILESEXTRAPATHS adds the repository root
# (four levels up) to the fetcher's search path, so file://app is that
# directory; bitbake checksums every file in it, so a change in app/
# rebuilds the recipe. subdir puts it where the go class expects a GOPATH
# source tree: ${S}/src/<GO_IMPORT>.
FILESEXTRAPATHS:prepend := "${THISDIR}/../../../..:"
SRC_URI = "file://app;subdir=go/src/github.com/CloudConsultancies/demoOTA \
           file://demo-ota-app.service \
           file://red-app-init-fails.conf \
           file://red-app-run-crashes.conf \
          "
S = "${WORKDIR}/go"

# The module path in app/go.mod. go-mod: build in module mode inside it;
# the app uses the standard library only, so nothing is downloaded.
GO_IMPORT = "github.com/CloudConsultancies/demoOTA/app"
inherit go-mod systemd

SYSTEMD_SERVICE:${PN} = "demo-ota-app.service"

# The values of this image, read by the app (and only from here, never from
# the data partition). Set in the distro config and the variant (DEMO_OTA_COLOUR,
# DEMO_OTA_COMMIT, DEMO_OTA_VERSION via DISTRO_VERSION); bitbake reruns
# do_install when one of them changes, the compiled binary is reused.
do_install:append() {
    # go install names the binary after the last element of GO_IMPORT
    mv ${D}${bindir}/app ${D}${bindir}/${BPN}

    install -d ${D}${systemd_system_unitdir}
    install -m 0644 ${WORKDIR}/demo-ota-app.service ${D}${systemd_system_unitdir}/

    install -d ${D}${sysconfdir}/demo-ota
    printf '%s\n' \
        "# The values of this image, written at build time (demo-ota-app recipe)" \
        "COLOUR=${DEMO_OTA_COLOUR}" \
        "VERSION=${DISTRO_VERSION}" \
        "COMMIT=${DEMO_OTA_COMMIT}" \
        >${D}${sysconfdir}/demo-ota/image
    chmod 0644 ${D}${sysconfdir}/demo-ota/image

    # The red image in failure mode "app-init" (#23, #54): a drop-in makes
    # the service fail at every start
    if [ "${DEMO_OTA_BREAK}" = "app-init" ]; then
        install -d ${D}${systemd_system_unitdir}/demo-ota-app.service.d
        install -m 0644 ${WORKDIR}/red-app-init-fails.conf ${D}${systemd_system_unitdir}/demo-ota-app.service.d/
    fi
    # The red image in failure mode "app-run" (#54): a drop-in makes systemd
    # stop the service as failed after DEMO_OTA_RED_RUN_SECONDS, at every start
    if [ "${DEMO_OTA_BREAK}" = "app-run" ]; then
        install -d ${D}${systemd_system_unitdir}/demo-ota-app.service.d
        sed 's/@SECONDS@/${DEMO_OTA_RED_RUN_SECONDS}/g' ${WORKDIR}/red-app-run-crashes.conf \
            >${D}${systemd_system_unitdir}/demo-ota-app.service.d/red-app-run-crashes.conf
        chmod 0644 ${D}${systemd_system_unitdir}/demo-ota-app.service.d/red-app-run-crashes.conf
    fi
}

# The drop-in directory exists in the red images of failure modes app-init
# and app-run only; FILES must name it, or packaging fails (installed-vs-shipped)
FILES:${PN} += "${sysconfdir}/demo-ota ${systemd_system_unitdir}/demo-ota-app.service.d"
