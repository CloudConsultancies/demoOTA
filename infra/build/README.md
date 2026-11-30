# Build host (EC2 spot)

The Yocto image needs more CPU and disk than GitHub-hosted runners offer,
and there are no local builds. Each build starts an **ephemeral spot
instance**, which terminates when the build ends. The download and sstate
caches live in S3 ([storage](../storage/README.md)). This stack defines
the builders. The [Build workflow](../../.github/workflows/build.yml)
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
| Outputs and log (`demo-ota-artifacts-*`) | `builds/<sha>/` | `branches/<sha>/`, expire after 7 days |
| Signing (#21) | yes | never |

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
| Launch templates `demo-ota-build`, `demo-ota-build-branch` | Identical apart from the instance profile and `BuildKind`. Ubuntu 24.04 LTS x86_64 (Canonical's public SSM parameter, resolved at plan time; the data source checks that the image is Canonical's). Default type `c6i.2xlarge` (`instance_type`, 8 vCPUs, 16 GiB). Spot, one-time, terminated on interruption. `InstanceInitiatedShutdownBehavior = terminate`. 150 GB gp3 root, encrypted, `DeleteOnTermination`. Public IPv4. IMDSv2 only, instance tags readable from the metadata. Tags `Project=demoOTA`, `BuildKind`, `Name` on the instance, volume, network interface and spot request. |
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
| push to `main` touching `yocto/`, `app/`, `scripts/build-host.sh` or the workflow; run by hand on `main` | main | `demo-ota-build` |
| run by hand on an `issue/*` branch: `gh workflow run build.yml --ref issue/N-...` | branch | `demo-ota-build-branch` |
| any other ref | none: `make build-kind` fails before AWS is touched | - |

Pull requests start no builds. To build an issue's Yocto changes before
the merge, run the workflow on its branch (pushed first).

One build runs at a time, main and branch alike (see [Capacity](#capacity)).
A running build is never cancelled. GitHub keeps at most one waiting run,
and a newer one replaces it.

### One build, step by step

1. `make build-kind REF=<ref>` gives the kind; the workflow assumes that
   kind's role for 6 h.
2. `make build-remote BUILD_KIND=<kind>`
   ([scripts/build-remote.sh](../../scripts/build-remote.sh)) starts a
   spot builder from the kind's launch template, with the tags
   `BuildCommit`, `BuildBranch` and `BuildRun` (the workflow run URL).
   When spot capacity is short it tries c6i, then c7i, then c7a.2xlarge.
3. On the builder, the launcher runs
   [scripts/build-host.sh](../../scripts/build-host.sh) at that commit. It:
   1. installs the Yocto host packages, the AWS CLI (snap) and kas at the
      version pinned in the Makefile (`make kas-version`);
   2. clones this repository at the commit into `/work/demoOTA`;
   3. **branch builds:** tries one write to the cache and stops unless S3
      denies it, so a wrong host role can't go unnoticed;
   4. syncs `downloads/`, `sstate-cache/` and `hashserv.db` (bitbake's
      hash equivalence DB) from the cache bucket into `/work`;
   5. runs `make image` as the unprivileged user `builder` (bitbake refuses
      root), with the image version in `DEMO_OTA_VERSION`;
   6. checks the image: `/etc/rauc/ca.cert.pem` in the ext4 rootfs is the
      committed CA certificate, and os-release has the version;
   7. uploads the outputs and `build-info.json`;
   8. **main builds:** syncs the caches back to S3.
4. Meanwhile `build-remote` prints the build log into the workflow log as
   the builder uploads it (about every minute). When the instance has
   terminated, it reads `status.json`, writes the job summary (kind,
   version, S3 location, step times) and exits with the build's exit code.
5. `make build-host-down BUILD_KIND=<kind>` runs last, also after a
   failure or a cancel.

If the builder disappears without a `status.json` (spot interruption, the
time limit, a launcher error), `build-remote` fails and shows the state
reason and the console output. Re-run the workflow.

### Version

`<YYYY.MM.DD>+<short sha>` for main builds and
`<YYYY.MM.DD>+<short sha>.branch` for branch builds (UTC date of the
build). It goes through kas `env:` into `DISTRO_VERSION`, so it shows up
as `VERSION` in `/etc/os-release`. `VERSION_ID` there has the `+`
replaced by `-`, because the os-release format doesn't allow `+` there.

### What ends up in S3

Under `s3://demo-ota-artifacts-<account ID>/<builds|branches>/<sha>/`:

| Object | Content |
|---|---|
| `demo-ota-image-raspberrypi4-64.rootfs.wic.bz2`, `.wic.bmap` | SD card image and its block map (flash with `bmaptool`) |
| `demo-ota-image-raspberrypi4-64.rootfs.ext4` | rootfs slot image, input of the RAUC bundle (#21) |
| `demo-ota-image-raspberrypi4-64.rootfs.manifest` and the other `rootfs.*` files of the deploy directory | package list, SPDX |
| `build-info.json` | commit, branch, build kind, version, build time, workflow run, builder, SHA-256 of every output |
| `runs/<instance ID>/build.log`, `status.json` | log and result of each run (exit code, failed step, seconds per step) |

The outputs of a later build of the same commit replace those of an
earlier one (the bucket keeps old versions for 7 days); each run keeps its
own log. The cache bucket holds `downloads/`, `sstate-cache/` and
`hashserv.db`, written by main builds only.

## Roles (in the bootstrap)

The GitHub roles live in [infra/bootstrap/build.tf](../bootstrap/build.tf),
so CI can't widen them. Each role may:

- launch instances (`ec2:RunInstances`) only:
  - from the launch template tagged with its own `BuildKind`;
  - as **spot**;
  - of an allowed type (`build_instance_types`: c6i, c7i, c7a.2xlarge);
  - with its own host instance profile (`ec2:InstanceProfile`, and
    `iam:PassRole` only for that role);
  - with `Project=demoOTA` and its own `BuildKind` as tags in the request;
  - from a Canonical AMI, with the demoOTA security group;
- create the account's spot service-linked role
  (`AWSServiceRoleForEC2Spot`) on first use, and no other;
- terminate, and read the console output of, only instances tagged with
  its own `BuildKind`;
- read and list its own prefix in the artifacts bucket (`builds/` or
  `branches/`), to fetch the log and outputs;
- describe EC2 resources.

The roles have **no** cache access. Only the host uses the cache. Their
sessions last up to 6 h, because a cold build can take up to the 5 h limit and GitHub
stops a job after 6 h. The bootstrap's `DenyChangingBootstrap` keeps
`demo-ota-apply` from changing them.

## Capacity

The account's spot vCPU quota (*All Standard Spot Instance Requests*,
L-34B43A08) is account-wide, shared with demoKubernetesCluster, and is 8.
A raise to 16 was denied on 2026-11-30 (the account is on the Free plan),
and the on-demand quota is 8 as well. The builders are therefore
**2xlarge** (8 vCPUs): **one builder at a time across both kinds**, so
the Build workflow uses one concurrency group for main and branch builds.
A build can't start while demoKubernetesCluster runs spot instances;
`make build-remote` then reports the quota.

With 8 vCPUs a cold build (empty sstate cache) can take most of the 5 h
time limit. `build-host.sh` therefore gives `make image` the time until
the scheduled power-off minus 40 min, then interrupts it. A main build
then still uploads the sstate of the finished tasks, so a re-run
continues from there; a cold start may take two runs. A branch build
can't write the cache, so the first build after the cache is created or
destroyed should be a main build. Warm builds are short.

When spot capacity is reclaimed, the build fails and is re-run. There is
no on-demand fallback (the roles allow only spot). c6a is not offered in
eu-north-1, so the other families are c7i and c7a.

## How it is applied

Like [storage](../storage/README.md#how-it-is-applied): the Infra
workflow plans it on pull requests (`demo-ota-plan`) and applies it on
`main` (`demo-ota-apply`), one stack after the other (`storage`, then
`build`). The bucket names follow the storage stack's convention
(`demo-ota-<purpose>-<account ID>`) and aren't read from its state.

**Before the first plan:** apply the bootstrap change from this issue
(`make bootstrap-plan`, `bootstrap-validate`, `bootstrap-apply`, then
`make bootstrap-github-vars` for the two new role ARNs). Without it, the
plan role can't read the public AMI parameter, and the apply role can't
create the security group.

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
| Spot builder, 2xlarge (8 vCPUs) | per second; ~$0.08–0.11/h on 2026-11-29 | ~$0.55 cold (5 h, maybe two runs), ~$0.15 warm (1 h) | ~$80 |
| 150 GB gp3 root | per GB-month while it exists | < $0.10 | ~$12 |
| Public IPv4 | per hour | ~$0.02 | ~$3.65 |
| Launch templates, roles, profiles, security group | no charge | - | - |

Nothing stays on between demos. The prices are unverified estimates, and
Infracost doesn't price instances that Terraform doesn't create.
