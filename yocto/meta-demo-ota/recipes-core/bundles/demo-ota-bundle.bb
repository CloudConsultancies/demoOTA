SUMMARY = "demoOTA RAUC update bundle for the Raspberry Pi 4 (rootfs slot)"
LICENSE = "MIT"

inherit bundle

# Must match compatible= in the devices' system.conf (rauc-conf)
RAUC_BUNDLE_COMPATIBLE = "demo-ota-rpi4"
# The image version (DEMO_OTA_VERSION, set by the builder)
RAUC_BUNDLE_VERSION = "${DISTRO_VERSION}"
RAUC_BUNDLE_FORMAT = "verity"

# One slot class: the ext4 rootfs of demo-ota-image (kernel included)
RAUC_BUNDLE_SLOTS = "rootfs"
RAUC_SLOT_rootfs = "demo-ota-image"
RAUC_SLOT_rootfs[fstype] = "ext4"

# Signed with a throwaway key that the builder creates for each build
# (scripts/build-host.sh) and never uploads. No device trusts it: CI
# re-signs the bundle with the release key (make bundle-sign, see
# docs/signing.md). Elsewhere (local kas runs) the files don't exist, and
# do_bundle fails.
DEMO_OTA_THROWAWAY_DIR ??= "${TOPDIR}/throwaway-signing"
RAUC_KEY_FILE = "${DEMO_OTA_THROWAWAY_DIR}/throwaway.key.pem"
RAUC_CERT_FILE = "${DEMO_OTA_THROWAWAY_DIR}/throwaway.cert.pem"
