# Kernel pin of our own (#120): meta-raspberrypi's scarthgap recipe is at
# 6.12.93, which lacks the fixes for CVEs in CISA's Known Exploited
# Vulnerabilities catalogue (CVE-2026-53266, CVE-2026-52910: fixed in
# 6.12.94; CVE-2026-53362: fixed in 6.12.95). This moves the kernel to
# Raspberry Pi's rpi-6.12.y at 6.12.95. It is the same change the layer
# makes when it bumps the kernel; the rest of the layer's recipe stays as
# it is (branch, yocto-kernel-cache, config).
#
# SRCREV_machine: the last commit on rpi-6.12.y's first-parent history at
# 6.12.95 (2026-07-13, after the 6.12.95 merge with two downstream patches
# put back). LINUX_VERSION must match the commit's Makefile.
#
# Drop this file when the meta-raspberrypi pin brings 6.12.95 or later
# (make image-check fails then). After any change: make kernel-cve-status.
LINUX_VERSION = "6.12.95"
SRCREV_machine = "da5f07d402549ea355de25e48a9c179b75ae82f5"
