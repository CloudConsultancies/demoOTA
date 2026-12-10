# Project charter: demoOTA

| | |
|---|---|
| Project | demoOTA: Over-The-Air updates for a Raspberry Pi 4 fleet |
| Document | Project charter, version 1.0 (see [Approval and sign-off](#approval-and-sign-off)) |
| Owner | Project manager |
| Authorized by | Sponsor |
| Reference | PMI, *A Guide to the Project Management Body of Knowledge (PMBOK® Guide)*, 8th edition, 2025 (see [Alignment with the PMBOK Guide](#alignment-with-the-pmbok-guide-8th-edition)) |

This charter authorizes demoOTA as a project and gives the project manager
the authority to use the project's resources on it. It was drafted when the
project started and describes the project as it stands now: decisions already
taken (Yocto + RAUC, AWS IoT Core Jobs, provisioning by claim) appear as
constraints. It states the mandate only; the details live in the documents it
links to, chiefly [README.md](../README.md) and
[.claude/CLAUDE.md](../.claude/CLAUDE.md). Where they differ, those documents
are right and this charter is updated.

## Project purpose and background

Device makers have to update fleets of embedded devices in the field without
bricking them, and have to show regulators and customers how they do it.
demoOTA shows, on real hardware, how this is done in production: a
reproducible embedded Linux image built in the cloud, signed updates installed
into an inactive A/B slot, automatic recovery when an update fails, and staged
fleet rollouts that stop themselves, all driven from GitHub Actions and leaving
evidence behind.

Security runs through the whole design. An update mechanism can put new code
on every device in the field, so the demo shows it secured end to end: only
signed images are installed, devices and cloud authenticate each other over
encrypted links, private keys stay where they are created, and everything
stored is private and encrypted (see [NFR1 Security](#non-functional-requirements)).

The project exists to give a working, repeatable demonstration that an
audience can watch end to end, and a reference design that engineers can read.
The demo is not a product placed on the market; it still produces the evidence
a real product would need ([README, Compliance and
traceability](../README.md#compliance-and-traceability)).

The project is also run as an example of AI-assisted delivery. An AI coding
agent takes part in every step of the work: it drafts issues, checks them
against the code, implements, documents and reviews, following the project's
written workflows ([.claude/CLAUDE.md](../.claude/CLAUDE.md)). People take
every decision, merge every change and apply the infrastructure. The
presentation (#42) shows how this works.

There is no separate business case; this section stands in for it.

## Measurable objectives and success criteria

The main objective (O1) is the fleet rollout with automatic rollback; its
success criterion is the set of [OTA scenarios](../README.md#ota-scenarios)
with the green, blue and red images. The other objectives are properties the
whole project must have. An objective is met when its success
criterion is shown on real hardware from a GitHub Actions run, with no hands
on the device beyond power and the first flashing.

| # | Objective | Success criterion (measure) |
|---|---|---|
| O1 | **Fleet rollout with automatic rollback on failure** | All five [OTA scenarios](../README.md#ota-scenarios) pass:<br>1. *Regular update:* blue rolled out to a device running green; it installs into the other slot, reboots, the web app shows blue and the update is reported as succeeded.<br>2. *Manual rollback:* the rollback workflow switches the device back to its previous slot; the web app shows green.<br>3. *Automatic rollback:* each red image (red-boot, red-app-init, red-app-run) rolled out to a device on green or blue; the device falls back to the image it ran before, `/diag` shows the red slot as bad with the reason, and a failed update is reported. 3 of 3 variants pass.<br>4. *Staged fleet rollout:* blue rolled out to at least two devices; the canary group updates first, then the rest, and every device's status is visible.<br>5. *Aborted fleet rollout:* red-boot rolled out canary first; the canary rolls back automatically, the failure threshold stops the rollout, no other device is touched, and an incident issue is opened. |
| O2 | **Evidence for every release** | Every build stores an SBOM, a CVE report and a signed bundle; every rollout leaves an audit log and a per-device result ([Compliance and traceability](../README.md#compliance-and-traceability)). 100 % of releases and rollouts used in the demo. |
| O3 | **Cost within budget** | Monthly cloud spend stays under the cap (see [Pre-approved financial resources](#pre-approved-financial-resources)), and after a demo no paid resource is left running except those agreed. |
| O4 | **Secure by design** | Every NFR1 security requirement is met and shown: a bundle not signed by the project is refused by a device; device traffic uses mutual TLS with the device's own certificate; no private key is in the repository or in a long-lived cloud credential; every bucket is private and encrypted. |
| O5 | **Repeatable** | A demo can be rebuilt and rerun from `main` through `make` targets and CI only, with no long-lived cloud keys. |

## High-level requirements

The requirements are split into functional requirements (FR: what the
system does) and non-functional requirements (NFR: how well it must do it).
Security is the first NFR: an update mechanism is a way to run new code on
every device in the field, so it is the first thing an attacker would target.

### Functional requirements

| # | Requirement |
|---|---|
| FR1 | Build a Linux image for the Raspberry Pi 4 and its update bundles in CI, in five variants (green, blue and three red images). |
| FR2 | Install an update into the inactive slot of an A/B layout and activate it by an atomic switch. |
| FR3 | Fall back to the previous slot automatically when a new image does not boot or fails its health check; mark a slot good only after the health check passes. |
| FR4 | Switch a device back to its previous slot on request (manual rollback). |
| FR5 | Give every device its own identity at first boot (provisioning by claim), with one image for the whole fleet. |
| FR6 | Roll a release out to the fleet by device group, canary first, and stop the rollout automatically when updates fail. |
| FR7 | Report every device's version, active slot and last update result. |
| FR8 | Produce the evidence listed in [Compliance and traceability](../README.md#compliance-and-traceability) for every release and rollout, and open an incident issue when a rollout is aborted. |

### Non-functional requirements

**NFR1 Security.** Every link in the update chain is authenticated, and
nothing runs on a device unless it was signed by the project:

| # | Area | Requirement | How the project meets it |
|---|---|---|---|
| NFR1.1 | Secure communication | Device and cloud authenticate each other, and all traffic is encrypted. | MQTT to AWS IoT Core over TLS with a per-device X.509 certificate (mutual TLS); bundles downloaded over HTTPS (TLS 1.2 or newer) through a presigned URL valid for at most an hour, then checked against their SHA-256 from the job; the agent trusts only the Amazon root CAs built into it ([docs/provisioning.md](provisioning.md), [docs/fleet-jobs.md](fleet-jobs.md)) |
| NFR1.2 | Least privilege | Every identity can do only its own job. | A device may use only its own jobs and shadow topics; the claim certificate may only provision, and only serial numbers on the allow-list; CI roles trust only this repository, the apply role only `main`; every role the stacks create carries a permissions boundary ([infra/bootstrap](../infra/bootstrap/README.md), [infra/fleet](../infra/fleet/README.md)) |
| NFR1.3 | Secure image | A device installs only bundles signed by the project, and the image offers as little to attack as possible. | RAUC bundles signed in CI and checked against the CA keyring in the image; read-only root file systems; no login on the device (no SSH, root locked), only a read-only web page; SBOM and CVE report for every build ([docs/signing.md](signing.md), [README, Device image](../README.md#device-image)) |
| NFR1.4 | Key management | Private keys are created where they are used and kept out of the repository. | The signing CA key is encrypted and offline; the signing key is a secret of the `release` environment; each device creates its own private key, which never leaves it; CI uses OIDC, no long-lived cloud keys; the claim key can be rotated at once if it leaks ([docs/signing.md](signing.md), [docs/provisioning.md](provisioning.md)) |
| NFR1.5 | Secure storage | Stored artifacts, records and state are private, encrypted and kept. | Every S3 bucket encrypted at rest (SSE-S3), public access blocked, TLS-only access; versioning on the artifacts, records and Terraform state buckets; device keys stored with owner-only permissions on the data partition ([infra/storage](../infra/storage/README.md)) |

| # | Quality | Requirement |
|---|---|---|
| NFR2 | Reliability and recoverability | A failed update never leaves a device unusable: it falls back to the image it ran before, without anyone touching it. |
| NFR3 | Traceability | Every release and rollout can be traced to its commit, its SBOM, its signature, who started it and each device's result. |
| NFR4 | Reproducibility | Builds and demos run from `main` through `make` targets that CI calls, with pinned layer revisions; nothing depends on a developer's machine. |
| NFR5 | Cost | Cloud resources exist only while they are used, and spending stays under the cap (see [Pre-approved financial resources](#pre-approved-financial-resources)). |
| NFR6 | Operability | The same image boots from the SD card slot and a USB drive, joins the fleet Wi-Fi and needs no step after flashing; devices are checked over the network only. |

## Project description and boundaries

**In scope:** the device image and its variants, the demo web app, the device
agent, the cloud infrastructure for builds, storage and the fleet backend, the
CI workflows, the scenario runbooks, the documentation and the evidence they
produce. The architecture is in [README, Architecture](../README.md#architecture).

**Out of scope** (high-level boundaries; decided where a link is given):

- A product placed on the market, certification, or legal compliance with the
  CRA, UN R156 or NIS2 (the demo produces the evidence only).
- A hardware watchdog on the device (decided in #64; see [README, Device
  image](../README.md#device-image)).
- Always-on paid cloud resources, unless the sponsor agrees to one.
- hawkBit or another self-hosted update server (rejected in #69 in favour of
  AWS IoT Core Jobs).
- Hardware other than the Raspberry Pi 4, and fleets beyond a few devices.
- Production-grade device hardening: a secure element (TPM or crypto chip)
  for the device key, a verified (secure) boot chain, and an encrypted data
  partition. The [README, Device identity](../README.md#device-identity-fleet-provisioning-by-claim)
  explains what production would use instead of the shared claim certificate.
- A login on the device (no SSH, root locked); devices are checked over the
  network, through the web app's read-only `/diag`.

## Key deliverables

| Deliverable | Where |
|---|---|
| Yocto image with RAUC, five variants per build (green, blue, red-boot, red-app-init, red-app-run), signed bundles, SBOM and CVE report | [yocto/](../yocto/README.md), [Build](../infra/build/README.md) |
| PKI for bundle signing: offline root CA, signing certificate, keyring in the image | [docs/signing.md](signing.md) |
| Demo web app and device agent (Go) | `app/`, `agent/` |
| Cloud infrastructure in Terraform: bootstrap, storage, build, fleet | [infra/](../infra/) |
| CI workflows: build, rollout, rollback, fleet status | `.github/workflows/`, #75, #76, #77 |
| Scenario runbooks and scripts, one per OTA scenario | `scenarios/` (phases 4 and 5) |
| Documentation with diagrams | [README.md](../README.md), [docs/](.) |
| Evidence records: release records, rollout audit logs, per-device results, incident issues | S3 records bucket, GitHub releases and issues |
| Project presentation | #42 |

## Summary milestone schedule

The milestones are the phases of the [README roadmap](../README.md#roadmap),
in order. The project is self-paced, so the schedule fixes the sequence, not
dates. The status is as of the charter version below.

| Milestone | Content | Issues | Status |
|---|---|---|---|
| M0 Foundation | AWS bootstrap, storage, signing keys | #3, #4, #5 | Done |
| M1 Image build | Yocto + RAUC built in CI, image variants, web app, SBOM and CVE report | #18–#24, #30, #52, #54 | Done |
| M2 Device update | A/B layout, boot counting, health check, USB boot | #47, #49, #64 | Done |
| M3 Fleet backend | IoT Core Jobs, provisioning by claim, device agent, rollout and rollback workflows, fleet status | #69, #71–#74, #92 done; #75, #76, #77 open | In progress |
| M4 Scenarios | Regular update, manual rollback, automatic rollback (O1, scenarios 1–3) | not yet created | Planned |
| M5 Fleet scenarios | Staged and aborted rollout, second device, audit log, incident record (O1, scenarios 4–5; O2) | not yet created | Planned |
| Closure | Exit criteria met, teardown checked | | Planned |

## Overall project risk

Overall project risk is **moderate**. The technical risk on the device is
largely retired (M2 works on the Pi). What remains comes mostly from the
environment the project runs in: a shared cloud account, organization rules
the project does not control, and a demo on a single physical device.

| Risk | Effect | Response |
|---|---|---|
| The AWS account is shared with another project, and the budget counts the whole account's spend | The cap can be reached by the other project's costs and freeze demoOTA | Budget alerts at several thresholds; the freeze stops only demoOTA; tag-based filtering when the tag can be activated ([infra/bootstrap, Cost cap](../infra/bootstrap/README.md#cost-cap)) |
| The AWS Organization's service control policies change (spot instances are already denied; compute launches were blocked once) | Builds cannot start | On-demand builders; builds run only when needed; escalate to the organization's administrator |
| One physical device, and no login on it | A device failure or a broken image stops the demo, and diagnosis is over the network only | `/diag` endpoint, boot from SD or USB, automatic rollback; a second Pi or virtual devices for the fleet scenarios |
| Signing key exposure | Untrusted bundles could be installed on the whole fleet | Signing key only in a GitHub environment that only `main` may use; the CA key encrypted and offline, so the signing certificate can be revoked and replaced ([docs/signing.md](signing.md)) |
| Claim key leak (it is the same in every SD card image) | Someone could provision as a device on the allow-list and push the real device off the fleet | Claim policy limited to provisioning and the allow-list; the claim key is rotated at once if it leaks ([docs/provisioning.md, When the claim key leaks](provisioning.md#when-the-claim-key-leaks)); accepted for the demo |
| Physical access to a device or its SD card | The Wi-Fi password, the claim key and the device key can be read from the unencrypted data partition | Accepted for the demo (devices stay on the desk); a compromised device's certificate can be revoked in AWS IoT; production hardening is out of scope |
| Network at the demo venue (Wi-Fi, time sync) | Devices cannot reach AWS IoT Core, updates are not confirmed | Fleet Wi-Fi in the data partition ([docs/wifi.md](wifi.md)); the agent waits for the clock |
| Upstream changes (Yocto layers, kernel, AWS services) | Builds break or CVE counts rise | Layer revisions pinned in the kas lock file, CVE report on every build |

## Pre-approved financial resources

- **Cloud spend:** up to the monthly cost cap, the Terraform variable
  `budget_limit_usd`. The amount is stated once, in [infra/bootstrap, Cost
  cap](../infra/bootstrap/README.md#cost-cap); the pay-per-use model behind it
  is in the [README Cost model](../README.md#cost-model). At the cap, the
  budget action freezes the project's CI roles automatically.
- Every issue or pull request that adds cloud resources states its cost impact.
- Hardware (the Pis, SD cards, USB drives) and effort are outside this budget.

## Key stakeholders and roles

One person may hold several roles; the charter names roles only.

| Role | Interest and involvement |
|---|---|
| **Sponsor** | Owner of the repository and the cloud account on the project's side; authorizes the project and this charter, provides the budget (see [Sponsor](#sponsor-and-authority)) |
| **Project manager** | Accountable for delivering the objectives within scope and budget; owns this charter and the backlog |
| **Engineer** | Designs and builds the image, agent, infrastructure and workflows; an AI coding agent works under the engineer and the project manager through issues and pull requests, and never merges or applies infrastructure |
| **Audience** | Engineers, device makers and project managers watching the demo; judge whether the scenarios are convincing |
| **Reviewer** | Reviews pull requests and the evidence the demo produces; an AI review agent checks each pull request for defects first, and the reviewer weighs its findings and decides, never the agent |
| **Shared-account co-user** | The other project in the same AWS account; affected by, and affects, the account-wide budget |
| **AWS Organization administrator** | Sets the service control policies the project must work within |

## Sponsor and authority

The sponsor authorizes this charter and may:

- approve the charter and every change to it;
- set or raise the cost cap, and agree to any always-on paid resource;
- approve changes to scope beyond these boundaries (a new backend, new
  hardware, a product release);
- decide at closure whether the project succeeded, or cancel it.

## Project manager's assigned authority

The project manager is assigned at project start and may, without asking the
sponsor:

- decide what is worked on and in which order (issues move to Todo only by the
  project manager's decision);
- take technical decisions within the constraints below, recorded in the
  issue they belong to;
- approve and merge pull requests to `main`; nothing reaches `main` otherwise;
- apply the bootstrap infrastructure, start and tear down demo resources, and
  spend up to the cap;
- run demos and rollouts on the fleet.

The project manager escalates to the sponsor anything listed under
[Sponsor and authority](#sponsor-and-authority), and any risk that would push
spending over the cap.

## Assumptions and constraints

**Assumptions**

- At least one Raspberry Pi 4 is available; the fleet scenarios add a second
  Pi, or virtual devices if none is available.
- The AWS account and GitHub organization remain available to the project.
- The demo venue gives the devices Wi-Fi with internet access.

**Constraints** (decided; details in [.claude/CLAUDE.md](../.claude/CLAUDE.md)):

- Yocto with `meta-raspberrypi` and RAUC A/B updates; boot, two read-only root
  file system slots and a persistent data partition.
- The same image boots from the SD card slot and a USB drive.
- Automatic rollback on the device by boot counting and a health check; no
  hardware watchdog.
- One image for the whole fleet; devices provisioned by claim through AWS IoT
  fleet provisioning, with a private key that never leaves the device.
- Fleet backend: AWS IoT Core Jobs with a Go device agent.
- Cloud resources are cheap and ephemeral; builds on on-demand instances (spot
  is denied by the organization).
- The AWS account is shared: demoOTA keeps to its name prefix, tag and roles,
  and never touches the other project's resources.
- `make` is the single entry point; CI reaches AWS through OIDC; no secrets in
  the repository.
- `main` changes only through reviewed pull requests.

## Project exit criteria

**Close the project when:**

1. Objectives O1–O5 are met and the evidence of their last demo run is stored.
2. The documentation and the scenario runbooks match the code.
3. The teardown is checked: no paid resource runs except those the sponsor
   agreed to keep.
4. The sponsor accepts the result (see [Approval requirements](#approval-requirements)).

**Cancel or pause the project when** the sponsor decides so, for example when
the cloud account or the hardware is no longer available, or when the budget
cannot cover the remaining work. A paused project tears down its paid
resources as at closure.

## Approval requirements

- **Success** means objectives O1–O5 are met as measured above.
- **Who decides success:** the sponsor, after a demo run, against the
  objectives table.
- **Who approves the project and this charter:** the sponsor. A change to the
  charter is approved like any other change, by merging its pull request.

## Alignment with the PMBOK Guide (8th edition)

This charter follows the *PMBOK Guide*, 8th edition (PMI, 2025). In that
edition the charter is the output of the process that initiates a project or
phase, in the **Governance** performance domain: it formally authorizes the
project, links it to its justification, and gives the project manager authority
over the project's resources. The guide's charter elements were checked against
the 8th edition itself, not an earlier one. The text here paraphrases the guide;
nothing is quoted.

### Charter sections and the guide

| Charter section | Charter element in the guide | Performance domain |
|---|---|---|
| Project purpose and background | Project purpose | Governance |
| Measurable objectives and success criteria | Measurable objectives and related success criteria | Governance, Scope |
| High-level requirements: functional (FR) and non-functional (NFR), security first | High-level requirements | Scope, Risk |
| Project description and boundaries | High-level project description and boundaries | Scope |
| Key deliverables | Key deliverables | Scope |
| Summary milestone schedule | Summary milestone schedule | Schedule |
| Overall project risk | Overall project risk | Risk |
| Pre-approved financial resources | Pre-approved financial resources | Finance |
| Key stakeholders and roles | Key stakeholder list | Stakeholders, Resources |
| Sponsor and authority | Sponsor (or other person) authorizing the charter, and their authority | Governance |
| Project manager's assigned authority | Assigned project manager, responsibility and authority level | Governance, Resources |
| Assumptions and constraints | Not a charter element; see deviations | Governance |
| Project exit criteria | Project exit criteria | Governance |
| Approval requirements, Approval and sign-off | Project approval requirements | Governance, Stakeholders |

### The six principles in this project

| Principle | Where it shows in demoOTA |
|---|---|
| Adopt a Holistic View | Device, cloud, CI and compliance are designed together as one system |
| Focus on Value | Every objective is a scenario the audience can watch |
| Embed Quality Into Processes and Deliverables | Security built into the requirements (NFR1) rather than added later: signed bundles, mutual TLS, least-privilege identities, encrypted storage; a health check before a slot is marked good; SBOM and CVE report on every build; required checks on pull requests |
| Be an Accountable Leader | Decisions are recorded in issues; only the project manager merges; rollouts leave an audit log |
| Integrate Sustainability Within All Project Areas | Ephemeral cloud resources, a hard cost cap and a teardown after every demo |
| Build an Empowered Culture | Workflows are written down as shared procedures, and decisions are open to review in issues and pull requests |

### Deliberate deviations

- **Assumptions and constraints** have their own section. They are not a
  charter element in the guide, which keeps them in a separate assumption log;
  here the decided architecture is the main constraint, so it belongs in the
  mandate.
- **Out of scope** lists high-level exclusions. The guide places exclusions in
  the scope statement and keeps only boundaries in the charter; the list here
  stays short and names decisions only.
- **Requirements split into FR and NFR.** The guide asks for high-level
  requirements without prescribing a structure; the split makes the quality
  requirements, security above all, as visible as the functions.
- **No business case.** The guide treats it as an input to the charter; the
  purpose section stands in for it.
- **Roles, not names.** The guide names the sponsor and project manager; this
  public charter names roles only.
- **Milestones without dates.** The project is self-paced, so the schedule
  fixes the order of milestones only.
- **A full charter, not the adaptive variant.** The guide allows a lighter
  charter for adaptive projects; the roadmap here is phased, so the full set of
  elements is used.

## Approval and sign-off

The charter is approved when the sponsor merges the pull request that adds or
changes it; the merge commit records the date.

| Version | Date | Change | Approved by (role) |
|---|---|---|---|
| 1.0 | 2026-12-10 (drafted) | First version (#82) | Sponsor |
