# Reboot 5 s after a kernel panic instead of hanging (#23). With the boot
# counter in boot.scr, a slot whose system panics at every start (the red
# image in failure mode "boot") runs out of tries and U-Boot boots the other
# slot, with nobody at the device. cmdline.txt is in the boot partition:
# it comes with the SD card image, and bundles don't change it.
CMDLINE:append = " panic=5"
