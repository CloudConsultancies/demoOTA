# demoOTA

Demonstrate Over-The-Air (OTA) updates on real hardware: a Raspberry Pi 4 on the desk
(extendable to a small fleet of Pis), an embedded Linux image built in AWS, and update
rollouts, rollbacks and failure recovery driven entirely from GitHub Actions.

> Status: planning. Device side decided (Yocto + RAUC); fleet backend still to be
> decided. The roadmap is below; work will be tracked as GitHub issues.

## Goal

Show how a device fleet is updated safely, the way it is done in production:

- a reproducible Linux image for the Raspberry Pi 4, built in CI in the cloud
- signed update bundles, installed into an inactive **A/B slot** and activated by an
  atomic switch
- a regular update, a **manual rollback**, and an **automatic rollback** when a new
  image does not boot
- **fleet** handling: device groups, staged (canary) rollouts, per-device status, and a
  rollout that stops itself when updates fail

## Architecture

![demoOTA architecture](docs/architecture.drawio.svg)

*Source: [docs/architecture.drawio.svg](docs/architecture.drawio.svg) is an editable
draw.io diagram. To edit it in VS Code or Cursor, install the "Draw.io Integration" extension
(`hediet.vscode-drawio`, on the VS Code Marketplace and Open VSX), or open the file at
[app.diagrams.net](https://app.diagrams.net).*

The system has three parts: **GitHub Actions** drives everything, **AWS** builds and
stores images and coordinates the fleet, and the **Raspberry Pis at home** install
updates.

1. The *build* workflow authenticates to AWS with GitHub OIDC and starts an ephemeral
   on-demand EC2 build host. The host builds the Yocto image and the RAUC bundle and writes the
   artifacts (bundle, SBOM, CVE report) to S3. The Yocto download and sstate caches
   are also kept in S3. The host signs the bundle with a throwaway key only; a
   separate job in the `release` environment re-signs it with the release key
   ([docs/signing.md](docs/signing.md#how-ci-signs)).
2. The *release* workflow publishes a signed release (bundle, SBOM, CVE report) from S3.
3. The *rollout* or *rollback* workflow creates a job in the fleet backend for a device
   group, for example the canary first, then the rest.
4. Each Pi keeps an outbound MQTT/TLS connection to the fleet backend. When it gets a
   job, it downloads the bundle from S3 over HTTPS and installs it into the inactive
   rootfs slot with RAUC, then reboots into it.
5. On the device, a health check and boot counting decide whether the new slot is
   kept or the device falls back to the previous slot.
6. Devices report the update result to the fleet backend, which stores it in the S3
   audit log and per-device records. If a rollout is aborted, a workflow opens an
   incident issue in GitHub.

Details:
- **Build host:** Yocto needs more CPU and disk than GitHub-hosted runners provide, so
  each build starts an ephemeral on-demand EC2 instance that is terminated afterwards. The
  download and shared-state (sstate) caches are kept in S3, so rebuilds are fast.
- **Artifacts:** RAUC bundles, signed in CI, stored in S3. Devices download them over
  HTTPS with pre-signed URLs.
- **Devices:** one or more Raspberry Pi 4s at home. Each device connects only outward
  to the fleet backend (TLS, a certificate per device), so no port forwarding is needed.
- **Fleet backend:** tells devices what to install, rolls out in groups, and collects
  results. The options are described below.
- **Everything through GitHub Actions:** build, sign, publish, roll out and roll back
  are all workflows. CI reaches AWS through GitHub OIDC (no long-lived keys). The
  one-time AWS bootstrap is applied by hand ([infra/bootstrap](infra/bootstrap/README.md)).

### Device image

Built with **Yocto** (`meta-raspberrypi`) and updated with **RAUC**
(`meta-rauc-community`). This is the industry-standard embedded Linux stack: full
control of the image, signed bundles, A/B slots and boot counting, and RAUC works with
any of the fleet backends below.

| Partition | Content |
|---|---|
| boot | firmware, bootloader, boot-slot selection |
| rootfs A | one image slot (read-only) |
| rootfs B | the other image slot (read-only) |
| data | persistent: the fleet's Wi-Fi config, device identity, app data, logs |

- An update is written to the inactive slot, then the device reboots into it.
- **SD card slot or USB drive:** the same image boots from both, and the device uses
  only the disk it booted from, even with both plugged in. See
  [docs/boot-media.md](docs/boot-media.md).
- **Boot counting + health check:** a new slot gets a limited number of boot
  attempts. Only after the health check passes is the slot marked good: the web app
  answers and has run without a restart for `DEMO_OTA_HEALTH_WAIT_SECONDS` (60 s).
  Otherwise the device falls back to the previous slot, on the device itself, without
  the cloud ([docs/boot-media.md](docs/boot-media.md#health-check)). Whether the device
  has also reached the cloud becomes part of the check in Phase 3, with the fleet
  backend.
- **No hardware watchdog:** a production device would also have one, to reboot a
  device that hangs silently (no kernel panic, no userspace left to reboot it). The
  demo leaves it out because none of its scenarios hang: a kernel panic reboots by
  itself, and a broken app fails the health check.
- **Demo web app:** a small Go service started by systemd on port 80. Its page, in the
  image colour, shows the colour, version, git commit, active RAUC slot and uptime;
  `/status` returns the same values as JSON (for the health check and the fleet). The
  values come from the image itself, so a slot shows what it holds. `/diag` shows the
  boot disk, mounts, boot counters, each slot's boot status, RAUC's slot status and
  the health check's result, read-only: the image has no login. See [app/README.md](app/README.md).

### Bundle signing

Devices install only bundles signed by a certificate that chains to the demoOTA root
CA, whose certificate is built into the image as the RAUC keyring. `make pki-init`
creates the CA and a signing certificate (run once, locally). Only the CA certificate
is committed. The **CA private key is kept offline**: encrypted with a passphrase, on
two USB sticks kept in different places, with the passphrase stored apart in a password
manager. It is taken out only to issue a new signing certificate (`make pki-rotate`). The signing key is a secret of the GitHub environment
`release`, which only `main` may use, so feature branches cannot sign. Details,
rotation and what to do if a key leaks: [docs/signing.md](docs/signing.md).

### Fleet

The design supports 1..N Raspberry Pi 4 targets, starting with the one on the desk.

- **One image for every device.** Nothing device-specific is built in. Each device's
  identity (device ID, X.509 certificate) is provisioned into the data partition after
  flashing.
- **One Wi-Fi for every device.** The SD card image carries the fleet's Wi-Fi config
  in its data partition, written by CI from GitHub secrets. The rootfs and the RAUC
  bundles never hold it, so it survives every update and rollback. Setup, flashing
  and changing the Wi-Fi: [docs/wifi.md](docs/wifi.md).
- **Groups and staged rollouts:** a canary group gets an update first, then the rest of
  the fleet.
- **Per-device status:** current version, active slot, last update result.
- **Rollout safety:** if updates fail beyond a threshold, the rollout is aborted
  before it reaches the rest of the fleet.
- *Optional:* virtual devices (the same stack built for QEMU arm64, run on ephemeral
  EC2) to make the fleet bigger without more hardware.

### Fleet backend (to be decided)

| Option | Pros | Cons |
|---|---|---|
| **AWS IoT Core Jobs** (recommended) | serverless, pay per use; thing groups; rollout rate and abort-on-failure settings; device shadow for status | a small agent on the device runs `rauc install` and reports the result |
| Eclipse hawkBit | open source, built for fleets, web UI, rollout groups with error thresholds, a ready-made RAUC client | a Java server to host (an EC2 instance started for each demo) |

## OTA scenarios

| Image | Purpose |
|---|---|
| **green** | default image, flashed once to the SD card |
| **blue** | a regular, working update |
| **red-boot** | deliberately broken: fails to boot (the kernel panics), so the boot counter falls back |
| **red-app-init** | deliberately broken: boots, but the web app fails at every start, so the health check fails and the device falls back |
| **red-app-run** | deliberately broken: boots, the web app starts and answers, then fails after a while (`DEMO_OTA_RED_RUN_SECONDS`), at every start; the health check waits longer than that (`DEMO_OTA_HEALTH_WAIT_SECONDS`), sees the restart, and the device falls back |

Every build makes all five; the version (`<date>+<sha>.red-boot`) and the
file names say which red is which. How they are built and how red is
broken: [yocto/README.md, Image variants](yocto/README.md#image-variants).

| Scenario | Steps | Expected result |
|---|---|---|
| Regular update | roll out blue to a device running green | device installs into the other slot, reboots, the app shows **blue** |
| Manual rollback | trigger the rollback workflow | device switches back to the previous slot, the app shows **green** |
| Automatic rollback | roll out **red-boot**, **red-app-init** or **red-app-run** to a device running green or blue | red-boot: the boot fails until its attempts run out; red-app-init, red-app-run: the health check fails, marks the slot bad and reboots. The device falls back to the image it ran before (`/diag`: the red slot's boot status `bad`, its health check `failed` with the reason) and reports a failed update |
| Staged fleet rollout | roll out blue: canary group first, then everyone | the fleet moves to blue group by group; status is visible per device |
| Fleet rollout aborted | roll out **red-boot**, canary first | the canary rolls back automatically, the failure threshold is passed, the rollout stops; the rest of the fleet stays untouched; an incident issue is opened |

## Compliance and traceability

This demo is not a product placed on the market, so no regulation applies to it
legally. It still produces the evidence a real product would need, following the EU
Cyber Resilience Act (CRA), with notes on UN R156 / ISO 24089 (software updates in
vehicles) and NIS2 (operators of essential services).

| Evidence | How the demo produces it |
|---|---|
| SBOM for every release | Yocto `create-spdx` (SPDX) for every build, stored with the bundle in the artifacts bucket: `builds/<stamp>/<variant>/demo-ota-rpi4-<variant>-sbom_<stamp>.spdx.tar.zst`, its SHA-256 in the build-info file ([outputs](infra/build/README.md#what-ends-up-in-s3)); published with a release later |
| Known vulnerabilities | Yocto `cve-check` for every build: the image's report (`-cve_<stamp>.json`) and a summary (`-cve-summary_<stamp>.md`: unpatched CVEs by severity) next to the SBOM, hashes in the build-info file; a short version is in the Build workflow's job summary. Evidence, not a gate. Kernel CVEs are assessed by version against the kernel's own CVE records: those fixed in a stable release of our kernel line (6.12) up to ours count as patched; the data's commit and date are in the build-info file ([yocto/README.md](yocto/README.md#kernel-cves)) |
| Integrity / provenance | signed RAUC bundle; hash and git commit in the release metadata |
| Release record | GitHub release: version, changelog, SBOM, whether it is a security fix |
| Rollout audit log | who started or approved the rollout, target group, timestamps |
| Per-device update record | device, from/to version, slot, result (success / rolled back / failed), stored in S3 |
| Failed-update incident record | an aborted rollout opens a GitHub issue automatically, with the per-device results and logs, a postmortem template, and a check whether the failure has a security impact (that would make it reportable under the CRA) |

## Cost model

The cloud side is pay-per-use. Build instances exist only while a build runs. S3 holds
a few GB of bundles and caches. AWS IoT Core costs cents per month for a few devices.
If hawkBit is chosen, it runs only during a demo. The Pis are the only always-on
devices.

## Roadmap

| Phase | Content |
|---|---|
| 0. Foundation | AWS bootstrap (Terraform state, GitHub OIDC, IAM roles, S3 buckets), signing keys |
| 1. Image build | Yocto + RAUC for Pi 4 on ephemeral EC2 in CI, green/blue/red variants, demo web app, SBOM and CVE report |
| 2. Device update | A/B partition layout, RAUC, boot counting, health check (no hardware watchdog, see [Device image](#device-image)) |
| 3. Fleet backend | choose the backend, device provisioning, rollout and rollback workflows, fleet status; the health check's "the device has reached the cloud" |
| 4. Scenarios | regular update, manual rollback, automatic rollback |
| 5. Fleet scenarios | staged rollout, aborted rollout, second Pi (optional: QEMU virtual devices), audit log, incident record on aborted rollout |

## Repository layout (planned)

```
infra/       Terraform: AWS bootstrap, build host, fleet backend
yocto/       Yocto layers, machine/distro config, image recipes (green, blue, red-app-init, red-app-run, red-boot)
app/         demo web application (Go)
fleet/       device provisioning, rollout and rollback helpers
scenarios/   one directory per demo scenario: runbook + script
scripts/     helpers called by the Makefile
```

## Related repositories

- [bootstrapRPI4](https://github.com/CloudConsultancies/bootstrapRPI4): a Raspberry
  Pi OS image for the same Pi, built with pi-gen
- [demoEmbeddedLinuxBuild](https://github.com/CloudConsultancies/demoEmbeddedLinuxBuild):
  a Buildroot image built in CI and deployed to GCE

## How we work

Work is planned as GitHub issues (templates: task, bug, demo scenario) and implemented on
`issue/N-short-name` branches, one pull request per issue. See
[.claude/CLAUDE.md](.claude/CLAUDE.md) for the full workflow and conventions.
