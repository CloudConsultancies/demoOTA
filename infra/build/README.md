# Build host (EC2 on-demand)

The Yocto image needs more CPU and disk than GitHub-hosted runners offer,
and there are no local builds. Each build starts an **ephemeral
on-demand instance**, which terminates when the build ends. Spot is not
possible in this account (see
[Why on-demand](#why-on-demand-not-spot)). The download and sstate caches
live in S3 ([storage](../storage/README.md)). This stack defines the
builders. The [Build workflow](../../.github/workflows/build.yml)
starts them (see [Builds](#builds)).

State: `s3://demo-ota-tfstate-<account ID>/build/terraform.tfstate`.

## Two kinds of build

| | **main** build | **branch** build |
|---|---|---|
| Started by | push to `main`, manual dispatch on `main` | manual dispatch on an `issue/*` branch only (never on push, never from pull requests or forks) |
| GitHub role (bootstrap) | `demo-ota-build`, trusts `ref:refs/heads/main` | `demo-ota-build-branch`, trusts `ref:refs/heads/issue/*` |
| Launch template | `demo-ota-build` (tag `BuildKind=main`) | `demo-ota-build-branch` (tag `BuildKind=branch`) |
| Instance profile | `demo-ota-build-host` | `demo-ota-build-host-branch` |
| Yocto cache (`demo-ota-cache-*`) | read and write | **read only** (writes explicitly denied) |
| Outputs and log (`demo-ota-artifacts-*`) | `builds/<stamp>/` | `branches/<stamp>/`, expire after 7 days |
| RAUC bundle | throwaway-signed under `unsigned/`, re-signed with the release key and uploaded to `builds/<stamp>/` | throwaway-signed under `unsigned/` only; the `release` environment refuses branches |

**Why branch builds can't write the cache:** branch code is unreviewed.
Whatever it writes into the sstate cache, later `main` builds reuse
without rebuilding, and that would end up in signed release images. A
branch build therefore reuses the sstate of the last `main` build but
never adds to it. The host's instance profile enforces this, so the
code on the builder can't get around it.

Only people with push access can create `issue/*` branches. Workflows
from forks get the subject `ref:refs/pull/N/merge`, which neither role
trusts. `chore/*` branches get no builds, because they don't touch the
image.

## What this stack creates

| Resource | Details |
|---|---|
| Launch templates `demo-ota-build`, `demo-ota-build-branch` | Identical apart from the instance profile and `BuildKind`. Ubuntu 24.04 LTS x86_64 (Canonical's public SSM parameter, resolved at plan time; the data source checks that the image is Canonical's). Default type `c6i.4xlarge` (`instance_type`, 16 vCPUs, 32 GiB). On-demand. `InstanceInitiatedShutdownBehavior = terminate`. 150 GB gp3 root, encrypted, `DeleteOnTermination`. Public IPv4. IMDSv2 only, instance tags readable from the metadata. Tags `Project=demoOTA`, `BuildKind`, `Name` on the instance, volume and network interface. |
| Instance profiles and roles `demo-ota-build-host`, `demo-ota-build-host-branch` | Permissions boundary `demo-ota-boundary`. Cache: list and read, plus write for `main`. Artifacts bucket: read and write under `builds/` or `branches/` only. Records bucket, KMS, Secrets Manager, SSM parameters and Private CA are explicitly denied, so no signing material is reachable. |
| Security group `demo-ota-build` | Default VPC. **No inbound rules** (no SSH, no SSM), all outbound (package mirrors, GitHub, Yocto upstreams, S3). |

There is no S3 VPC endpoint. EC2 to S3 in the same region costs nothing
over the internet gateway (there is no NAT gateway). An endpoint would
change the default VPC's route table, which other projects in the shared
account may use.

## The launcher and the time limit

The launch template's user data ([user-data.sh.tftpl](user-data.sh.tftpl))
is a fixed launcher. It:

1. schedules a power-off after `max_build_hours` (default 5 h). Because of
   the shutdown behaviour, this terminates the instance even if the build
   hangs;
2. reads the instance tags `BuildCommit` (a full commit SHA) and
   `BuildKind` (must match the template) through IMDSv2;
3. fetches `scripts/build-host.sh` at that commit from GitHub over HTTPS
   (the repository is public, so no token is needed) and runs it, with
   `BUILD_COMMIT`, `BUILD_KIND`, `CACHE_BUCKET`, `ARTIFACTS_BUCKET`,
   `OUTPUTS_PREFIX` and `REPOSITORY` set;
4. powers off when the script ends, whatever the outcome.

`make build-remote` starts a builder with the tags and never
overrides the user data. The launcher's output is in the console output
(`ec2:GetConsoleOutput`). `build-host.sh` uploads the build log under the
build's prefix.

The time limit is a safety net, not a guarantee: code on the builder runs
as root and could cancel the scheduled power-off. The workflow therefore
always runs `make build-host-down` at the end (see Teardown).

## Builds

The [Build workflow](../../.github/workflows/build.yml) runs `make`
targets only:

| Trigger | Build kind | Role |
|---|---|---|
| push to `main` touching `yocto/`, `app/`, `scripts/build-host.sh`, `scripts/bundle.sh` or the workflow; run by hand on `main` | main | `demo-ota-build` |
| run by hand on an `issue/*` branch: `gh workflow run build.yml --ref issue/N-...` | branch | `demo-ota-build-branch` |
| any other ref | none: `make build-kind` fails before AWS is touched | - |

Every build makes the five image variants green, blue, red-app-init,
red-app-run and red-boot ([yocto/README.md](../../yocto/README.md#image-variants)); the
workflow has no inputs.

Pull requests start no builds. To build an issue's Yocto changes before
the merge, run the workflow on its branch (pushed first).

A main build started by a push waits for the Infra run of the same
commit, if there is one (see step 2 below). One commit can start both
workflows: it touches `infra/` as well as an image path, or it changes
`scripts/build-host.sh`, which is a path of both. Without the wait, the
builder would start from the launch template before that commit's apply
(this happened after #31: the build ran into the old spot template).

One build runs at a time, main and branch alike (see [Capacity](#capacity)).
A running build is never cancelled. GitHub keeps at most one waiting run,
and a newer one replaces it.

### One build, step by step

1. `make build-kind REF=<ref>` gives the kind.
2. `make build-wait-infra`
   ([scripts/wait-infra.sh](../../scripts/wait-infra.sh)), before any AWS
   step. For a build started by a push it looks up the Infra run that the
   push of the same commit started:
   - none: the build goes on at once;
   - running or queued: it waits (checks every 20 s, at most 30 min), then
     goes on if the run succeeded;
   - failed, cancelled (also when a newer push replaced it in Infra's
     queue) or not finished in 30 min: the job fails here, before EC2, with
     a link to the Infra run in the log and the job summary.

   Runs by hand (`workflow_dispatch`, main or `issue/*`) don't wait.
   The bootstrap is applied by hand and is not part of this: changes to
   the build roles still need `make bootstrap-apply` before the merge.
3. The workflow assumes the kind's role for 6 h.
4. `make build-remote BUILD_KIND=<kind>`
   ([scripts/build-remote.sh](../../scripts/build-remote.sh)) starts an
   on-demand builder from the kind's launch template, with the tags
   `BuildCommit`, `BuildStamp` (the output folder name, see
   [What ends up in S3](#what-ends-up-in-s3)), `BuildBranch`, `BuildRun`
   (the workflow run URL) and `BuildVariants` (`VARIANTS`, default
   `ALL_VARIANTS` of the Makefile).
   When on-demand capacity for a type is short
   (`InsufficientInstanceCapacity`) it tries the next one, cheapest
   first: c6i, then c7i, then c7a.4xlarge.
5. On the builder, the launcher runs
   [scripts/build-host.sh](../../scripts/build-host.sh) at that commit. It:
   1. installs the Yocto host packages, the AWS CLI (snap) and kas at the
      version pinned in the Makefile (`make kas-version`);
   2. clones this repository at the commit into `/work/demoOTA`, and
      stops unless the `BuildStamp` tag is the commit's stamp;
   3. **branch builds:** tries one write to the cache and stops unless S3
      denies it, so a wrong host role can't go unnoticed;
   4. syncs `downloads/`, `sstate-cache/` and `hashserv.db` (bitbake's
      hash equivalence DB) from the cache bucket into `/work`;
   5. creates a throwaway, self-signed bundle signing key in
      `/work/build/throwaway-signing/` (new for every build, never
      uploaded), then runs `make image VARIANT=<variant>` for each image
      variant in the `BuildVariants` tag (`make build-remote VARIANTS=...`,
      default all five; see
      [yocto/README.md](../../yocto/README.md#image-variants)), as the
      unprivileged user `builder` (bitbake refuses root), with the
      variant's version in `DEMO_OTA_VERSION`. kas builds `demo-ota-image`
      and the bundle `demo-ota-bundle`, which is signed with the throwaway
      key. The variants use the same build directory, so they share the
      sstate: after the first one, only what depends on the variant and
      version is built again. Each build also writes the image's SBOM
      (`create-spdx`) and CVE report (`cve-check`, against the NVD
      database in `downloads/CVE_CHECK/`, updated at most once a day; the
      first fetch of the whole database, without an NVD API key, adds some
      20 to 40 min once). Each variant's outputs are copied off right
      after its build, because the next one writes the same deploy names,
      and the CVE report gets a Markdown summary
      ([scripts/cve-summary.py](../../scripts/cve-summary.py));
   6. **main builds:** syncs the caches back to S3 right away, also when
      `make image` failed or timed out. A step that fails later (checks,
      outputs) then can't lose the sstate;
   7. checks each variant's image: `/etc/rauc/ca.cert.pem` in the ext4
      rootfs is the committed CA certificate, os-release has the variant's
      version (see [Version](#version)), and `/etc/demo-ota/image` its
      version, colour and the commit. Each red is broken its way
      (red-boot: `/sbin/init` is the script that exits; red-app-init and
      red-app-run: their drop-in that breaks the web app is there, and
      only that one), and the others have no drop-in.
      The rootfs holds no Wi-Fi credentials: nothing in `/data`, no `ssid=`
      or `psk=` in `/etc`;
   8. writes a build-info file per variant and uploads the outputs under
      their published names, in a folder per variant; the bundles go under
      `<variant>/unsigned/`, green's SD card image without Wi-Fi under
      `green/no-wifi/`.
6. Meanwhile `build-remote` prints the build log into the workflow log as
   the builder uploads it (about every minute). When the instance has
   terminated, it reads `status.json`, writes the job summary (kind,
   version of each variant, S3 location, step times,
   then a short CVE summary of each variant: counts by severity and recipe,
   the 20 highest-scored unpatched CVEs, where the full summary is; GitHub
   drops a job summary over 1 MB) and exits with the build's exit code.
7. `make build-host-down BUILD_KIND=<kind>` runs next, also after a
   failure or a cancel.
8. `make bundle-fetch` downloads the throwaway-signed bundle and the
   build-info file of each variant and checks the bundle's SHA-256
   against it. `make bundle-check-unsigned` checks that each bundle
   carries the devices' compatible string (`demo-ota-rpi4`) and its
   variant's version, and that the CA keyring refuses its signature.
9. `make sdcard-fetch`, `make sdcard-wifi` and `make sdcard-upload` write
   the fleet's Wi-Fi into the data partition of green's SD card image, check
   where the key is and isn't, make a new block map, publish the card
   under its final name and delete the copy without Wi-Fi
   ([docs/wifi.md](../../docs/wifi.md)). Before AWS, `make wifi-check`
   has already failed the run if the Wi-Fi secrets are missing.
10. **Main builds only:** the job `sign` (environment `release`, no AWS)
   re-signs the bundles with the release key, and the job `publish` (role
   `demo-ota-build`) uploads each to `builds/<stamp>/<variant>/` and adds it
   to that variant's build-info file. See [docs/signing.md](../../docs/signing.md#how-ci-signs).

If the builder disappears without a `status.json` (the time limit, a
launcher error), `build-remote` fails and shows the state
reason and the console output. Re-run the workflow.

### Version

`<YYYY.MM.DD>+<short sha>.<variant>` for main builds and
`<YYYY.MM.DD>+<short sha>.<variant>.branch` for branch builds (UTC date of
the build), e.g. `2026.12.03+e36c315.blue` or `2026.12.03+e36c315.red-boot`.
The variants of one build differ only in this suffix. It goes through kas `env:` into `DISTRO_VERSION`, so it shows up
in `/etc/os-release` as:

- `VERSION="<version> (scarthgap)"`: Poky adds the distro codename;
- `VERSION_ID=<version>` with the `+` replaced by `-`, because the
  os-release format doesn't allow `+` there.

The image check requires both.

### What ends up in S3

Under `s3://demo-ota-artifacts-<account ID>/<builds|branches>/<stamp>/`,
in a folder per image variant: `green/`, `blue/`, `red-app-init/`,
`red-app-run/`, `red-boot/` (builds made before #52: `red/`; before #54:
`red-app/`).

The **stamp** is the commit's committer date in UTC and its short SHA,
plus `-branch` for branch builds, for example `2026-12-01_1432Z_e36c315`.
The folders sort by date in the S3 console. The stamp depends only on the
commit, so every job works out the same names on its own:
[scripts/build-stamp.sh](../../scripts/build-stamp.sh) defines them, and
`make build-stamp BUILD_KIND=<kind>` prints the stamp of `BUILD_COMMIT`
(default `HEAD`).

Every file is named `demo-ota-rpi4-<variant>-<what>_<stamp>.<ext>`. A file
passed on alone still says what it is, which variant and which build it
comes from. Yocto's own deploy name of each file is kept in the build-info
file.

| Object (in `<variant>/`) | Content |
|---|---|
| `green/demo-ota-rpi4-green-sdcard_<stamp>.wic.xz`, `.wic.bmap` | **green only:** SD card image with the fleet's Wi-Fi in its data partition, and its block map (same base name, so `bmaptool` finds the map); written by the build job ([docs/wifi.md](../../docs/wifi.md)). Flashing: [yocto/README.md](../../yocto/README.md#flashing-green) |
| `green/no-wifi/demo-ota-rpi4-green-sdcard-NO-WIFI_<stamp>.wic.xz`, `.wic.bmap` | the builder's card without Wi-Fi; the build job deletes it once the card above is up (the bucket keeps it as an older version) |
| `demo-ota-rpi4-<variant>-rootfs_<stamp>.ext4` | rootfs slot image, input of the RAUC bundle |
| `unsigned/demo-ota-rpi4-<variant>-bundle-UNSIGNED_<stamp>.raucb` | RAUC bundle signed with the build's throwaway key: no device installs it |
| `demo-ota-rpi4-<variant>-bundle_<stamp>.raucb` | **main builds only:** the same bundle signed with the release key (job `publish`) |
| `demo-ota-rpi4-<variant>-sbom_<stamp>.spdx.tar.zst` | SBOM of the image: SPDX 2.2 documents of the image, its packages and their recipes (Yocto `create-spdx`) |
| `demo-ota-rpi4-<variant>-cve_<stamp>.json` | CVE report of the image: every recipe in it with its CVEs from the NVD and their status (patched, unpatched, ignored), CVSS scores (Yocto `cve-check`) |
| `demo-ota-rpi4-<variant>-cve-summary_<stamp>.md` | summary of the CVE report: unpatched CVEs by severity, recipes without an NVD record, unpatched CVEs per recipe, the list of all unpatched CVEs ([scripts/cve-summary.py](../../scripts/cve-summary.py)); a short version (the 20 highest-scored) is in the job summary of the Build workflow |
| `demo-ota-rpi4-<variant>-rootfs_<stamp>.manifest` and the other `rootfs.*` files of the deploy directory | package list, test data |
| `demo-ota-rpi4-<variant>-build-info_<stamp>.json` | commit, branch, build kind, the variant (`variant`), its version and colour (`red` for every red), the failure mode (`red_mode`: `app-init`, `app-run` or `boot`, reds only), the variants of the run, stamp, output folder, build time, workflow run, builder, the data the kernel's CVE status is based on (`kernel_cve_status`: kernel version, vulns.git commit and date, [yocto/README.md](../../yocto/README.md#kernel-cves)), and for every output of the variant its SHA-256 and Yocto deploy name. For green, the build job replaces the card without Wi-Fi by the card with it and adds `sdcard_wifi` (config path, country, time, workflow run; no credentials). The job `publish` adds the signed bundle's hash and `signed_bundle` (signer, time, workflow run). The bucket keeps the earlier versions as older versions |
| `runs/<instance ID>/build.log`, `status.json` (in `<stamp>/`) | log and result of each run (exit code, failed step, version of each variant, seconds per step) |

The outputs of a later build of the same commit replace those of an
earlier one (the bucket keeps old versions for 7 days); each run keeps its
own log. The cache bucket holds `downloads/` (with the NVD database of
`cve-check` in `downloads/CVE_CHECK/`), `sstate-cache/` and
`hashserv.db`, written by main builds only.

## Roles (in the bootstrap)

The GitHub roles live in [infra/bootstrap/build.tf](../bootstrap/build.tf),
so CI can't widen them. Each role may:

- launch instances (`ec2:RunInstances`) only:
  - from the launch template tagged with its own `BuildKind`;
  - as **on-demand** (`ec2:InstanceMarketType`);
  - of an allowed type (`build_instance_types`: c6i, c7i, c7a.4xlarge);
  - with its own host instance profile (`ec2:InstanceProfile`, and
    `iam:PassRole` only for that role);
  - with `Project=demoOTA` and its own `BuildKind` as tags in the request;
  - from a Canonical AMI, with the demoOTA security group. EC2 reports
    Canonical's public AMIs with `ec2:Owner = amazon` (Canonical is a
    verified provider), so the role checks `ec2:Owner = amazon` and the
    image's account, `aws:ResourceAccount = 099720109477` (Canonical);

- terminate, and read the console output of, only instances tagged with
  its own `BuildKind`;
- read and list its own prefix in the artifacts bucket (`builds/` or
  `branches/`), to fetch the log and outputs;
- **`demo-ota-build` only:** write
  `builds/*/<variant>/demo-ota-rpi4-<variant>-bundle_*.raucb` and
  `builds/*/<variant>/demo-ota-rpi4-<variant>-build-info_*.json` for every
  image variant (`image_variants` in `build.tf`), to publish the bundles signed with the release key. The
  throwaway-signed `...-bundle-UNSIGNED_*` doesn't match;
- write `<prefix>/*/green/demo-ota-rpi4-green-sdcard_*.wic.xz`, `.wic.bmap`
  and `<prefix>/*/green/demo-ota-rpi4-green-build-info_*.json`, to publish
  green's SD card image with Wi-Fi, and delete
  `<prefix>/*/green/no-wifi/demo-ota-rpi4-green-sdcard-NO-WIFI_*`.
  The card without Wi-Fi doesn't match the write pattern. Nothing else in
  the bucket;
- describe EC2 resources.

The roles have **no** cache access. Only the host uses the cache. Their
sessions last up to 6 h, because a build may run up to the 5 h limit and GitHub
stops a job after 6 h. The bootstrap's `DenyChangingBootstrap` keeps
`demo-ota-apply` from changing them.

## Capacity

The account's on-demand vCPU quota (*Running On-Demand Standard (A, C,
D, H, I, M, R, T, Z) instances*, L-1216C47A) is account-wide, shared with
demoKubernetesCluster, and is 24 (raised on 2026-11-30, when the account
moved to the paid plan). The builders are **4xlarge** (16 vCPUs), for
speed: a builder costs about the same per build as a 2xlarge, because it
runs about half as long. Two builders (32 vCPUs) don't fit, so there is
**one builder at a time across both kinds**, and the Build workflow uses
one concurrency group for main and branch builds. While a build runs,
demoKubernetesCluster has 8 vCPUs left. A build can't start while
demoKubernetesCluster uses more than 8; `make build-remote` then reports
the quota (`VcpuLimitExceeded`).

A cold build (empty sstate cache) took 106 min on a c6i.2xlarge (8 vCPUs,
#33), far below the 5 h time limit. As a safety net, `build-host.sh` gives
`make image` the time until the scheduled power-off minus 40 min, then
interrupts it. A main build then still uploads the sstate of the finished
tasks, so a re-run continues from there. A branch build can't write the
cache, so the first build after the cache is created or destroyed should
be a main build. Warm builds are short.

c6a is not offered in eu-north-1, so the other families are c7i and c7a.

### Why on-demand, not spot

The builders were designed as spot instances (#19, #20). The first main
build failed before a builder started: `RunInstances` was refused by an
explicit deny in a service control policy (SCP) of the AWS Organization
the account belongs to. Its statement `DenySpotMarket` matches
`ec2:InstanceMarketType = spot` for every principal in the account. The
SCP is outside this project's control, so the builders run on-demand
(#30). An on-demand builder costs about 3–4 times as much per hour (see
[Cost](#cost)), but it is never reclaimed mid-build, so there are no
spot interruptions.

The SCP may have gone when the account moved to the paid plan
(2026-11-30); that hasn't been checked. The builders stay on-demand: at
the price of one build the savings of spot don't justify interruptions
(#34).

## How it is applied

Like [storage](../storage/README.md#how-it-is-applied): the Infra
workflow plans it on pull requests (`demo-ota-plan`) and applies it on
`main` (`demo-ota-apply`), one stack after the other (`storage`, then
`build`). The bucket names follow the storage stack's convention
(`demo-ota-<purpose>-<account ID>`) and aren't read from its state.

**Before the first plan:** apply the bootstrap change from #20
(`make bootstrap-plan`, `bootstrap-validate`, `bootstrap-apply`, then
`make bootstrap-github-vars` for the two new role ARNs). Without it, the
plan role can't read the public AMI parameter, and the apply role can't
create the security group. The switch to on-demand (#30) changes the
build roles as well: apply the bootstrap before the first on-demand
build, or the roles still allow only spot.

Locally, a human:

```sh
AWS_PROFILE=demo-k8s make infra-plan STACK=build
AWS_PROFILE=demo-k8s make infra-validate STACK=build   # IAM Access Analyzer, read-only
```

## Teardown

Builders terminate themselves: at the end of the build, or at the latest
after `max_build_hours`. Their volume and public IPv4 address go with
them. To stop builders by hand:

```sh
make build-host-down BUILD_KIND=main     # or branch: CI does this after every build
AWS_PROFILE=demo-k8s make build-host-down  # a human: both kinds
```

It terminates every builder of that kind that hasn't terminated yet (found
by the tags `Project=demoOTA` and `BuildKind`) and waits until they're
gone. The rest of this stack (launch templates, roles, security group)
costs nothing and stays between demos.

## Cost

| Resource | Pricing | Per build | Per month if left running |
|---|---|---|---|
| On-demand builder c6i.4xlarge (16 vCPUs); c7i ($0.764/h) and c7a ($0.879/h) as fallbacks | per second; $0.728/h (AWS Price List API, 2026-11-30) | ~$0.10 warm (~8 min, measured on 8 vCPUs, mostly fixed start-up time); ~$0.75 cold (~1 h, estimated from 106 min on 8 vCPUs); at most ~$3.64 (5 h limit) | ~$531 |
| 150 GB gp3 root | per GB-month while it exists | < $0.10 | ~$12 |
| Public IPv4 | per hour | ~$0.02 | ~$3.65 |
| Launch templates, roles, profiles, security group | no charge | - | - |

Nothing stays on between demos. Infracost doesn't price instances that
Terraform doesn't create. Compared with the monthly budget
(`budget_limit_usd` in [infra/bootstrap](../bootstrap/README.md)), a build
is small: even a builder that runs to its 5 h limit costs about $3.64.
