# Fleet status

One table shows the whole fleet: each device's thing groups, version,
colour, active slot, last job and its result, and when it last reported
(#77). There is no web UI: the table goes into workflow summaries, or the
terminal.

## Running it

- **Workflow:** Actions → **Fleet status** → Run workflow, on any branch.
  Input: after how many minutes without a report a device is shown as
  stale: 15, 30 (default), 60 or 120.
- **After a rollout or rollback:** the Rollout and Rollback workflows end
  with a *Fleet status* job that adds the table to their summary, also
  when the rollout or rollback failed.
- **Locally:** `make fleet-status`. It uses `AWS_PROFILE`, else the
  bootstrap profile, and reads only. `FLEET_STALE_MINUTES=60 make
  fleet-status` changes the stale limit; it refuses a limit below the
  minimum ([Stale devices](#stale-devices)).

In CI it runs as the read-only role `demo-ota-plan`, which every branch
may assume (`ReadOnlyAccess` covers the IoT reads). It doesn't use
`demo-ota-fleet`, which may create jobs but read no shadows.

## The table

```markdown
| Device | Groups | Version | Colour | Slot | Last job | Result | Last reported |
|---|---|---|---|---|---|---|---|
| `demo-ota-100000004dafefeb` | canary, fleet | 2026.12.08+abc1234.blue | blue | B | `demo-ota-rollout-…-canary` (install) | **SUCCEEDED** …green → …blue: slot B passed the health check: … | 2026-12-11 11:12Z (4 min ago) |
| `demo-ota-10000000f23db45a` | fleet, regular | 2026.12.08+abc1234.green | green | A | `demo-ota-rollout-…-fleet` (install) | **QUEUED** | **stale**: 2026-12-11 09:14Z (2 h ago) |
```

Where each column comes from:

| Column | Source |
|---|---|
| Device | every thing named `demo-ota-*` (`ListThings`) |
| Groups | the thing's groups without the `demo-ota-` prefix (`ListThingGroupsForThing`) |
| Version, Colour, Slot | the shadow's `state.reported` ([fleet-jobs.md](fleet-jobs.md#the-device-shadow)) |
| Last job, Result | the thing's newest job execution in IoT Jobs (by queue time): the authoritative result, and also a job the device never picked up (QUEUED, TIMED_OUT). When the shadow's `last_job` is the same job, it adds the from and to version and the reason (cut after 120 characters; the rollout and rollback summaries have it in full) |
| Last reported | when the agent last wrote `reported.version`: the shadow's metadata timestamp |

## Stale devices

A connected agent writes its reported state when it connects, at a job's
start and end, and every 10 minutes in between. A device whose last
report is older than the stale limit (default 30 minutes) is marked
**stale**: it is off, has no network, or its agent doesn't run. Its other
columns are what it last reported. A thing without a shadow (provisioned,
never connected with its own certificate) is stale with "never".

The stale limit is at least 15 minutes (`MIN_STALE_MINUTES` in the
script): the 10-minute heartbeat plus slack. The agent checks for its
heartbeat on a 30-second tick, so two reports of a healthy device can be
about 10.5 minutes apart; a limit of 10 or less would mark it stale just
before its next report (#109). `make fleet-status` refuses a shorter
limit, and the workflow offers only valid ones.

Fleet indexing, which would give the connection state directly, is not
used: it costs extra, and the shadow timestamp is enough.

## Cost

Per run, one `ListThings` and per device three reads (groups, shadow, job
executions): well under $0.01. The agent's heartbeat is about 4,300
shadow updates per device and month, also well under $0.01.

The logic is in [scripts/fleet-status.sh](../scripts/fleet-status.sh).
