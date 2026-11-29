# Our system.conf (A/B slots) and our keyring (the demoOTA CA, see
# docs/signing.md) replace those of meta-rauc-raspberrypi.
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
