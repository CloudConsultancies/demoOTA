# CLAUDE.md

Demo of Over-The-Air (OTA) updates: a Raspberry Pi 4 (extendable to a
small fleet) running a Yocto + RAUC image built in AWS, with updates,
manual and automatic rollbacks (green / blue / red images) and staged
fleet rollouts driven from GitHub Actions. See README.md for the goal,
architecture, scenarios and roadmap.

## Principles

- **Cheap and ephemeral.** Cloud resources exist only for a demo and are
  destroyed afterwards. No always-on paid resources unless agreed. State a
  cost impact in any issue or PR that adds cloud resources.
- **Makefile is the single entry point.** CI calls `make` targets and does
  not duplicate logic in workflow YAML.
- **Traceable.** Every release and rollout leaves evidence (SBOM, signed
  bundle, audit log, per-device result); see README "Compliance and
  traceability". Releases are `R<x.y.z>` tags of `main` made by the
  Release workflow, `R0.y.z` until the roadmap is done, `R1.0.0` at its
  end (`docs/releasing.md`).
- **No secrets in the repo.** CI reaches cloud providers through OIDC (no
  long-lived keys); signing keys and tokens are GitHub secrets.

## Architecture constraints

- Image: Yocto (`meta-raspberrypi`) for the Raspberry Pi 4 (arm64), A/B
  updates with RAUC (`meta-rauc-community`). Bundles are signed in CI.
- Partitions: boot, rootfs A, rootfs B (read-only), data (persistent).
- Boot media: the same image boots from the SD card slot and from a USB
  drive (`docs/boot-media.md`). Never name a fixed device (`mmcblk0`,
  `mmc 0`): U-Boot uses `${devtype} ${devnum}`, Linux `/dev/demo-ota/*`.
- Automatic rollback is on the device: boot counting + health check;
  a slot is marked good only after the health check passes
  (`demo-ota-health`, never meta-rauc's `rauc-mark-good`). No hardware
  watchdog in the demo (decision on #64).
- One image for the whole fleet: nothing device-specific in the image.
  Devices are provisioned by claim (AWS IoT fleet provisioning): a
  provisioning-only claim certificate goes into the data partition from
  GitHub secrets like the Wi-Fi; on first boot the device creates its own
  private key (it never leaves the device), gets its certificate through a
  CSR and registers with its serial number against an allow-list (README
  "Device identity").
- The fleet's Wi-Fi (the same for every device) is not in the rootfs or
  any bundle: CI writes it from GitHub secrets into the data partition of
  the SD card image (`docs/wifi.md`).
- Yocto builds run on an ephemeral on-demand EC2 instance (the AWS
  Organization's SCP denies spot); downloads and sstate caches live in S3.
- Fleet backend: AWS IoT Core Jobs (decided in #69; hawkBit rejected). A
  small device agent in Go runs `rauc install` and reports the result after
  the health check; per-device status is in the device shadow.

## Workflows (project skills)

The repeated workflows are project skills in `.claude/skills/`. Each skill
holds the full procedure; follow it instead of improvising the steps.

| When | Skill |
|---|---|
| a task, bug or demo scenario comes up; "draft an issue" | `issue-draft`: draft in the chat, issue type and labels, create only after approval |
| "work on #N"; pushing or opening the PR for an issue | `work-on-issue`: start only on status Todo, check the issue against the code, status In progress / In review, branch naming, `Refs #N`, ask before pushing, PR with `Closes #N`, never merge |
| adding or changing a diagram | `drawio-diagram`: `docs/<name>.drawio.svg`, white background, text description, checker |
| an issue or PR adds or changes cloud resources | `cost-impact`: "Cost impact" section, teardown check, always-on needs agreement |

Repo facts the skills rely on:

- Work is tracked as GitHub issues (`gh` is installed and authenticated).
  Questions and decisions about an issue go into an issue comment as well
  as the chat.
- Issues carry GitHub's built-in issue status (Backlog, Todo, In progress,
  In review, Done, ...): not a label, not a Projects field. Set it with
  `.claude/skills/work-on-issue/set_status.sh N "<status>"`.
- `main` accepts changes only through PRs (ruleset "Protect main": no
  direct push, no force push, no deletion, review threads resolved). The
  `Branch name` workflow is a required check. Merged branches are deleted
  automatically.

## Environment

- Dev machine: ~8 GB RAM; docker and terraform are installed. Check
  before assuming other tools.
- AWS: the account is **shared with demoKubernetesCluster** (project
  `projectDemoK8S`). Region `eu-north-1`, CLI profile `demo-k8s`. demoOTA
  keeps apart by name prefix `demo-ota-*`, tag `Project=demoOTA` and roles
  that trust only this repository (`infra/bootstrap/README.md`).
- Access rules: use the `demo-k8s` profile locally only for **read-only**
  checks the user asks for (`describe`, `list`, `get`, `sts
  get-caller-identity`, `terraform plan`). Never apply, change or delete
  anything with it. The user applies `infra/bootstrap` (`make
  bootstrap-*`). CI uses only the OIDC roles `demo-ota-plan` (any branch,
  read-only) and `demo-ota-apply` (`main` only); never touch
  demoKubernetesCluster's resources.

## Gotchas

- `gh issue view N --comments` can fail with a "Projects (classic) is being
  deprecated" GraphQL error. Use `gh issue view N --json
  number,title,state,labels,body,comments` instead.
