#!/usr/bin/env python3
"""Parse-only checks of the demoOTA Yocto configuration (make image-check).

Runs inside `kas shell` (the build environment is set up), parses every
recipe through bitbake's tinfoil API and builds nothing. Checks:

- the distro and image settings (systemd, RAUC, read-only rootfs, wks)
- that the files we override (keyring, system.conf, fstab, ...) resolve to
  meta-demo-ota and not to meta-rauc-raspberrypi
- RAUC's keyring settings (#88): system.conf's [keyring] sets
  check-purpose=codesign and use-bundle-signing-time=true, and the CI
  bundle checks (scripts/bundle.sh, bundle-dummy.sh) read them from
  system.conf instead of keeping their own copy
- RAUC's slot resize (#90): if a slot in system.conf has resize=true, the
  image installs e2fsprogs-resize2fs (RAUC runs resize2fs after writing)
- the bundle demo-ota-bundle: compatible string equal to system.conf's,
  version = image version, verity format, rootfs slot from demo-ota-image
- the web app demo-ota-app: in the image, its source is app/ of this
  repository, GO_IMPORT is app/go.mod's module path, a known colour
- booting from the SD card slot or a USB drive (#47): our boot.cmd.in
  replaces meta-rauc-raspberrypi's, whose checksum is the one ours was
  copied from (UPSTREAM_BOOT_CMD); demo-ota-disk is in the image and
  rauc-grow-data-part isn't; fstab and system.conf use /dev/demo-ota/*, and
  no file of the layer names a fixed device (mmcblk0, mmc 0) outside comments
  and the wks
- the device agent demo-ota-agent (#72): in the image and enabled, its
  source is agent/ of this repository, GO_IMPORT is agent/go.mod's module
  path, built from agent/vendor/ (-mod=vendor), the license of every
  vendored module listed, its service ordered after network.target and
  waiting neither for network-online.target nor for time-sync.target (it
  waits for the clock by itself, #92), systemd-timesyncd in the image (the
  agent waits for its /run/systemd/timesync/synchronized)
  and allowed to write /data/fleet and /data/demo-ota-agent only (#74),
  the latter created by its tmpfiles.d entry
- the fleet Wi-Fi demo-ota-wifi: in the image with wpa_supplicant, the
  regulatory database and the Pi 4's firmware; its service reads the
  config from /data/network/ and its .network brings up wlan0 by DHCP
- that the layer holds no Wi-Fi credentials (no ssid= or psk= line): CI
  writes them into the SD card image only
- the evidence of every build (#24): create-spdx and cve-check inherited,
  the CVE report as JSON only and without a warning per CVE, the NVD
  database in DL_DIR
- the kernel's CVE status (#56): the kernel is linux-raspberrypi, its
  recipe includes poky's cve-exclusion.inc and our generated
  linux-raspberrypi-cve-status.inc, and that file was generated for the
  kernel's LINUX_VERSION (after a kernel bump: make kernel-cve-status)
- the kernel line (#58): LINUX_VERSION fits the distro's
  PREFERRED_VERSION_linux-raspberrypi, and meta-rauc-raspberrypi's kernel
  config for RAUC (rauc.cfg: dm-verity, squashfs, ...) is in its SRC_URI
- our kernel pin (#120): linux-raspberrypi_6.12.bbappend sets the kernel's
  LINUX_VERSION and SRCREV_machine, the recipe uses them, and the
  meta-raspberrypi recipe's own LINUX_VERSION is still older (else the pin
  is no longer needed: drop the bbappend)
- that the reference layer's update-bundle (and its development-1 key) is
  masked
- that the layer holds no certificate or key except the CA certificate
  (the image is device-neutral)
- the health check (#64): demo-ota-health in the image and enabled,
  meta-rauc's rauc-mark-good left out (BAD_RECOMMENDATIONS; the builder
  checks each built image's manifest too), and the wait
  (DEMO_OTA_HEALTH_WAIT_SECONDS) longer than DEMO_OTA_RED_RUN_SECONDS, so
  red-app-run fails it; the cloud wait of a new slot (#73,
  DEMO_OTA_HEALTH_CLOUD_SECONDS) from that wait to 900 s
- the image variant (#23, #52, #54) of the kas overlay this runs with,
  named by the environment (EXPECT_VARIANT
  green|blue|red-app-init|red-app-run|red-boot; make image-check runs
  every variant): its colour, the SD card image (wic.xz + bmap) for green
  only, the reds broken in their way (app-init: a drop-in makes the web
  app's service fail at start; app-run: a drop-in makes systemd stop it as
  failed after DEMO_OTA_RED_RUN_SECONDS; boot: /sbin/init replaced) and
  the others not broken, and panic=5 on the kernel command line
"""
import os
import re
import shutil
import sys

BITBAKE = shutil.which("bitbake")
if not BITBAKE:
    sys.exit("bitbake not found: run this inside `kas shell`")
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(BITBAKE)), "lib"))

import configparser  # noqa: E402
import hashlib  # noqa: E402

import bb.fetch2  # noqa: E402
import bb.tinfoil  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LAYER = os.path.join(REPO, "yocto", "meta-demo-ota")

# (recipe, file in its SRC_URI) that must come from meta-demo-ota
OVERRIDES = [
    ("rauc-conf", "ca.cert.pem"),
    ("rauc-conf", "system.conf"),
    ("rpi-u-boot-scr", "boot.cmd.in"),
    ("base-files", "fstab"),
    ("udev-extraconf", "raspberrypi-rauc.rules"),
]

# The variants (make ALL_VARIANTS): colour, and what is broken
VARIANTS = {
    "green": ("green", ""),
    "blue": ("blue", ""),
    "red-app-init": ("red", "app-init"),
    "red-app-run": ("red", "app-run"),
    "red-boot": ("red", "boot"),
}

# sha256 of meta-rauc-raspberrypi's boot.cmd.in that our copy is based on
# (meta-rauc-community 8ee9327). When a pin bump changes it, carry the
# upstream changes over into our boot.cmd.in, then update this value.
UPSTREAM_BOOT_CMD = "0a125daa0cba9a4449ddafb2cf2a025bf81f7e1ba48a82a8634d41c40e2c419a"

failures = []


def check(ok, message):
    print(("ok    " if ok else "FAIL  ") + message)
    if not ok:
        failures.append(message)


def local_file(d, name):
    """Path that bitbake's fetcher resolves file://<name> to for recipe d."""
    url = "file://" + name
    return os.path.realpath(bb.fetch2.Fetch([url], d).localpath(url))


def in_layer(path):
    return path.startswith(os.path.realpath(LAYER) + os.sep)


WIFI_CONF = "/data/network/wpa_supplicant-wlan0.conf"


def check_no_wifi_credentials():
    found = []
    for root, _, files in os.walk(LAYER):
        for f in files:
            path = os.path.join(root, f)
            try:
                with open(path, errors="ignore") as fh:
                    text = fh.read()
            except OSError:
                continue
            if re.search(r"^\s*(ssid|psk)=", text, re.MULTILINE):
                found.append(os.path.relpath(path, LAYER))
    check(not found, "meta-demo-ota holds no Wi-Fi credentials (no ssid= or psk= line) "
          f"(found in: {', '.join(sorted(found)) or 'none'})")


def check_no_device_material():
    found = []
    for root, _, files in os.walk(LAYER):
        for f in files:
            if f.endswith((".pem", ".crt", ".der", ".key", ".p12")):
                found.append(os.path.relpath(os.path.join(root, f), LAYER))
    check(found == ["recipes-core/rauc/files/ca.cert.pem"],
          "only certificate or key in meta-demo-ota is the CA certificate "
          f"(found: {', '.join(sorted(found)) or 'none'})")


def check_no_fixed_device():
    """No file of the layer names a fixed boot device outside comments.

    The wks is left out: its --ondisk only names the disk for wic's own
    fstab, which is turned off.
    """
    found = []
    for root, _, files in os.walk(LAYER):
        for f in files:
            path = os.path.join(root, f)
            if f.endswith((".wks", ".wks.in", ".pem")):
                continue
            with open(path, errors="ignore") as fh:
                for line in fh:
                    if line.lstrip().startswith("#"):
                        continue
                    if re.search(r"mmcblk0|\bmmc 0\b", line):
                        found.append(os.path.relpath(path, LAYER))
                        break
    check(not found, "meta-demo-ota names no fixed boot device (mmcblk0, mmc 0) "
          f"(found in: {', '.join(sorted(found)) or 'none'})")


# The [keyring] settings the devices need (docs/signing.md > Notes, #88)
KEYRING_SETTINGS = {"check-purpose": "codesign", "use-bundle-signing-time": "true"}
# Scripts that check bundles with the devices' keyring settings
KEYRING_SCRIPTS = ["scripts/bundle.sh", "scripts/bundle-dummy.sh"]


def check_keyring_settings(conf):
    """system.conf's [keyring] has the settings release-signed bundles need,
    and the CI checks take them from system.conf instead of their own copy.

    Each script reads the settings from system.conf into $KEYRING_SETTINGS;
    the [keyring] section of the config it writes holds path=$1 and that
    variable only, so the two can't drift apart.
    """
    parser = configparser.ConfigParser(interpolation=None)
    parser.read(conf)
    keyring = dict(parser["keyring"]) if parser.has_section("keyring") else {}
    for key, want in KEYRING_SETTINGS.items():
        check(keyring.get(key) == want,
              f"system.conf: [keyring] {key}={want} (found: {keyring.get(key, 'unset')})")
    for script in KEYRING_SCRIPTS:
        with open(os.path.join(REPO, script)) as f:
            text = f.read()
        reads = re.search(r"^KEYRING_SETTINGS=\$\(awk .*\n.*system\.conf", text, re.MULTILINE)
        section = re.search(r"^\[keyring\]\n(.*?)^EOF$", text, re.MULTILINE | re.DOTALL)
        lines = section.group(1).split() if section else None
        check(bool(reads) and lines == ["path=$1", "$KEYRING_SETTINGS"],
              f"{script}: [keyring] settings come from system.conf only "
              f"(its [keyring]: {lines})")


def check_slot_resize(conf, install):
    """RAUC grows a slot with resize=true by running resize2fs (#90)."""
    parser = configparser.ConfigParser(interpolation=None)
    parser.read(conf)
    resized = [s for s in parser.sections()
               if s.startswith("slot.") and parser.getboolean(s, "resize", fallback=False)]
    check(not resized or "e2fsprogs-resize2fs" in install,
          "demo-ota-image installs e2fsprogs-resize2fs for the slots with resize=true "
          f"({', '.join(resized) or 'none'})")


KERNEL_CVE_FILE = os.path.join(LAYER, "recipes-kernel/linux/linux-raspberrypi-cve-status.inc")


def check_kernel_cve_status(tinfoil, cfg):
    """The kernel's CVE status (#56) is included and fits the kernel version."""
    provider = cfg.getVar("PREFERRED_PROVIDER_virtual/kernel")
    check(provider == "linux-raspberrypi",
          f"the kernel is linux-raspberrypi ({provider}), the recipe the CVE status is for")
    kernel = tinfoil.parse_recipe("linux-raspberrypi")
    included = [os.path.realpath(f) for f in (kernel.getVar("BBINCLUDED") or "").split()]
    check(os.path.realpath(KERNEL_CVE_FILE) in included
          and any(f.endswith("/recipes-kernel/linux/cve-exclusion.inc") for f in included),
          "linux-raspberrypi includes cve-exclusion.inc and linux-raspberrypi-cve-status.inc")
    header = {}
    if os.path.isfile(KERNEL_CVE_FILE):
        with open(KERNEL_CVE_FILE) as f:
            for line in f:
                m = re.match(r"# (Kernel|Data commit|Data date|Generated): (\S+)$", line)
                if m:
                    header[m.group(1)] = m.group(2)
                elif not line.startswith("#"):
                    break
    version = kernel.getVar("LINUX_VERSION")
    check(header.get("Kernel") == version,
          f"the kernel CVE status was generated for LINUX_VERSION {version} "
          f"(file: {header.get('Kernel', 'none')}, data of {header.get('Data date', '?')}); "
          "if not, run make kernel-cve-status and commit the file")
    statuses = kernel.getVarFlags("CVE_STATUS") or {}
    check(len(statuses) > 1000, f"linux-raspberrypi has CVE statuses ({len(statuses)})")


def check_kernel(tinfoil, cfg):
    """The kernel line the distro asks for (#58), with the RAUC kernel config."""
    kernel = tinfoil.parse_recipe("linux-raspberrypi")
    wanted = cfg.getVar("PREFERRED_VERSION_linux-raspberrypi") or ""
    version = kernel.getVar("LINUX_VERSION") or ""
    check(bool(wanted) and re.fullmatch(re.escape(wanted).replace("%", ".*"), version) is not None,
          f"linux-raspberrypi {version} is the version the distro asks for ({wanted})")
    sources = (kernel.getVar("SRC_URI") or "").split()
    check("file://rauc.cfg" in sources,
          "linux-raspberrypi has meta-rauc-raspberrypi's RAUC kernel config (file://rauc.cfg)")


KERNEL_PIN_FILE = os.path.join(LAYER, "recipes-kernel/linux/linux-raspberrypi_6.12.bbappend")


def version_tuple(version):
    return tuple(int(n) for n in re.findall(r"\d+", version))


def check_kernel_pin(tinfoil):
    """Our kernel pin (#120) is in effect and still newer than the layer's."""
    if not os.path.isfile(KERNEL_PIN_FILE):
        return
    with open(KERNEL_PIN_FILE) as f:
        pin = dict(re.findall(r'^(LINUX_VERSION|SRCREV_machine) = "([^"]+)"$', f.read(), re.M))
    kernel = tinfoil.parse_recipe("linux-raspberrypi")
    for var in ("LINUX_VERSION", "SRCREV_machine"):
        check(var in pin and kernel.getVar(var) == pin[var],
              f"linux-raspberrypi uses our kernel pin: {var} {pin.get(var, 'missing')} "
              f"({kernel.getVar(var)})")
    recipe = kernel.getVar("FILE")
    with open(recipe) as f:
        m = re.search(r'^LINUX_VERSION \??= "([^"]+)"$', f.read(), re.M)
    upstream = m.group(1) if m else "?"
    check(m is not None and version_tuple(upstream) < version_tuple(pin.get("LINUX_VERSION", "0")),
          f"meta-raspberrypi's recipe is older than our kernel pin ({upstream} < "
          f"{pin.get('LINUX_VERSION')}, {os.path.basename(recipe)}); if not, drop "
          "linux-raspberrypi_6.12.bbappend and run make kernel-cve-status")


def check_variant(tinfoil, image, app):
    """The variant of the kas overlay (#23, #52), as EXPECT_VARIANT names it."""
    variant = os.environ.get("EXPECT_VARIANT", "green")
    if variant not in VARIANTS:
        sys.exit(f"EXPECT_VARIANT is '{variant}', not one of {', '.join(VARIANTS)}")
    colour, brk = VARIANTS[variant]
    print(f"\nVariant {variant}" + (f" (colour {colour}, failure mode {brk})" if brk else ""))

    check(app.getVar("DEMO_OTA_COLOUR") == colour,
          f"demo-ota-app: colour is {colour} ({app.getVar('DEMO_OTA_COLOUR')})")
    check((image.getVar("DEMO_OTA_RED_MODE") or "") == brk,
          f"red mode: '{brk or 'none'}' ({image.getVar('DEMO_OTA_RED_MODE') or 'none'})")
    check(image.getVar("DEMO_OTA_BREAK") == brk,
          f"what is broken: '{brk or 'nothing'}' ({image.getVar('DEMO_OTA_BREAK') or 'nothing'})")

    fstypes = image.getVar("IMAGE_FSTYPES").split()
    wic = sorted(t for t in fstypes if t.startswith("wic"))
    want = ["wic.bmap", "wic.xz"] if colour == "green" else []
    check(wic == want, f"SD card image types: {', '.join(want) or 'none'} ({', '.join(wic) or 'none'})")

    # Red, modes app-init and app-run: the drop-ins, from this layer, that
    # fail the service at start and after a while
    install = app.getVar("do_install", expand=False) or ""
    dropin = local_file(app, "red-app-init-fails.conf")
    with open(dropin) as f:
        text = f.read()
    check(in_layer(dropin) and "ExecStartPre=" in text and "exit 1" in text,
          f"red-app-init-fails.conf comes from meta-demo-ota and fails the service ({dropin})")
    check(("red-app-init-fails.conf" in install) and '"${DEMO_OTA_BREAK}" = "app-init"' in install,
          "demo-ota-app installs red-app-init-fails.conf only if DEMO_OTA_BREAK is app-init")
    dropin = local_file(app, "red-app-run-crashes.conf")
    with open(dropin) as f:
        text = f.read()
    check(in_layer(dropin) and "RuntimeMaxSec=@SECONDS@s" in text,
          f"red-app-run-crashes.conf comes from meta-demo-ota and stops the service after a while ({dropin})")
    check(("red-app-run-crashes.conf" in install) and '"${DEMO_OTA_BREAK}" = "app-run"' in install
          and "${DEMO_OTA_RED_RUN_SECONDS}" in install,
          "demo-ota-app installs red-app-run-crashes.conf only if DEMO_OTA_BREAK is app-run, "
          "with DEMO_OTA_RED_RUN_SECONDS")
    if brk == "app-run":
        seconds = app.getVar("DEMO_OTA_RED_RUN_SECONDS") or ""
        check(seconds.isdigit() and int(seconds) > 0,
              f"the web app runs a whole number of seconds above 0 before it fails ({seconds or 'unset'})")
    unitdir = app.getVar("systemd_system_unitdir")
    check(f"{unitdir}/demo-ota-app.service.d" in app.getVar("FILES:demo-ota-app").split(),
          f"demo-ota-app packages the drop-in directory ({unitdir}/demo-ota-app.service.d)")

    # Red, mode boot: init replaced, for that image only
    post = image.getVar("ROOTFS_POSTPROCESS_COMMAND").split()
    check(("demo_ota_break_init" in post) == (brk == "boot"),
          "/sbin/init is replaced " + ("(mode boot)" if brk == "boot" else "in no other image"))

    cmdline = tinfoil.parse_recipe("rpi-cmdline").getVar("CMDLINE").split()
    check("panic=5" in cmdline, "kernel command line has panic=5 (reboot after a panic)")


def check_agent(tinfoil, install):
    """The device agent (#72): built from agent/ and its vendored modules."""
    check("demo-ota-agent" in install, "demo-ota-image installs demo-ota-agent")
    agent = tinfoil.parse_recipe("demo-ota-agent")
    src = local_file(agent, "agent")
    check(src == os.path.join(os.path.realpath(REPO), "agent"),
          f"demo-ota-agent: source is agent/ of this repository ({src})")
    with open(os.path.join(REPO, "agent", "go.mod")) as f:
        module = next(line.split()[1] for line in f if line.startswith("module "))
    check(agent.getVar("GO_IMPORT") == module,
          f"demo-ota-agent: GO_IMPORT is the module path in agent/go.mod ({module})")
    check("-mod=vendor" in agent.getVar("GOBUILDFLAGS").split(),
          "demo-ota-agent builds from agent/vendor/ (-mod=vendor): no download in do_compile")
    # Every vendored module (agent/vendor/modules.txt) has its license
    # file in LIC_FILES_CHKSUM
    with open(os.path.join(REPO, "agent", "vendor", "modules.txt")) as f:
        modules = [line.split()[1] for line in f if line.startswith("# ")]
    licenses = agent.getVar("LIC_FILES_CHKSUM")
    missing = [m for m in modules if f"/vendor/{m}/" not in licenses]
    check(not missing, "demo-ota-agent: LIC_FILES_CHKSUM lists the license of every vendored module "
          f"(missing: {', '.join(missing) or 'none'})")
    check(agent.getVar("SYSTEMD_SERVICE:demo-ota-agent") == "demo-ota-agent.service",
          "demo-ota-agent enables demo-ota-agent.service")
    with open(local_file(agent, "demo-ota-agent.service")) as f:
        unit = f.read()
    directives = re.sub(r"^#.*$", "", unit, flags=re.MULTILINE)
    check(re.search(r"^After=.*\bnetwork\.target\b", unit, re.MULTILINE)
          and "network-online.target" not in directives and "time-sync.target" not in directives,
          "demo-ota-agent.service starts after network.target, without waiting for "
          "network-online.target or time-sync.target")
    # The agent waits for systemd-timesyncd to set the clock (#92). In
    # poky's systemd it is a PACKAGECONFIG of the systemd package; if a
    # release splits it into its own package, the image must install it.
    systemd = tinfoil.parse_recipe("systemd")
    packages = systemd.getVar("PACKAGES").split()
    check("timesyncd" in systemd.getVar("PACKAGECONFIG").split()
          and ("systemd-timesyncd" not in packages or "systemd-timesyncd" in install),
          "systemd-timesyncd is in the image (systemd PACKAGECONFIG timesyncd): the agent waits for its clock sync")
    rw = re.findall(r"^ReadWritePaths=(.*)$", unit, re.MULTILINE)
    check(re.search(r"^ProtectSystem=strict$", unit, re.MULTILINE)
          and [p.split() for p in rw] == [["-/data/fleet", "-/data/demo-ota-agent"]],
          "demo-ota-agent.service writes /data/fleet and /data/demo-ota-agent only (ProtectSystem=strict)")
    with open(local_file(agent, "demo-ota-agent.conf")) as f:
        tmpfiles = re.sub(r"^#.*$", "", f.read(), flags=re.MULTILINE).split()
    check(tmpfiles[:2] == ["d", "/data/demo-ota-agent"]
          and "tmpfiles.d/demo-ota-agent.conf" in agent.getVar("FILES:demo-ota-agent"),
          "demo-ota-agent installs a tmpfiles.d entry that creates /data/demo-ota-agent")


def check_health(tinfoil, image, install):
    """The health check (#64): only it marks a slot good."""
    check("demo-ota-health" in install, "demo-ota-image installs demo-ota-health")
    check("rauc-mark-good" not in install
          and "rauc-mark-good" in (image.getVar("BAD_RECOMMENDATIONS") or "").split(),
          "demo-ota-image leaves out rauc-mark-good (BAD_RECOMMENDATIONS, not in IMAGE_INSTALL)")
    health = tinfoil.parse_recipe("demo-ota-health")
    check(health.getVar("SYSTEMD_SERVICE:demo-ota-health") == "demo-ota-health.service",
          "demo-ota-health enables demo-ota-health.service")
    script = local_file(health, "demo-ota-health")
    with open(script) as f:
        text = f.read()
    check(in_layer(script) and "WAIT=@WAIT_SECONDS@" in text and "CLOUD=@CLOUD_SECONDS@" in text
          and "rauc status mark-good booted" in text and "rauc status mark-bad booted" in text,
          f"demo-ota-health comes from meta-demo-ota, waits, marks good or bad ({script})")
    do_install = health.getVar("do_install", expand=False) or ""
    check("${DEMO_OTA_HEALTH_WAIT_SECONDS}" in do_install and "${DEMO_OTA_HEALTH_CLOUD_SECONDS}" in do_install,
          "demo-ota-health installs the script with DEMO_OTA_HEALTH_WAIT_SECONDS and _CLOUD_SECONDS")
    wait = image.getVar("DEMO_OTA_HEALTH_WAIT_SECONDS") or ""
    run = image.getVar("DEMO_OTA_RED_RUN_SECONDS") or ""
    check(wait.isdigit() and run.isdigit() and int(wait) > int(run),
          f"the health check waits longer ({wait or 'unset'} s) than red-app-run runs "
          f"({run or 'unset'} s)")
    cloud = image.getVar("DEMO_OTA_HEALTH_CLOUD_SECONDS") or ""
    check(wait.isdigit() and cloud.isdigit() and int(wait) <= int(cloud) <= 900,
          f"the cloud wait of a new slot ({cloud or 'unset'} s) is from the health check's wait "
          f"({wait or 'unset'} s) to 900 s, below the agent's 20 min (healthTimeout)")


def check_boot_disk(tinfoil, install):
    """Booting from the SD card slot or a USB drive (#47)."""
    scr = tinfoil.parse_recipe("rpi-u-boot-scr")
    layers = [p for p in scr.getVar("BBLAYERS").split()
              if os.path.basename(p) == "meta-rauc-raspberrypi"]
    upstream = os.path.join(layers[0], "recipes-bsp/rpi-u-boot-scr/files/boot.cmd.in") if layers else ""
    digest = hashlib.sha256(open(upstream, "rb").read()).hexdigest() if os.path.isfile(upstream) else "missing"
    check(digest == UPSTREAM_BOOT_CMD,
          "meta-rauc-raspberrypi's boot.cmd.in is the one ours is based on "
          f"(sha256 {digest}); if not, merge its changes and update UPSTREAM_BOOT_CMD")

    check("demo-ota-disk" in install, "demo-ota-image installs demo-ota-disk")
    check("rauc-grow-data-part" not in install,
          "demo-ota-image doesn't install rauc-grow-data-part (demo-ota-disk grows /data)")
    disk = tinfoil.parse_recipe("demo-ota-disk")
    check(disk.getVar("SYSTEMD_SERVICE:demo-ota-disk") == "demo-ota-disk-setup.service",
          "demo-ota-disk enables demo-ota-disk-setup.service")

    with open(local_file(tinfoil.parse_recipe("base-files"), "fstab")) as f:
        mounts = {fields[1]: fields[0] for fields in
                  (line.split() for line in f if line.strip() and not line.startswith("#"))}
    check(mounts.get("/boot") == "/dev/demo-ota/boot" and mounts.get("/data") == "/dev/demo-ota/data",
          "fstab mounts /boot and /data from /dev/demo-ota/{boot,data}")
    with open(local_file(tinfoil.parse_recipe("rauc-conf"), "system.conf")) as f:
        devices = [line.split("=", 1)[1].strip() for line in f if line.startswith("device=")]
    check(devices == ["/dev/demo-ota/rootfs-a", "/dev/demo-ota/rootfs-b"],
          f"system.conf: slots on /dev/demo-ota/rootfs-{{a,b}} ({', '.join(devices)})")


with bb.tinfoil.Tinfoil() as tinfoil:
    tinfoil.prepare(config_only=False, quiet=2)
    cfg = tinfoil.config_data

    check(cfg.getVar("MACHINE") == "raspberrypi4-64", "MACHINE is raspberrypi4-64")
    check(cfg.getVar("DISTRO") == "demo-ota", "DISTRO is demo-ota")
    features = cfg.getVar("DISTRO_FEATURES").split()
    check("systemd" in features and cfg.getVar("INIT_MANAGER") == "systemd",
          "distro uses systemd")
    check("rauc" in features, "distro feature rauc is set")
    check(cfg.getVar("RPI_USE_U_BOOT") == "1", "boots through U-Boot")
    # The evidence of every build (#24): SBOM and CVE report, the NVD
    # database in DL_DIR (carried between builds by the cache sync)
    inherits = cfg.getVar("INHERIT").split()
    check("create-spdx" in inherits and "cve-check" in inherits,
          "create-spdx and cve-check are inherited (SBOM, CVE report)")
    check(cfg.getVar("CVE_CHECK_FORMAT_JSON") == "1" and cfg.getVar("CVE_CHECK_FORMAT_TEXT") == "0"
          and cfg.getVar("CVE_CHECK_CREATE_MANIFEST") == "1"
          and cfg.getVar("CVE_CHECK_MANIFEST_JSON_SUFFIX") == "json",
          "cve-check writes the image's report as JSON only (deploy: <image link>.json)")
    check(cfg.getVar("CVE_CHECK_SHOW_WARNINGS") == "0", "cve-check prints no warning per CVE")
    nvd = tinfoil.parse_recipe("cve-update-nvd2-native")
    dl_dir = os.path.realpath(cfg.getVar("DL_DIR"))
    nvd_db = os.path.realpath(nvd.getVar("CVE_CHECK_DB_DLDIR_FILE"))
    check(nvd_db.startswith(dl_dir + os.sep),
          f"the NVD database is kept in DL_DIR ({nvd_db})")

    image = tinfoil.parse_recipe("demo-ota-image")
    check("read-only-rootfs" in image.getVar("IMAGE_FEATURES").split(),
          "demo-ota-image has a read-only rootfs")
    install = image.getVar("IMAGE_INSTALL").split()
    check("rauc" in install, "demo-ota-image installs rauc")
    check("demo-ota-app" in install, "demo-ota-image installs demo-ota-app")
    # Resolved like image_types_wic does (WKS_FULL_PATH of a .wks.in file
    # points to its processed copy in the work directory)
    wks = os.path.realpath(bb.utils.which(image.getVar("WKS_SEARCH_PATH"),
                                          image.getVar("WKS_FILE")) or "")
    check(in_layer(wks), f"wks file comes from meta-demo-ota ({wks})")

    for recipe, name in OVERRIDES:
        path = local_file(tinfoil.parse_recipe(recipe), name)
        check(in_layer(path), f"{recipe}: {name} comes from meta-demo-ota ({path})")

    keyring = local_file(tinfoil.parse_recipe("rauc-conf"), "ca.cert.pem")
    with open(keyring, "rb") as a, open(os.path.join(LAYER, "recipes-core/rauc/files/ca.cert.pem"), "rb") as b:
        check(a.read() == b.read(), "RAUC keyring is the demoOTA CA certificate")

    conf = local_file(tinfoil.parse_recipe("rauc-conf"), "system.conf")
    with open(conf) as f:
        compatible = next(line.split("=", 1)[1].strip() for line in f
                          if line.startswith("compatible="))
    check_keyring_settings(conf)
    check_slot_resize(conf, install)
    bundle = tinfoil.parse_recipe("demo-ota-bundle")
    check(bundle.getVar("RAUC_BUNDLE_COMPATIBLE") == compatible,
          f"demo-ota-bundle: compatible is system.conf's ({compatible})")
    check(bundle.getVar("RAUC_BUNDLE_VERSION") == cfg.getVar("DISTRO_VERSION"),
          f"demo-ota-bundle: version is the image version ({cfg.getVar('DISTRO_VERSION')})")
    check(bundle.getVar("RAUC_BUNDLE_FORMAT") == "verity", "demo-ota-bundle: verity format")
    check(bundle.getVar("RAUC_BUNDLE_SLOTS").split() == ["rootfs"]
          and bundle.getVar("RAUC_SLOT_rootfs") == "demo-ota-image"
          and bundle.getVarFlag("RAUC_SLOT_rootfs", "fstype") == "ext4",
          "demo-ota-bundle: one slot, rootfs = demo-ota-image ext4")
    check("ext4" in image.getVar("IMAGE_FSTYPES").split(),
          "demo-ota-image builds the ext4 slot image")

    app = tinfoil.parse_recipe("demo-ota-app")
    app_src = local_file(app, "app")
    check(app_src == os.path.join(os.path.realpath(REPO), "app"),
          f"demo-ota-app: source is app/ of this repository ({app_src})")
    with open(os.path.join(REPO, "app", "go.mod")) as f:
        module = next(line.split()[1] for line in f if line.startswith("module "))
    check(app.getVar("GO_IMPORT") == module,
          f"demo-ota-app: GO_IMPORT is the module path in app/go.mod ({module})")

    check_agent(tinfoil, install)

    check("wifi" in features, "distro feature wifi is set")
    for pkg in ("demo-ota-wifi", "linux-firmware-rpidistro-bcm43455"):
        check(pkg in install, f"demo-ota-image installs {pkg}")
    wifi = tinfoil.parse_recipe("demo-ota-wifi")
    rdepends = wifi.getVar("RDEPENDS:demo-ota-wifi").split()
    check("wpa-supplicant" in rdepends and "wireless-regdb-static" in rdepends,
          "demo-ota-wifi pulls in wpa-supplicant and wireless-regdb-static")
    check(wifi.getVar("SYSTEMD_SERVICE:demo-ota-wifi") == "demo-ota-wifi.service",
          "demo-ota-wifi enables demo-ota-wifi.service")
    with open(local_file(wifi, "demo-ota-wifi.service")) as f:
        unit = f.read()
    check(f"ConditionPathExists={WIFI_CONF}" in unit and f"-c {WIFI_CONF}" in unit
          and "-i wlan0" in unit,
          f"demo-ota-wifi.service runs wpa_supplicant on wlan0 only if {WIFI_CONF} exists")
    with open(local_file(wifi, "25-wlan0.network")) as f:
        network = f.read().split()
    check("Name=wlan0" in network and "DHCP=yes" in network,
          "25-wlan0.network brings up wlan0 by DHCP")

    check_boot_disk(tinfoil, install)
    check_health(tinfoil, image, install)
    check_kernel(tinfoil, cfg)
    check_kernel_pin(tinfoil)
    check_kernel_cve_status(tinfoil, cfg)
    check_variant(tinfoil, image, app)

    try:
        tinfoil.get_recipe_file("update-bundle")
        masked = False
    except bb.providers.NoProvider:
        masked = True
    check(masked, "update-bundle of meta-rauc-raspberrypi is masked (not buildable)")

check_no_device_material()
check_no_wifi_credentials()
check_no_fixed_device()

if failures:
    sys.exit(f"\n{len(failures)} check(s) failed")
print("\nAll image checks passed (parse only, nothing built).")
