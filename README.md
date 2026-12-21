# demoOTA

Demonstrate Over-The-Air (OTA) updates on real hardware: a Raspberry Pi 4 on the desk
(extendable to a small fleet of Pis), an embedded Linux image built in AWS, and update
rollouts, rollbacks and failure recovery driven entirely from GitHub Actions.

> Status: in progress. Device side decided (Yocto + RAUC); fleet backend decided
> (AWS IoT Core Jobs, devices provisioned by claim). The roadmap is below; work is
> tracked as GitHub issues.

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
2. The *release* workflow, started by hand with a version, tags `main` as `R<x.y.z>`
   and copies the build's signed bundle, SD card image, SBOM and CVE report to
   `release/` in S3, locked for a fixed time, with a GitHub release
   ([docs/releasing.md](docs/releasing.md)).
3. The *rollout* or *rollback* workflow creates a job in the fleet backend for a device
   group, for example the canary first, then the rest.
4. Each Pi keeps an outbound MQTT/TLS connection to AWS IoT Core. When it gets a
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
  to the fleet backend (TLS, a certificate per device, made on the device at first
  boot), so no port forwarding is needed.
- **Fleet backend:** AWS IoT Core Jobs tells devices what to install, rolls out in
  groups, and collects results. Why this backend and how devices get their identity:
  [Fleet backend](#fleet-backend-aws-iot-core-jobs).
- **Everything through GitHub Actions:** build, sign, publish, roll out and roll back
  are all workflows. CI reaches AWS through GitHub OIDC (no long-lived keys). The
  one-time AWS bootstrap is applied by hand ([infra/bootstrap](infra/bootstrap/README.md)).

### Device image

Built with **Yocto** (`meta-raspberrypi`) and updated with **RAUC**
(`meta-rauc-community`). This is the industry-standard embedded Linux stack: full
control of the image, signed bundles, A/B slots and boot counting. RAUC needs no
particular fleet backend: a small agent on the device drives it
([Fleet backend](#fleet-backend-aws-iot-core-jobs)).

| Partition | Content |
|---|---|
| boot | firmware, bootloader, boot-slot selection |
| rootfs A | one image slot (read-only) |
| rootfs B | the other image slot (read-only) |
| data | persistent: the fleet's Wi-Fi config, the claim certificate, device identity (key and certificate), app data, logs |

- An update is written to the inactive slot, then the device reboots into it.
- **SD card slot or USB drive:** the same image boots from both, and the device uses
  only the disk it booted from, even with both plugged in. See
  [docs/boot-media.md](docs/boot-media.md).
- **Hardware: SD card.** The image needs about 2.4 GiB: boot 100 MiB, rootfs A and
  rootfs B 1 GiB each (fixed size), data 256 MiB. On the first boot, data grows to
  fill the card (`demo-ota-disk-setup`). A bigger card gives the rootfs slots no more
  room; only `/data` grows. The minimum is a 4 GB card; 8 to 32 GB is recommended.
  64 and 128 GB cards (SDXC) work: the Pi 4 supports them, flashing replaces the
  card's exFAT format, and the MBR partition table is fine up to 2 TiB. Buy an
  A1-rated card from a known brand; A2 gives no extra speed on the Pi 4. Layout:
  [`demo-ota-sdimage.wks.in`](yocto/meta-demo-ota/wic/demo-ota-sdimage.wks.in). For
  USB drives, see [docs/boot-media.md](docs/boot-media.md).
- **Boot counting + health check:** a new slot gets a limited number of boot
  attempts. Only after the health check passes is the slot marked good: the web app
  answers and has run without a restart for `DEMO_OTA_HEALTH_WAIT_SECONDS` (60 s).
  A slot installed by an update must also reach the cloud: the device agent connects
  to AWS IoT Core within `DEMO_OTA_HEALTH_CLOUD_SECONDS` (300 s), once per update, so
  a Wi-Fi outage never rolls back a working image and the flashed image never needs
  the cloud. Otherwise the device falls back to the previous slot, on the device itself
  ([docs/boot-media.md](docs/boot-media.md#health-check)).
- **Who does what:** the boot chain, an update, the automatic and the manual
  rollback, with diagrams and a table of what U-Boot, RAUC, the health check, the
  agent and AWS IoT Core each decide:
  [docs/update-and-rollback.md](docs/update-and-rollback.md).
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

- **One image for every device.** Nothing device-specific is built in. Each device
  creates its own identity (private key and X.509 certificate, named after the Pi's
  serial number) on first boot and keeps it in the data partition
  ([Device identity](#device-identity-fleet-provisioning-by-claim)).
- **One Wi-Fi for every device.** The SD card image carries the fleet's Wi-Fi config
  in its data partition, written by CI from GitHub secrets. The rootfs and the RAUC
  bundles never hold it, so it survives every update and rollback. Setup, flashing
  and changing the Wi-Fi: [docs/wifi.md](docs/wifi.md).
- **Groups and staged rollouts:** a canary group (a thing group) gets an update first,
  then the rest of the fleet.
- **Per-device status:** current version, active slot, last update result, kept in
  each device's shadow; the Fleet status workflow (`make fleet-status`) shows the
  whole fleet as one table and marks devices that stopped reporting as stale
  ([docs/fleet-status.md](docs/fleet-status.md)).
- **Rollout safety:** if updates fail beyond a threshold, the rollout is aborted
  before it reaches the rest of the fleet.
- *Optional:* virtual devices (the same stack built for QEMU arm64, run on ephemeral
  EC2) to make the fleet bigger without more hardware.

### Fleet backend: AWS IoT Core Jobs

The fleet backend is **AWS IoT Core Jobs** (decided in #69). A rollout is an IoT job
for a thing group; a small agent on each device receives the job, runs
`rauc install`, reboots, and reports the result once the health check has passed.

- **Serverless:** things, certificates, thing groups and job history cost nothing
  while idle and survive between demos. Nothing has to be started for a demo.
- **Rollouts:** thing groups, the job rollout rate and the abort-on-failure threshold
  cover the staged and the aborted rollout scenarios.
- **Status:** each device's shadow holds its version, active slot and last update
  result.
- **The price:** we write the device agent ourselves, in Go, and the fleet status is
  shown in workflow summaries instead of a web UI.
- **Job document and results:** what a job holds, what the agent does with it and
  what it reports: [docs/fleet-jobs.md](docs/fleet-jobs.md).
- **Rolling out:** the Rollout workflow, canary group first, then the fleet, and
  stops when an update fails: [docs/rollout.md](docs/rollout.md).
- **Rolling back:** the Rollback workflow switches a group or one device back to
  the image in its other slot: [docs/rollback.md](docs/rollback.md).
- **Fleet status:** every device's groups, version, slot, last job and result and
  when it last reported, in a workflow summary: [docs/fleet-status.md](docs/fleet-status.md).

Considered and rejected: **Eclipse hawkBit**. It is open source and built for fleets,
with a web UI, rollout groups with error thresholds and a ready-made RAUC client. But
it is a server (EC2, database, TLS, DNS) that would have to be started for every demo,
and it would lose the fleet state when stopped unless storage were added.

### Device identity: fleet provisioning by claim

Devices get their identity through **AWS IoT fleet provisioning by claim**:

1. A **claim certificate** goes into the data partition of the SD card image, written
   by CI from GitHub secrets, the same way as the Wi-Fi ([docs/wifi.md](docs/wifi.md)).
   It is the same for every card. Its policy allows only provisioning: connecting and
   the fleet provisioning topics, nothing else.
2. On first boot the agent generates the device's own private key and sends a
   certificate signing request (`CreateCertificateFromCsr`). **The private key never
   leaves the device.** Key and certificate are kept in the data partition, so they
   survive every update and rollback.
3. The agent calls `RegisterThing` with the Pi's serial number.
4. The provisioning template creates the thing `demo-ota-<serial number>`, attaches
   the device policy (the device's own topics, jobs and shadow only) and adds the
   thing to `demo-ota-fleet` and to its role group, `demo-ota-canary` or
   `demo-ota-regular`.
5. A **pre-provisioning hook** allows only serial numbers on an allow-list
   ([fleet/devices.txt](fleet/devices.txt), with each device's role), so the claim
   certificate alone cannot register unknown devices.

The AWS side is the Terraform stack [infra/fleet](infra/fleet/README.md). The device
side, where each file lives, adding a Pi and what to do when the claim key leaks:
[docs/provisioning.md](docs/provisioning.md).

A **re-flashed Pi** has lost its key, so it provisions again with the claim
certificate. The pre-provisioning hook sees that its serial number is already a thing
and revokes the thing's older certificates; the thing, its group and its job history
stay.

Why: one SD card image for the whole fleet and no step after flashing. That matters
here because the data partition is ext4 and the cards are flashed on Windows, the Pis
have no console, and the image has no login. Rejected alternative: a certificate per
device made by a `make` target. It would need one SD card image per device, and the
private key would be created off the device and stored in S3.

**In production** the claim certificate shared by every device would be replaced:
either the device key lives in a **secure element** (a TPM or a crypto chip) and never
exists outside it, or the manufacturer installs a device certificate at the factory
and the devices register by **just-in-time provisioning** with the manufacturer's CA.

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
| Manual rollback | after blue, run the Rollback workflow for the device or its group ([docs/rollback.md](docs/rollback.md)) | device switches back to the previous slot, the app shows **green** |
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
| SBOM for every release | Yocto `create-spdx` (SPDX) for every build, stored with the bundle in the artifacts bucket: `builds/<stamp>/<variant>/demo-ota-rpi4-<variant>-sbom_<stamp>.spdx.tar.zst`, its SHA-256 in the build-info file ([outputs](infra/build/README.md#what-ends-up-in-s3)); green's and blue's are part of every release and attached to its GitHub release ([releasing](docs/releasing.md#release-artefacts)) |
| Known vulnerabilities | Yocto `cve-check` for every build: the image's report (`-cve_<stamp>.json`) and a summary (`-cve-summary_<stamp>.md`: unpatched CVEs by severity) next to the SBOM, hashes in the build-info file; a short version is in the Build workflow's job summary. Evidence, not a gate. Kernel CVEs are assessed by version against the kernel's own CVE records: those fixed in a stable release of our kernel line (6.12) up to ours count as patched; the data's commit and date are in the build-info file ([yocto/README.md](yocto/README.md#kernel-cves)) |
| Vulnerabilities after the release | the SBOM re-scan workflow, every Sunday for the newest release or by hand for any: the release's SBOMs (Grype) and the Go modules at its tag (OSV-Scanner) against current data, and CISA's Known Exploited Vulnerabilities (KEV) catalogue. It reports the release's current state as a JSON report and a summary per variant (workflow artifact, job summary). A KEV match, an actively exploited CVE, fails the run and opens a `security` issue, the awareness the CRA's 24-hour reporting of actively exploited vulnerabilities starts from. No rebuild, no AWS ([releasing](docs/releasing.md#re-scan-of-released-sboms)) |
| Integrity / provenance | signed RAUC bundle; each released file checked against the SHA-256 in its build-info file; release manifest with the SHA-256 of every file, the tagged commit and the build's commit and stamp; release files locked in S3 (Object Lock) for `release_retention_days` ([releasing](docs/releasing.md)) |
| Tooling supply chain | Terraform and provider versions pinned and changed only in reviewed pull requests: lock files are read-only in every `terraform init`, their hashes are checked against HashiCorp's published ones, the CI action is pinned by commit SHA ([terraform-versions](docs/terraform-versions.md)) |
| Release record | annotated git tag `R<x.y.z>` and GitHub release: version, changelog, SBOM, CVE summary, manifest ([releasing](docs/releasing.md)); whether it is a security fix is not marked yet |
| Rollout audit log | who started or approved the rollout, target group, timestamps |
| Per-device update record | device, from/to version, slot, result (success / rolled back / failed), stored in S3 |
| Failed-update incident record | an aborted rollout opens a GitHub issue automatically, with the per-device results and logs, a postmortem template, and a check whether the failure has a security impact (that would make it reportable under the CRA) |

## Cost model

The cloud side is pay-per-use. Build instances exist only while a build runs. S3 holds
a few GB of bundles and caches. AWS IoT Core costs cents per month for a few devices,
and its things, certificates, thing groups and job history cost nothing while idle.
The Pis are the only always-on devices.

## Roadmap

| Phase | Content |
|---|---|
| 0. Foundation | AWS bootstrap (Terraform state, GitHub OIDC, IAM roles, S3 buckets), signing keys |
| 1. Image build | Yocto + RAUC for Pi 4 on ephemeral EC2 in CI, green/blue/red variants, demo web app, SBOM and CVE report |
| 2. Device update | A/B partition layout, RAUC, boot counting, health check (no hardware watchdog, see [Device image](#device-image)) |
| 3. Fleet backend | AWS IoT Core Jobs (decided in #69): device provisioning by claim, device agent, rollout and rollback workflows, fleet status; the health check's "the device has reached the cloud" |
| 4. Scenarios | regular update, manual rollback, automatic rollback |
| 5. Fleet scenarios | staged rollout, aborted rollout, second Pi (optional: QEMU virtual devices), audit log, incident record on aborted rollout |

## Repository layout

```
infra/              Terraform: bootstrap (applied by hand), storage, build host, fleet backend
yocto/              Yocto layers, machine/distro config, image recipes (green, blue, red-app-init, red-app-run, red-boot)
app/                demo web application (Go)
agent/              device agent (Go): provisioning by claim, IoT update jobs
fleet/              the fleet's allow-list (devices.txt) and the claim certificate's CSR
scripts/            helpers called by the Makefile
docs/               documentation, draw.io diagrams and the presentation
.github/workflows/  GitHub workflows: build, release, rollout, rollback, fleet status, infra
.claude/            the AI agent's rules (CLAUDE.md) and project skills
```

The OTA scenarios have no folder of their own: they are run with the
Rollout and Rollback GitHub workflows ([OTA scenarios](#ota-scenarios),
[docs/rollout.md](docs/rollout.md), [docs/rollback.md](docs/rollback.md)).

## Setting up from scratch

From an empty AWS account and a new GitHub repository to a Pi running
the demo. A person runs the `make` targets locally, with the AWS CLI
profile of the account and `gh`; after that, GitHub workflows do the
rest through OIDC. Each step links to its details.

1. **AWS bootstrap**, once, by hand: the Terraform state bucket, the GitHub
   OIDC provider, the CI roles, the permissions boundary and the cost cap.
   `make bootstrap-local`, `bootstrap-init`, `bootstrap-plan`,
   `bootstrap-validate`, `bootstrap-apply`, then `bootstrap-migrate`
   ([infra/bootstrap](infra/bootstrap/README.md#apply)).
2. **GitHub repository variables** for the roles and the state bucket:
   `make bootstrap-github-vars`.
3. **Rulesets** (repository admin): "Protect main" (changes only through
   pull requests, review threads resolved, the `branch-name` check
   required, no force push, no deletion), set in the repository settings;
   "Protect release tags" with `make release-tag-ruleset`
   ([docs/releasing.md](docs/releasing.md#one-time-setup)).
4. **Bundle signing**: `make pki-init`, move the CA key offline, then
   `make pki-github-secrets` creates the `release` environment (`main`
   only) with the signing key ([docs/signing.md](docs/signing.md#set-up-once)).
5. **Device secrets**: `make wifi-github-secrets` for the fleet's Wi-Fi
   ([docs/wifi.md](docs/wifi.md)); `make fleet-claim-init` and
   `make fleet-claim-github-secret` for the provisioning claim
   ([infra/fleet](infra/fleet/README.md#what-you-run-once)).
6. **Cost estimates on pull requests**: `make infracost-github-secret`
   ([infra/storage](infra/storage/README.md#cost-estimate-on-pull-requests-infracost)).
7. **Cloud stacks**: merging to `main` runs the Infra workflow, which
   applies storage, build and fleet with `demo-ota-apply`. Then store
   their outputs: `make storage-github-vars` and `make fleet-github-vars`.
8. **First build**: the Build workflow on `main` makes the five images,
   signs the bundles and writes the Wi-Fi and the claim into green's SD
   card image ([infra/build](infra/build/README.md#builds)).
9. **Pis**: flash green's card ([docs/wifi.md](docs/wifi.md#flashing)),
   add each Pi's serial number to `fleet/devices.txt` and merge
   ([docs/provisioning.md](docs/provisioning.md#adding-a-new-pi)). The
   Pi provisions itself and joins the fleet.

Then run the [OTA scenarios](#ota-scenarios) with the Rollout and
Rollback GitHub workflows.

## Related repositories

- [bootstrapRPI4](https://github.com/CloudConsultancies/bootstrapRPI4): a Raspberry
  Pi OS image for the same Pi, built with pi-gen
- [demoEmbeddedLinuxBuild](https://github.com/CloudConsultancies/demoEmbeddedLinuxBuild):
  a Buildroot image built in CI and deployed to GCE

## How we work

Work is planned as GitHub issues (templates: task, bug, demo scenario) and implemented on
`issue/N-short-name` branches, one pull request per issue. See
[.claude/CLAUDE.md](.claude/CLAUDE.md) for the full workflow and conventions.
Releases are numbered `R<x.y.z>` and made with the Release workflow; `R1.0.0`
marks the end of the roadmap ([docs/releasing.md](docs/releasing.md)).

The project's mandate (purpose, measurable objectives, scope, milestones,
budget, roles and the project manager's authority) is set out in the
[project charter](docs/project-charter.md), aligned with the PMBOK Guide,
8th edition.

The project presentation (LibreOffice Impress, about 30 minutes) explains the
goal, the architecture, the OTA scenarios and the AI-assisted way of working.
Its source is [docs/presentation/demo-ota.md](docs/presentation/demo-ota.md).
Every Impress template next to it, `template-<n>.otp`, makes a variant
with the same content: 0 without branding, 1 with the Cloud Consultancies
brand (a new variant needs only a new template). Every GitHub release has
each variant attached as PDF, `demo-ota-presentation_<n>_R<x.y.z>.pdf`
([docs/releasing.md](docs/releasing.md#release-artefacts)); `make
presentation-pdf` builds the `.odp` and PDF files locally in
`build/presentation/`. The title slide shows where a copy comes from: the
release tag (`R<x.y.z>`), or for a local build the commit's build stamp
(`2026-12-14_0801Z_82e44bf`, with `-dirty` if `docs/presentation` has
uncommitted changes) bottom left, and the date of the commit
(`December 14, 2026`, UTC) bottom right.

## License

demoOTA is open source under the [MIT license](LICENSE): anyone may use,
copy, change and redistribute it, as long as copies keep the copyright
and license notice, which names where it comes from.

Third-party parts keep their own licenses: the vendored Go modules in
`agent/vendor/` (each with its LICENSE file) and the Yocto layers that kas
fetches at build time (`yocto/kas/`). `boot.cmd.in` in
`yocto/meta-demo-ota/recipes-bsp/rpi-u-boot-scr/` is based on
meta-rauc-community's, also MIT.

The MIT license covers the code and documentation. Names and logos (the
Cloud Consultancies brand in `docs/presentation/template-1.otp`, the
Claude logo) belong to their owners and are not licensed.
