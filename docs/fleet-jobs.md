# Update jobs: what the device does with an IoT job

A rollout or a rollback is an **AWS IoT job** for a thing group (README,
[Fleet backend](../README.md#fleet-backend-aws-iot-core-jobs)). On each Pi
the device agent `demo-ota-agent` receives the job, installs the bundle
with RAUC, reboots, and reports the result to AWS IoT once the health
check has decided (#74). This page is the contract between the workflows
that create jobs (rollout, [rollout.md](rollout.md); rollback #76) and
the agent.

The agent's provisioning and identity: [provisioning.md](provisioning.md).
The health check and boot counting: [boot-media.md, Health check](boot-media.md#health-check).
The update and both rollbacks as diagrams, with what each component decides:
[update-and-rollback.md](update-and-rollback.md).

## The job document

A JSON object with an `operation`. Every other field depends on it.

### `install`

```json
{
  "operation": "install",
  "version": "2026.12.08+abc1234.blue",
  "url": "${aws:iot:s3-presigned-url:https://s3.eu-north-1.amazonaws.com/demo-ota-artifacts-<account ID>/builds/<stamp>/blue/demo-ota-rpi4-blue-bundle_<stamp>.raucb}",
  "sha256": "<64 lowercase hex digits>"
}
```

| Field | What |
|---|---|
| `version` | the image version of the bundle, `<date>+<sha>.<variant>` (`.branch` for branch builds): `VERSION` in the image's `/etc/demo-ota/image` and the bundle's RAUC version. It names the variant, so green and blue of one build differ |
| `url` | the signed bundle in the artifacts bucket, as a **pre-signed URL placeholder**. IoT Jobs replaces it with a pre-signed HTTPS URL each time it hands the job to a device. The job must be created with a `presignedUrlConfig`: role `demo-ota-jobs-presign` (infra/fleet, allowed `s3:GetObject` on the signed bundles only) and `expiresInSec` (up to 3600) |
| `sha256` | the bundle's SHA-256, `signed_bundle.sha256` in the build-info file (`make bundle-sign` writes it) |

The agent refuses (FAILED) a document with a missing or malformed field,
or a `url` that is not `https://`. That happens when the job was created
without `presignedUrlConfig`, so the placeholder was not replaced.

### `rollback`

```json
{ "operation": "rollback" }
```

Switches a device back to the image it ran before. The rollback workflow
(#76) defines what exactly it does and adds it to the agent. Until then
the agent reports such a job FAILED with "not supported by this agent yet".

## What the agent does with an install job

1. **Gets the job.** The agent subscribes to `$aws/things/<thing>/jobs/notify-next`
   and asks for the next job (`$aws/things/<thing>/jobs/$next/get`) when it
   connects, when a notification arrives and after every reconnect.
   Notifications are only sent when the next job changes, so one missed
   while offline would otherwise be lost.
2. **Already running that version:** it reports **SUCCEEDED** at once,
   with no download and no reboot. Canaries that already got the release
   in the canary stage pass through the fleet stage this way
   ([rollout.md](rollout.md#stages)).
3. **IN_PROGRESS**, `statusDetails.phase` `downloading`. It downloads the
   bundle over HTTPS into `/data/demo-ota-agent/bundle.raucb`, trusting
   only the Amazon roots built into the agent, and checks its SHA-256.
4. `phase` `installing`: `rauc install`. RAUC checks the bundle's
   signature against the demoOTA CA ([signing.md](signing.md)) and its
   compatible string, writes the slot not booted and makes it the one
   U-Boot boots next. The download is deleted afterwards.
5. It saves the job in `/data/demo-ota-agent/job.json` (job ID, from and
   to version, from and to slot, the boot it installed in). `phase`
   `rebooting`, and `systemctl reboot`.
6. **After the reboot** the agent finds `job.json` and decides, before it
   takes any other job:

| Booted slot | Health check of the booted slot, this boot | Result |
|---|---|---|
| the new one | `passed` | **SUCCEEDED** |
| the new one | not run yet, or `waiting` | nothing yet; checked again every 30 s |
| the new one | `failed` | nothing yet: the health check marks the slot bad and reboots, and the old slot reports |
| the new one | no result after 20 min | **FAILED** ("no result of the health check") |
| the old one | (any) | **FAILED**: the device fell back |

After a fallback the reason says why. If the new slot's health file was
written after the install, the reason is its result (red-app-init,
red-app-run: "slot B's health check failed: the web app does not answer
/status; ..."). Otherwise the slot never reached the health check
(red-boot: "slot B did not boot, boot counting gave up on it"). An
update that boots and serves the web app but never reaches AWS IoT Core
fails the same way, with the reason "slot B's health check failed: cloud
not reached: ..." (#73): the agent in the new slot can't report, so the
old slot does. The Pi
has no clock that survives a reboot, so the agent tells old results
from new by the health file's `boot_id`, not by its time.

The agent removes `job.json` only after AWS IoT accepted the result. If the
result got no answer, it tries again after reconnecting.

A failed download, checksum or `rauc install` reports **FAILED** at once
and does not reboot. A job cancelled or timed out meanwhile is dropped:
AWS IoT rejects the agent's next update for it, and the agent stops
there.

If the agent stops between `rauc install` and the reboot, it asks for the
reboot again when it starts. If it stops earlier, before `job.json` is
written, the job is still IN_PROGRESS in AWS IoT, and the agent starts it
again from the download.

### `statusDetails`

Every update carries these, all strings (AWS IoT allows no other type):

| Key | Example |
|---|---|
| `operation` | `install` |
| `from_version`, `to_version` | `2026.12.08+abc1234.green`, `2026.12.08+abc1234.blue` |
| `from_slot`, `to_slot` | `A`, `B` |
| `phase` | IN_PROGRESS only: `downloading`, `installing`, `rebooting` |
| `reason` | SUCCEEDED and FAILED: why, in a sentence (500 characters at most) |

## The device shadow

The agent keeps the thing's classic shadow up to date, `state.reported`.
It writes it when it connects (version, colour and slot; `last_job` stays
as it is), when a job starts (`result` `IN_PROGRESS`), and when a job ends:

```json
{
  "version": "2026.12.08+abc1234.blue",
  "colour": "blue",
  "slot": "B",
  "last_job": {
    "id": "rollout-blue-1",
    "operation": "install",
    "result": "SUCCEEDED",
    "reason": "slot B passed the health check: the web app answers /status and was not restarted; slot marked good",
    "from_version": "2026.12.08+abc1234.green",
    "to_version": "2026.12.08+abc1234.blue",
    "time": "2026-12-08T12:03:10Z"
  }
}
```

The authoritative result per device is the job execution in IoT Jobs; the
shadow is the device's current state at a glance. A failed shadow update
is logged and not retried until the next one.

## On the device

| Path | What |
|---|---|
| `/data/demo-ota-agent/` | the agent's state directory (0700, created at boot by `tmpfiles.d/demo-ota-agent.conf`) |
| `/data/demo-ota-agent/job.json` | the job across the reboot; gone when no job is waiting for its result |
| `/data/demo-ota-agent/bundle.raucb` | the bundle during download and install only |
| `/data/demo-ota-health/<slot>` | demo-ota-health's result per slot, read by the agent |
| `/etc/demo-ota/image` | the running image's `VERSION` and `COLOUR` |

The service may write only `/data/fleet`, `/data/demo-ota-agent`, its
status file and the connected marker (`/run/demo-ota-agent/`). `rauc install` and `systemctl reboot` go over D-Bus: the RAUC
service writes the slot.

`http://<address>/diag` shows the current or last job under `agent.job`:

```json
"job": {
  "id": "rollout-blue-1",
  "operation": "install",
  "from_version": "2026.12.08+abc1234.green",
  "to_version": "2026.12.08+abc1234.blue",
  "phase": "done",
  "result": "SUCCEEDED",
  "reason": "slot B passed the health check: ..."
}
```

`phase` is `downloading`, `installing`, `rebooting`, `waiting for the
health check` or `done`. `result` and `reason` are set once it is done.

## Tests

`make agent-test` runs the state machine against fakes: AWS IoT Jobs and
the shadow, S3 as an HTTPS test server, and `rauc install` and the reboot.
A reboot is played by changing the slot, boot ID, image version and
health files and starting the agent again. The tests cover a successful
update, the same version, a failed health check and a slot that never
boots, failures before the reboot (checksum, download, install, document),
a cancelled job, a restart before the reboot, a result that gets no
answer, and the health check timeout.

## Cost

Only MQTT messages and shadow updates: about ten messages per device and
job, well under $0.01 per demo. The download is S3 data transfer out to
the internet: the first 100 GB a month are free across the account, and a
bundle is a few hundred MB.
