# Rolling devices back

The **Rollback** workflow switches devices back to the image in their
other slot: the image they ran before their last update (#76). It sends a
`rollback` job to one thing group or one device and waits for every
device's result. It covers the README scenario *Manual rollback*
([OTA scenarios](../README.md#ota-scenarios)).

What each device does with the job:
[fleet-jobs.md](fleet-jobs.md#what-the-agent-does-with-a-rollback-job).
The rollback on the device, step by step, with a diagram:
[update-and-rollback.md](update-and-rollback.md#manual-rollback).

## Running a rollback

Actions → **Rollback** → Run workflow, on `main`, with:

| Input | What |
|---|---|
| Target | `canary` (default), `regular` or `fleet`: the thing group `demo-ota-<target>`; or `one device` |
| Thing | only for `one device`: its thing, `demo-ota-<serial number>` ([fleet/devices.txt](../fleet/devices.txt)) |

Only `main` can run it: the role `demo-ota-fleet` trusts only `main`, and
`make fleet-rollback` refuses another branch in GitHub Actions. It shares
its concurrency group with the Rollout workflow: one fleet operation at a
time, a second one waits.

There is no stage: every device in the target gets the job at once.

## What a device does

- Its other slot is **good** (`rauc status`): it makes that slot active
  (`rauc status mark-active other`), reboots, and reports **SUCCEEDED**
  once the slot's health check has passed. The web app shows the image
  of that slot, for example green again after blue.
- Its other slot is **not good**, for example marked bad after a red
  image fell back: **FAILED** with the reason, and nothing changes.
- The slot it switched to fails its health check now: the health check
  falls back, and the device reports **FAILED** from the slot it started
  in.

Each rollback job switches slots: a second rollback goes back to the
image the device ran before the first. After a fresh flash both slots
hold the same image, so a rollback is accepted and changes only the slot.

## The IoT job

| Setting | Value |
|---|---|
| Job ID | `demo-ota-rollback-<run ID>-<run attempt>` (a re-run gets a new ID) |
| Target | the thing group, as a snapshot (the devices in the group when the job is created), or the one thing |
| Document | `{"operation": "rollback"}` ([fleet-jobs.md](fleet-jobs.md#rollback)) |
| Abort | as for a rollout: **any** failed, rejected or timed-out execution cancels the job, from the first executed device on ([rollout.md](rollout.md#the-iot-job)) |
| Timeout | an execution still in progress after 30 minutes times out |
| Description | the target, who started the workflow and the run's URL |
| Tags | `Project=demoOTA`, `Operation=rollback` |

Every device of the target gets the job at once, so the abort cancels
only the executions that have not started yet: the devices already
switching finish.

`make fleet-rollback-wait` looks at the job every 20 seconds. After 45
minutes (`ROLLOUT_WAIT_MINUTES`) it cancels the job, for example when a
device is offline and its execution stays queued, and fails the workflow.
The workflow succeeds only if every device succeeded.

## Summary

The workflow writes the job into its summary (`make fleet-rollback-summary`),
the same table as a rollout's, with one line per device:

| Device | Result | From | To | Reason |
|---|---|---|---|---|
| `demo-ota-100000004dafefeb` | SUCCEEDED | `…blue` | `…green` | rolled back to slot A (…green), which passed the health check: … |

A last job adds the whole fleet's status ([fleet-status.md](fleet-status.md)).

## Make targets

The workflow only calls these. A human can run them too, with AWS
credentials that may create jobs:

```sh
make fleet-rollback GROUP=canary            # or regular, fleet
make fleet-rollback THING=demo-ota-100000004dafefeb
make fleet-rollback-wait ROLLBACK_JOB_ID=demo-ota-rollback-...
make fleet-rollback-summary ROLLBACK_JOB_ID=demo-ota-rollback-...
```

Exactly one of `GROUP` and `THING`. Without `ROLLBACK_JOB_ID`,
`make fleet-rollback` names the job `demo-ota-rollback-<UTC time>`. The
logic is in [scripts/rollout.sh](../scripts/rollout.sh) (`rollback`, and
the `wait` and `summary` the rollouts use).

## Role `demo-ota-fleet`

The rollouts' role ([rollout.md](rollout.md#role-demo-ota-fleet)). For
rollbacks it may also create jobs `demo-ota-rollback-*`, for demoOTA's
thing groups and for single things (`thing/demo-ota-*`: AWS authorizes
`CreateJob` on each target), and read and cancel them.

### One-time setup

Apply the bootstrap with the extended role before the first run:
`make bootstrap-plan`, `make bootstrap-validate`, `make bootstrap-apply`.
No new GitHub variable.

## Cost

IoT Jobs costs $0.003 per job execution: one per device, so a rollback
of one Pi costs $0.003. There is no download. List price from
`.claude/skills/cost-impact/prices.md`, checked 2026-11-27. Nothing keeps
running after the workflow ends.
