<!--
Slide content for the demoOTA presentation (#42, #114). This file is the
source; a LibreOffice Impress file (.odp) is made from it with every
template next to it, template-<n>.otp: one variant each, the same content
(0 without branding, 1 Cloud Consultancies). The template's title slide
shows the build stamp or release tag and the date of the commit.

Format:
- `#`   title slide (one)
- `##`  section slide
- `###` general slide: bullets go on the slide
- `Notes:` speaker notes for the slide above (not shown on the slide)
- Two-space indent: a sub-point. **bold** and `code` are kept.
- `![alt](picture.svg){width=4cm}`: a picture (SVG or PNG) of that width,
  next to the bullets; several are stacked (a logo, screenshots).
- app-green.png and app-blue.png are screenshots of the web app on the
  Pis of the fleet (2026-12-14), app-red.png on red-app-run before it
  fails (2026-12-21).
- Diagrams are the existing draw.io files in docs/; the slides reuse them,
  so each diagram has one source. A slide with a diagram shows it on the
  right, its bullets on the left (or the diagram alone).

Only this file and the templates (template-<n>.otp) are in the repository.
`make presentation` builds build/presentation/demo-ota-presentation_<n>.odp
from them, `make presentation-pdf` also the PDFs (needs LibreOffice and
pdftotext). Every release attaches the PDFs (docs/releasing.md). Changes
made only in an .odp are lost at the next build.

Audience: engineers, device makers and project managers. Length: about 30
minutes, 29 slides.
-->

# demoOTA

Over-the-air updates for a Raspberry Pi 4 fleet

Notes: Today: how a fleet of embedded Linux devices is updated safely, the way it
is done in production, shown on real Raspberry Pis on the desk. We look at the
goal, the architecture, the update scenarios, how security and cost were built
in from the start, and how the project was delivered with an AI coding agent.

## Why OTA

Updating devices in the field, safely

Notes: First the problem, and what the demo sets out to show.

### Updating devices in the field

- Devices in the field cannot be visited: updates must arrive over the air
- An update replaces the **whole OS image** (kernel and root file system)
- A failed update must never brick a device
- The update channel can put code on every device: it must be secured
- Regulators and customers want evidence (CRA, UN R156, NIS2)

Notes: Device makers face all of these at once. Not an app update: everything
the bootloader starts is replaced, while the device's identity and settings on
the data partition stay. An update mechanism is the first thing an attacker
targets, so security is part of the design, not an add-on. The demo is not a
product on the market, but it produces the evidence a product would need.

### Goal and objectives

- **O1** Fleet rollout of the whole OS image, with automatic rollback on failure
- **O2** Evidence for every release and rollout
- **O3** Cost within budget
- **O4** Secure by design
- **O5** Repeatable from `main`, through `make` and CI only

Notes: These are the objectives in the project charter. O1 is the main one,
measured by five OTA scenarios that we will see later. An objective counts as
met only when it is shown on real hardware from a GitHub Actions run, with no
hands on the device beyond power and the first flashing.

## Architecture

GitHub Actions, AWS and the Pis

Notes: How the parts fit together, from the build to the device.

### Overview

![demoOTA architecture](../architecture.drawio.svg)

Notes: Three parts. GitHub Actions drives everything: build, release, rollout,
rollback, and it reaches AWS through OIDC, with no long-lived keys. AWS builds
the image on an ephemeral EC2 instance, stores the artifacts in S3 and
coordinates the fleet with IoT Core. Each Pi keeps an outbound MQTT/TLS
connection, downloads the bundle over HTTPS, installs it and reports back.

### The device image

- **Yocto** (`meta-raspberrypi`) + **RAUC**: the industry-standard embedded Linux stack
- **kas** sets up the Yocto build: layers and their pinned revisions in one file
- Partitions: boot | rootfs A | rootfs B | data (persistent)
- An update goes into the inactive slot, then an atomic switch
- **One image for the whole fleet**: nothing device-specific inside
- The same image boots from the SD card or a USB drive

Notes: Yocto gives full control of the image. kas checks out the layers at
the revisions pinned in its lock file, so every build is reproducible. RAUC
installs signed bundles into A/B slots. The data partition keeps the Wi-Fi, the device identity and logs
across every update and rollback. Since the image holds nothing per device, one
SD card image serves every Pi.

### Boot chain and health check

![Boot chain from power-on to a slot marked good](../boot-chain.drawio.svg)

- U-Boot decides which slot boots; each new slot gets a limited number of tries
- The health check alone decides whether a slot is good
- No cloud needed for an automatic rollback

Notes: Boot counting covers images that do not boot at all. The health check
covers images that boot but do not work: the web app must answer and stay up,
and a newly installed slot must also reach AWS IoT Core once. Only then is the
slot marked good. Otherwise the device falls back to the previous slot, on its
own.

### Fleet backend: AWS IoT Core Jobs

- A rollout is an IoT job for a thing group (canary, regular)
- A small device agent in Go: has **RAUC** install the bundle, reports after the health check
- Per-device status in the device shadow
- Identity by **provisioning by claim**: the device makes its own key at first
  boot, the key never leaves it, and an allow-list of serial numbers
- Serverless: nothing to start for a demo, costs nothing while idle

Notes: We chose IoT Core Jobs over Eclipse hawkBit. hawkBit has a web UI and a
ready RAUC client, but it is a server that would have to run for every demo.
The price is our own agent and a fleet status in GitHub workflow summaries instead of
a UI. In production the shared claim certificate would be replaced by a secure
element or a factory-installed certificate.

## Setting it up

From an empty AWS account to a Pi in the fleet

Notes: Before the first build, a person sets up AWS and GitHub once. After
that, GitHub workflows do everything. The README's "Setting up from
scratch" lists every step in order.

### Bootstrap: AWS

- Applied once, by a person, with `make bootstrap-*`: CI never runs it
- Terraform state in S3, the GitHub OIDC provider
- One role per CI job (plan, apply, build, release, fleet), each trusting only this repository
- A permissions boundary: no role a stack creates gets more than the apply role
- The monthly cost cap: at the cap, CI is frozen
- Then CI applies the other stacks (storage, build, fleet) from `main`

Notes: The bootstrap is the only part with broad rights, so a person applies
it from their machine, after IAM Access Analyzer has checked the planned
policies (`make bootstrap-validate`). It is also the only place where the
CI roles' permissions are defined, so the scope stays reviewable in one
file. Only the plan role works on every branch and is read-only; the roles
that change anything accept only `main`. From then on the Infra GitHub
workflow plans every pull request and applies on `main`.

### Bootstrap: GitHub

- Repository variables: role ARNs, bucket names, IoT endpoint, written by `make *-github-vars`
- Secrets, stored by `make` targets on stdin; none is in the repository:
  - the bundle signing key, in the `release` environment (`main` only)
  - the fleet's Wi-Fi and the provisioning claim key, for the SD card image
- Rulesets: **Protect main** (pull requests only, the branch-name check) and
  **Protect release tags**
- Then: the first build, flash green, add the Pi's serial number to the allow-list

Notes: Variables hold nothing secret; GitHub workflows cannot write them
with their own token, so a person stores them once from the Terraform
outputs. The secrets go to GitHub on stdin, so they never appear on a command line or in a log.
The signing key is limited to the `release` environment, which only `main`
may use, so a branch can never sign a bundle. The rulesets make `main`
change only through reviewed pull requests, and keep a release tag from being
moved or deleted. A new Pi is added by a pull request to the allow-list; it
then provisions itself.

## OTA scenarios

Update, rollback, fleet

Notes: The scenarios are the success criteria of objective O1.

### Five images from every build

![The web app on green](app-green.png){width=8.4cm}
![The web app on blue](app-blue.png){width=8.4cm}
![The web app on red-app-run](app-red.png){width=8.4cm}

- **green**: default image, flashed once
- **blue**: a regular, working update
- **red-boot**: broken, kernel panic; the boot counter falls back
- **red-app-init**: broken, the web app fails at every start
- **red-app-run**: broken, the web app fails after a while

Notes: Every build makes all five, so any scenario can be shown from one build.
The web app's page takes the image's colour, so the audience sees at a glance
which image is running: on the right green, then blue after the update, in
the other slot (B); below, red-app-run shortly after boot, before it fails.
The three reds break the device at three different points: boot, app
start, and later at run time.

### Regular update

![Update](../update.drawio.svg)

- The Rollout GitHub workflow creates a job; the Pi downloads and verifies the bundle
- RAUC installs it into the other slot; the Pi reboots
- Health check passes: the slot is marked good, the app shows **blue**

Notes: The bundle is checked twice: its SHA-256 from the job, and its signature
against the CA keyring built into the image. The agent reports success only
after the health check has passed, so "succeeded" means the new image really
works.

### Manual and automatic rollback

![Automatic rollback](../automatic-rollback.drawio.svg)

- **Manual**: the Rollback GitHub workflow switches a group or one device back to the
  other slot
- **Automatic**: red-boot, red-app-init, red-app-run all fall back to the image
  they ran before
- `/diag` shows the red slot as `bad`, with the reason; a failed update is reported

Notes: The manual rollback has its own diagram (manual-rollback.drawio.svg)
for questions. The automatic rollback needs no person and no cloud: it all
happens on the device. The device cannot be logged into, so `/diag` is how we
see what happened, over the network.

### Fleet rollouts

- **Staged**: the canary group first, then the rest of the fleet
- **Aborted**: red-boot to the canary; it rolls back, the failure threshold
  stops the rollout, the rest stay untouched
- An aborted rollout opens an incident issue in GitHub
- Fleet status: every device's version, slot, last job and result in one table

Notes: The fleet today is two Pis: one canary, one regular. The aborted rollout
is the scenario that matters most in production: a bad image reaches one
device, not the fleet.

## Secure, cheap and traceable by design

Decided at design time, not added later

Notes: Security and cost were part of every design decision from the first
issue, not a review at the end.

### Security from the design stage on

- Only bundles signed by the project are installed (offline root CA, signing
  key only for `main`)
- Mutual TLS between device and cloud, a certificate per device
- Private keys stay where they are created; CI uses OIDC, no long-lived keys
- Least privilege: every role (CI, device, claim) has only the permissions
  it needs; a device sees only its own jobs and shadow
- Private, encrypted storage; read-only root file system; no login on the device

Notes: These are the charter's security requirements NFR1.1 to NFR1.5. Each one
is shown in the demo, for example a device refusing a bundle we did not sign.
What the demo leaves to production: a secure element, secure boot and an
encrypted data partition.

### Vulnerabilities: at build time and after the release

- Every build: SBOM (SPDX) and CVE report (Yocto `cve-check`), kept with
  the release
- Every Sunday: the released SBOMs are scanned again against current data,
  no rebuild
  - Grype for the Yocto components, OSV-Scanner for the Go modules
  - Checked against CISA's catalogue of actively exploited CVEs (KEV)
- A KEV match is an emergency: the run fails and opens a `security` issue,
  so the team is notified at once
- Other findings are the state to work down, not an alarm
- Fixed by a new release, rolled out like any update

Notes: A CVE report shows the state on build day, but vulnerabilities keep
being found after a release is out. Under the EU Cyber Resilience Act a
manufacturer must handle vulnerabilities for the whole support period and,
from September 2026, report an actively exploited one within 24 hours of
becoming aware of it. The weekly re-scan is what makes us aware. The first
run on R1.0.1 found three actively exploited kernel CVEs: the kernel update
is the next release. The scanners run in pinned containers on GitHub's
runners, so it costs nothing.

### Cost from the design stage on

- Cloud resources exist only while used: the build host is an ephemeral EC2
  instance
- Pay-per-use: S3, serverless IoT Core; nothing always-on except the Pis
- Monthly cost cap (`budget_limit_usd`): at the cap, CI is frozen automatically
- Every issue or PR that adds cloud resources states its cost impact
- Build caches in S3 keep rebuilds fast and cheap

Notes: The cost cap is a Terraform variable; its amount is set in the bootstrap
stack. The AWS account is shared with another project, so the budget alerts
count the whole account. The fleet backend was chosen partly on cost:
serverless instead of a server to keep running.

### Evidence for every release

- SBOM (SPDX) and CVE report for every build
- Weekly re-scan of the released SBOMs; a report per run, an issue for an
  actively exploited CVE
- Signed bundle, release manifest with SHA-256 of every file
- Release files locked in S3 (Object Lock), GitHub release `R<x.y.z>`
- Rollout audit log and per-device result
- Incident issue when a rollout is aborted

Notes: This follows the EU Cyber Resilience Act, with notes on UN R156 and NIS2.
No regulation applies to a demo, but the evidence is the same a product would
need, and it is produced automatically, with no extra work per release.

## Working with AI

Design and implementation with an AI coding agent

Notes: This project is also an example of AI-assisted delivery. This section
shows how the work was shared between people and the agent, and what we
learned.

### An AI agent in every step

- Designs: the architecture and concepts, with proposals for the technologies
  (options, trade-offs, a recommendation)
- Drafts issues, and checks them against the code before work starts
- Implements: Yocto recipes, Go agent, Terraform, GitHub workflows
- Writes the documentation and the draw.io diagrams
- Reviews pull requests for defects
- People take every decision, merge every change and apply the infrastructure

Notes: The agent works like an engineer under the project manager, through
issues and pull requests. It starts with the design: it drafted the
architecture and the concepts (A/B updates, automatic rollback, provisioning
by claim) and proposed the technologies with their options and trade-offs,
for example Yocto and RAUC for the image, or AWS IoT Core Jobs over hawkBit
for the fleet backend. The person decides and the
decision is recorded in the issue.

### Way of working: the AI workflow

- `.claude/CLAUDE.md`: principles, architecture constraints, access rules
- Project skills: issue-draft, work-on-issue, drawio-diagram, cost-impact
- **Context is everything**: the agent knows only what is written down
  - rules, skills, the issue and its comments, the docs, a memory across chats
  - one chat per issue keeps the context focused
- The rules live in the repository and evolve through PRs like the code
- The AI workflow itself was defined and agreed together: the agent
  proposed, the project owner decided

Notes: Repeated work follows a written procedure instead of being improvised
each time, written as project skills in .claude/skills/: issue-draft drafts an issue in the chat and creates it only after
approval; work-on-issue covers status, branch, commits and the pull request,
and never merges; drawio-diagram gives one editable diagram plus a text
description; cost-impact adds a cost section to every cloud change. That
makes the agent's work predictable and reviewable. The quality of the work
depends on the context the agent gets: it starts every chat knowing nothing
beyond what is written in the repository, the issue and its memory notes.
That is why decisions go into issue comments, rules into CLAUDE.md, and
each issue gets its own chat, so unrelated work does not dilute the context.
When something goes wrong, the fix is often a change to a skill, a rule or
the context. The workflow was not given to the agent: it was worked out
together, the agent proposing and the project owner deciding.

### Where a person decides

- An issue starts only when a person sets it to **Todo**
- Questions and decisions go into issue comments, as well as the chat
- Push only after approval; a person merges
- The agent never merges, never applies infrastructure, never acts outside
  demoOTA's AWS scope
- Locally only read-only cloud access; CI roles trust only this repository

Notes: These stops keep control with people and leave a record. The issue
comments are the project's decision log. Infrastructure changes go through
OIDC roles in CI, and only `main` may apply.

### Lesson: reviewing must improve

- Today: the agent's PRs got only a rough review by one person
- The AI review checks each PR's diff, not the whole system
- Proposal: a second person, with another AI agent, reviews with the whole
  codebase in view
- Goal: catch the problems that live between changes, not only inside one

Notes: Speed of implementation moved the bottleneck to review. A diff can be
correct and still not fit the rest of the system. An independent reviewer
with a different agent and the whole code in view is the next improvement.

### Lesson: working on several issues in parallel

- Problem: one checkout means switching branches between issues
- Option: git worktrees, one folder per issue branch, one IDE window and one
  agent chat per folder
- Watch out: ignored local files (build output, Terraform state) do not carry
  over; create worktrees with plain `git worktree add` to keep our branch names
- Decision (2026-12-14): one checkout for now; worktrees when parallel work
  becomes common

Notes: Switching branches disturbs the open editor, the agent's chat and any
uncommitted work. With worktrees each agent edits only its own branch, and git
refuses to check out one branch in two folders. The editor's built-in agent
worktrees pick their own branch names and clean up regardless of uncommitted
work, so we would not use them.

### How this project was built

![Claude](claude-logo.svg){width=4cm}

- AI agent: **Claude Code**, Anthropic's coding agent
- Model: mostly **Claude Opus 5.5**
- Plan: **Claude Pro** (individual)
- IDE: **Grok Builder** (formerly Cursor), with the Claude Code extension
- From the idea to **R1.0.0** in about **three weeks**
- About **470 million tokens**, 98% of the output by Opus 5.5
- AWS costs during the three weeks of development: about **€10**
- Open source: **MIT license**, github.com/CloudConsultancies/demoOTA

Notes: The AI agent in every step of this project was Claude Code, running
in the Grok Builder IDE, formerly Cursor. Most of the work was done with the
model Claude Opus 5.5. From the first commit on 25 November 2026 to release
R1.0.0 took about three weeks: design, image, fleet backend, GitHub
workflows, documentation and this presentation. The agent ran on an
individual Claude Pro plan, about €15 per month. Over the three weeks the
agent used about 470 million tokens; most of them are cached context, re-read
on every turn, and only about 3 million are text the model wrote. A Pro plan
has usage limits that reset every few hours and weekly, not a token quota,
so there is no percentage to quote. The conclusion: the whole project ran on
a single Pro plan and never hit its usage limit, so for one person working
with this AI workflow, it is enough. The AWS spend over the
three weeks of development was about €10. Everything shown today is in the
demoOTA repository, open source under the MIT license: anyone may reuse it,
as long as they keep the notice that names where it comes from. Questions.
