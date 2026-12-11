# Rolling an update out to the fleet

The **Rollout** workflow rolls a signed bundle out to the fleet as AWS IoT
jobs, in two stages: first the canaries, then every device. If an update
fails on a canary, the rollout stops before it reaches the rest of the
fleet (#75). It covers the README scenarios *Regular update*, *Staged
fleet rollout* and *Fleet rollout aborted*
([OTA scenarios](../README.md#ota-scenarios)).

What each device does with the job: [fleet-jobs.md](fleet-jobs.md). The
update on the device, step by step: [update-and-rollback.md](update-and-rollback.md#update).

## Running a rollout

Actions → **Rollout** → Run workflow, on `main`, with:

| Input | What |
|---|---|
| Build stamp | the main build whose bundle is rolled out, e.g. `2026-12-10_1435Z_d06035e`: its folder `builds/<stamp>/` in the artifacts bucket. Every main build has a signed bundle of each variant. A release names its build's stamp in its manifest ([releasing.md](releasing.md#release-artefacts)) |
| Variant | `blue` (default), `green`, `red-app-init`, `red-app-run` or `red-boot` |
| Stages | `canary, then fleet` (default) or `canary only` |

Only `main` can run it: the role `demo-ota-fleet` trusts only `main`, and
`make fleet-rollout` refuses another branch in GitHub Actions. Branch
builds have no signed bundle, so they can't be rolled out. One rollout
runs at a time; a second one waits for the first.

## Stages

1. **Canary stage.** A job for the thing group `demo-ota-canary`. The
   workflow waits until every canary has a result.
   - Every canary succeeded: go on to the fleet stage.
   - A canary failed, the job was aborted, or it was not done within
     45 minutes: the rollout stops. The fleet stage doesn't start, and
     no device outside the canary group gets the job.
2. **Fleet stage**, only with `canary, then fleet`. A job for
   `demo-ota-fleet`, which holds every device. The canaries already run
   the new version: the agent reports their executions SUCCEEDED at once,
   without a download or a reboot ([fleet-jobs.md](fleet-jobs.md#what-the-agent-does-with-an-install-job)).
   The other devices install the update. The stage succeeds only if every
   device succeeded.

Each stage is a job of the workflow, so a stopped rollout shows the fleet
stage as skipped.

Which device is a canary comes from [fleet/devices.txt](../fleet/devices.txt)
when it first provisions ([infra/fleet](../infra/fleet/README.md#groups)).
Today the first Pi is the canary and the second one is regular.

## The IoT job

`make fleet-rollout` reads the variant's build-info file
(`builds/<stamp>/<variant>/demo-ota-rpi4-<variant>-build-info_<stamp>.json`)
and creates a job:

| Setting | Value |
|---|---|
| Job ID | `demo-ota-rollout-<run ID>-<run attempt>-<canary\|fleet>` (a re-run gets new IDs) |
| Target | the thing group, as a snapshot: the devices in the group when the job is created |
| Document | `install` with `version`, the bundle's `url` as a pre-signed URL placeholder and its `sha256` ([fleet-jobs.md](fleet-jobs.md#install)). Both come from the build-info file; a build without a signed bundle is refused |
| Pre-signed URL | role `demo-ota-jobs-presign`, URL valid for 1 hour |
| Abort | **any** failed, rejected or timed-out execution cancels the job, from the first executed device on |
| Timeout | an execution still in progress after 30 minutes times out (the agent waits up to 20 minutes for the health check, plus the download and install) |
| Description | version, group, who started the workflow and the run's URL |
| Tags | `Project=demoOTA`, `BuildStamp`, `Variant` |

About the abort threshold: AWS describes it both as "met" and as
"exceeded". A threshold of 0 % could cancel a job after its first success,
so the job uses 0.01 %, the smallest value allowed. One failure clears it,
and a clean run never reaches it.

Without a rollout rate, every device of a stage gets the job at once. So
in the fleet stage, the abort can't keep the others from starting: it
cancels the executions that haven't started yet. The canary stage is what
protects the fleet.

`make fleet-rollout-wait` looks at the job every 20 seconds. After 45
minutes (`ROLLOUT_WAIT_MINUTES`) it cancels the job, for example when a
device is offline and its execution stays queued, and fails the stage.
A device that has started its update finishes it.

## Summary

Each stage writes its job into the workflow summary
(`make fleet-rollout-summary`): the job ID, its status (and why it was
cancelled), the description with who started the workflow, and one line
per device:

| Device | Result | From | To | Reason |
|---|---|---|---|---|
| `demo-ota-100000004dafefeb` | SUCCEEDED | `…green` | `…blue` | slot B passed the health check: … |

From, to and the reason are the agent's `statusDetails`. A device that
never started has only a status (QUEUED, CANCELED). The device shadow
keeps the same result as `last_job` ([fleet-jobs.md](fleet-jobs.md#the-device-shadow)).

A last job adds the whole fleet's status, also when a stage failed: each
device's version, slot, last job and when it last reported
([fleet-status.md](fleet-status.md)).

## Make targets

The workflow only calls these. A human can run them too, with AWS
credentials that may create jobs:

```sh
make fleet-rollout GROUP=canary VARIANT=blue BUILD_STAMP=2026-12-10_1435Z_d06035e
make fleet-rollout-wait ROLLOUT_JOB_ID=demo-ota-rollout-...
make fleet-rollout-summary ROLLOUT_JOB_ID=demo-ota-rollout-...
```

`VARIANT` must be given: its default for image builds (green) is never
used for a rollout. Without `ROLLOUT_JOB_ID`, `make fleet-rollout` names
the job `demo-ota-rollout-<UTC time>-<group>`. The artifacts bucket and
the presign role default to the account's (`AWS_ARTIFACTS_BUCKET`,
`FLEET_JOBS_PRESIGN_ROLE_ARN`). All logic is in
[scripts/rollout.sh](../scripts/rollout.sh).

## Role `demo-ota-fleet`

In the bootstrap ([fleet.tf](../infra/bootstrap/fleet.tf), [infra/bootstrap](../infra/bootstrap/README.md)).
Only `main` of this repository can assume it. It may:

- read the build-info files under `builds/` (not the bundles: devices get
  them through the pre-signed URL);
- create jobs `demo-ota-rollout-*` for demoOTA's thing groups, with tags,
  and read and cancel them;
- the same for rollback jobs `demo-ota-rollback-*`, also for single things
  ([rollback.md](rollback.md));
- read the executions of these jobs on demoOTA's things;
- pass `demo-ota-jobs-presign` to AWS IoT.

It can't change things, groups or S3, and can't delete jobs. The budget
freeze covers it ([Cost cap](../infra/bootstrap/README.md#the-freeze)).

### One-time setup

1. Apply the bootstrap with the new role: `make bootstrap-plan`,
   `make bootstrap-validate`, `make bootstrap-apply`.
2. `make bootstrap-github-vars`: stores `AWS_FLEET_ROLE_ARN`.
3. `FLEET_JOBS_PRESIGN_ROLE_ARN` exists already (`make fleet-github-vars`,
   [infra/fleet](../infra/fleet/README.md#what-you-run-once)).

## Not yet

- The S3 audit log of a rollout and the incident issue when a rollout is
  aborted come in phase 5 ([roadmap](../README.md#roadmap)). Until then,
  the workflow summary and the IoT job history are the record.
- Moving a device between the canary and the regular group: no step for
  it in the demo. A device keeps the role it got when it first
  provisioned.

## Cost

IoT Jobs costs $0.003 per job execution. A staged rollout to the two Pis
has three executions (one canary job, a fleet job with two devices): about
$0.01. Bundle downloads count as S3 data transfer out ($0.09 per GB after
the account's 100 GB a month free); a bundle is a few hundred MB, so a
rollout normally stays within the free amount. These are list prices
from `.claude/skills/cost-impact/prices.md`, checked 2026-11-27. Nothing
keeps running after the workflow ends, and the role costs nothing.
