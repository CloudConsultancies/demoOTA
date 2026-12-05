# CVE status of the kernel (#56). Without it cve-check reports every Linux
# CVE the NVD matches by version as unpatched (thousands).
#
# - poky's cve-exclusion.inc: hand-written statuses that don't depend on the
#   kernel version (CVEs specific to RHEL, Android, ...; disputed ones), as
#   linux-yocto uses them
# - linux-raspberrypi-cve-status.inc: the CVEs our kernel version already
#   has the fix for (mainline or stable of our kernel line), from the CVE
#   records of the kernel; generated for one kernel version by make
#   kernel-cve-status.
#   make image-check fails when it doesn't match LINUX_VERSION.
include recipes-kernel/linux/cve-exclusion.inc
require linux-raspberrypi-cve-status.inc
