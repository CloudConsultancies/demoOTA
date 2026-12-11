# Boot, update and rollback: who does what

How a demoOTA device boots, how an update gets installed, and how each kind
of rollback happens. For every step the page says which component triggers
it, and whether it needs the cloud. The details are in other pages, linked
from each section:

- boot chain, boot counting, health check: [boot-media.md](boot-media.md#how-it-works)
- job document, what the agent does with a job, what it reports: [fleet-jobs.md](fleet-jobs.md)
- the agent's identity: [provisioning.md](provisioning.md)
- bundle signing: [signing.md](signing.md)

The diagrams use the same colours. A step **on the device, no cloud** has a
grey border. A step that **needs AWS** has an orange border and a "needs AWS"
tag. **State** (a file and what it holds) is light blue. A **planned** step,
not built yet, has a dashed border.

In short:

- **U-Boot alone decides which slot boots.** A fallback after a failed boot
  is U-Boot's: the slot has no tries left, so U-Boot boots the next slot in
  `BOOT_ORDER`.
- **The health check alone decides whether a slot is good.** It runs on the
  device and marks the slot good, or bad and reboots.
- **RAUC decides nothing about slots.** It checks and installs bundles, and
  marks and switches slots when the health check or the agent asks it to.
- **The agent runs jobs and reports results.** It never decides whether a
  slot is good: it reads the health check's result.
- **The cloud is never needed for an automatic rollback.** A missing cloud can
  even cause one: a new slot must reach AWS IoT Core. Only the report of the
  result needs AWS.

## Roles

| Component | Decides | Does | State it keeps, and where |
|---|---|---|---|
| **Pi bootloader** (in the Pi's EEPROM) | which disk to start from: the SD card, then USB (its own boot order, [The Pi's boot order](boot-media.md#the-pis-boot-order)) | loads the firmware, `config.txt` and U-Boot from partition 1 of that disk | its boot order setting in the EEPROM; no update changes it |
| **U-Boot + `boot.scr`** | which slot boots: the first in `BOOT_ORDER` with tries left | hands over to the disk the firmware started from, counts the slot's tries down, loads its kernel, passes `root=PARTUUID=…` and `rauc.slot=A\|B`; when no slot has tries left, resets both to 3 and restarts | `uboot.env` on partition 1 of the boot disk: `BOOT_ORDER`, `BOOT_A_LEFT`, `BOOT_B_LEFT` |
| **Linux / systemd** | whether the web app is restarted (`Restart=on-failure`) | mounts `/` read-only, `/boot` and `/data`; starts the web app, the agent and the health check; restarts the web app when it fails | nothing kept across a boot: the web app's restart count (`NRestarts`) and `/run` start empty on every boot |
| **RAUC** | only whether a bundle is accepted: its signature chains to the demoOTA CA, and its compatible string matches | `rauc install`: writes the slot not booted and makes it first in `BOOT_ORDER` with 3 tries; on request marks a slot good (tries back to 3) or bad (tries 0, out of `BOOT_ORDER`), or makes the other slot active; shows each slot's status | the boot counters in `uboot.env` (through `fw_setenv`); `/data/central.raucs`: what it installed into each slot (version, time, transaction) |
| **`demo-ota-health`** | whether the booted slot is good | once per boot: checks the web app after 60 s; on a new slot also waits up to 300 s for the agent's connect to AWS IoT Core; then marks the slot good, or marks it bad and reboots, or only reboots | `/data/demo-ota-health/A` and `B`: the last result per slot (state, reason, boot ID, the install it passed with) |
| **Device agent** `demo-ota-agent` | whether a job succeeded: from the booted slot and the health check's result | registers the device (once); connects to AWS IoT Core; gets jobs; downloads the bundle, runs `rauc install`, reboots; for a rollback, checks that the other slot is good and makes it active (`rauc status mark-active other`), reboots; reports the result and updates the shadow | `/data/fleet/`: its key, certificate and thing name; `/data/demo-ota-agent/job.json`: the job across the reboot; `/run/demo-ota-agent/connected`: connected during this boot (read by the health check) |
| **AWS IoT Core Jobs** (fleet backend) | which devices get which job: a thing group or one thing; for a rollout or a rollback also the abort threshold ([rollout.md](rollout.md), [rollback.md](rollback.md)) | hands the job document to each device, with a pre-signed URL for the bundle; collects each device's result | the job and one job execution per device (status, `statusDetails`); the device shadow: version, colour, slot, last job |

There are two settings called boot order: the Pi bootloader's, which picks
the **disk**, and `BOOT_ORDER` in `uboot.env`, which picks the **slot**. On
this page `BOOT_ORDER` always means the slot order.

## Boot chain

![Boot chain from power-on to a slot marked good](boot-chain.drawio.svg)

*Source: [boot-chain.drawio.svg](boot-chain.drawio.svg) is an editable draw.io
diagram (VS Code extension `hediet.vscode-drawio`, or app.diagrams.net).*

Everything here runs on the device. Only step 7, on a new slot, needs AWS.

1. **Pi bootloader** (EEPROM): tries the SD card, then USB, and loads the
   firmware, `config.txt` and U-Boot from partition 1 of the first disk it
   finds.
2. **U-Boot** runs the first `boot.scr` it finds (SD card before USB). It
   sets `devtype` and `devnum` to that disk.
3. **`boot.scr`** hands over to the other disk's script if the firmware
   started from that disk. It reads the counters from `uboot.env` on this
   disk, picks the first slot in `BOOT_ORDER` with tries left, counts its
   tries down by one and writes the counters back. If no slot has tries left,
   it resets both to 3 and restarts.
4. **The kernel** of that slot starts (partition 2 for A, 3 for B), with
   `root=PARTUUID=…` and `rauc.slot=A|B`. A kernel panic reboots the Pi, back
   to step 1.
5. **systemd** mounts `/` read-only, `/boot` and `/data`, and starts the web
   app and the device agent. The agent connects to AWS IoT Core over
   MQTT/TLS (after the clock is set) and writes
   `/run/demo-ota-agent/connected`.
6. **The web app** answers on port 80. systemd restarts it when it fails.
7. **`demo-ota-health`** checks after 60 s that `/status` answers and the
   web app was not restarted. On a new slot only (one RAUC installed and that
   has not passed yet), it also waits up to 300 s for the agent's connected
   marker. It writes its result to `/data/demo-ota-health/<slot>`.
   - **Passed:** `rauc status mark-good booted`. The slot's tries go back
     to 3, and the slot is kept.
   - **Failed, and the other slot is good:** `rauc status mark-bad booted`,
     then reboot. U-Boot boots the other slot.
   - **Failed, and the other slot is not good:** reboot only. U-Boot counts
     down this slot's tries as for any failed boot.

Details: [How it works](boot-media.md#how-it-works),
[Boot counting](boot-media.md#boot-counting-and-marking-a-slot-good),
[Health check](boot-media.md#health-check).

## Update

![Update from an IoT job to a slot marked good](update.drawio.svg)

*Source: [update.drawio.svg](update.drawio.svg) is an editable draw.io
diagram (VS Code extension `hediet.vscode-drawio`, or app.diagrams.net).*

The device starts in slot A; the update goes into slot B. Steps 1–3, 7 and 8
need AWS. Steps 4–6 run on the device alone.

1. **A job is created** in AWS IoT Core Jobs, for a thing group or one
   thing. Its job document says `install` and gives the version, the bundle's
   URL (a pre-signed URL placeholder) and its SHA-256. The Rollout workflow
   `rollout.yml` creates it, for the canary group first and then the
   fleet ([rollout.md](rollout.md)). For tests the operator can also
   create one by hand (`aws iot create-job`).
2. **The agent gets the job** over MQTT (`notify-next`, then `$next/get`).
   If the device already runs that version, the agent reports SUCCEEDED at
   once.
3. **The agent downloads** the bundle from S3 over HTTPS, with the pre-signed
   URL AWS IoT put into the job, and checks its SHA-256.
4. **`rauc install`** checks the bundle's signature against the demoOTA CA,
   writes slot B and makes it first in `BOOT_ORDER` with 3 tries
   (`uboot.env`). It records the install in `/data/central.raucs`.
5. **The agent saves the job** in `/data/demo-ota-agent/job.json` and reboots.
6. **U-Boot boots slot B** and counts down one of its tries (see the
   [boot chain](#boot-chain)).
7. **The health check passes:** the web app is healthy after 60 s and,
   because slot B is new, the agent reached AWS IoT Core. It marks slot B
   good and writes `passed` to `/data/demo-ota-health/B`.
8. **The agent reports SUCCEEDED** to the job execution, with the from and to
   version and slot, and updates the device shadow. Then it removes
   `job.json`.

Details: [What the agent does with an install job](fleet-jobs.md#what-the-agent-does-with-an-install-job).

## Automatic rollback

![Automatic rollback after a boot failure or a failed health check](automatic-rollback.drawio.svg)

*Source: [automatic-rollback.drawio.svg](automatic-rollback.drawio.svg) is an
editable draw.io diagram (VS Code extension `hediet.vscode-drawio`, or
app.diagrams.net).*

The update steps 1–5 above ran. The device ran slot A and installed a broken
image into slot B.

0. After `rauc install` the device reboots. `BOOT_ORDER` is `B A`: slot B has
   3 tries, and slot A stays second as the fallback.

**Boot failure (red-boot):**

1. U-Boot boots slot B and counts down one of its tries.
2. The kernel panics, and the Pi reboots before Linux is up. Steps 1 and 2
   repeat three times.
3. Slot B has no tries left. U-Boot boots the next slot in `BOOT_ORDER`,
   slot A.

**Health check failure (red-app-init, red-app-run, or the cloud not reached):**

1. U-Boot boots slot B. Linux starts the web app and the agent.
2. The health check fails, for one of these reasons:
   - red-app-init: `/status` never answers;
   - red-app-run: systemd restarted the web app;
   - any new slot: the agent did not reach AWS IoT Core within 300 s.
3. Slot A is good, so the health check marks slot B bad (`rauc status
   mark-bad booted`, tries 0) and reboots.

**Both paths:**

4. U-Boot boots slot A, the image the device ran before. Slot A's health
   check passes. Slot A is not a new slot, so the check does not wait for the
   cloud.
5. The agent in slot A finds `job.json` and sees that the device booted the
   old slot. It reports FAILED, with the reason: the health check's result
   from `/data/demo-ota-health/B`, or "slot B did not boot".

Steps 0–4 run without the cloud: the fallback works offline. Only step 5, the
report, needs AWS. If slot A is not good either, the health check does not mark
slot B bad. It only reboots, and boot counting decides
([Health check](boot-media.md#health-check)).

## Manual rollback

![Manual rollback from the Rollback workflow](manual-rollback.drawio.svg)

*Source: [manual-rollback.drawio.svg](manual-rollback.drawio.svg) is an
editable draw.io diagram (VS Code extension `hediet.vscode-drawio`, or
app.diagrams.net).*

How to run it: [rollback.md](rollback.md). What the agent does, in detail:
[fleet-jobs.md](fleet-jobs.md#what-the-agent-does-with-a-rollback-job).

1. The workflow `rollback.yml` (`main` only, role `demo-ota-fleet`) runs
   `make fleet-rollback GROUP=…` or `THING=…`. That creates a job in AWS IoT
   Core Jobs whose job document says `rollback`.
2. The agent gets the job over MQTT.
3. The agent checks whether the other slot is good (its boot status, as
   `rauc status` shows it). If it is not, the agent reports FAILED with the
   reason, and nothing changes.
4. If it is, the agent runs `rauc status mark-active other`: the other slot
   becomes first in `BOOT_ORDER`, with 3 tries.
5. The agent saves the job and reboots.
6. U-Boot boots the other slot.
7. The health check passes. The slot passed once already, so it is not a new
   slot, and the check does not wait for the cloud.
8. The agent reports SUCCEEDED, with the from and to version.
9. The workflow, which waited for the result, shows the from and to version
   and the result of each device in its summary.

Steps 3–7 run on the device; steps 1, 2, 8 and 9 need AWS. If the slot
fails its health check in step 7 after all, it falls back as in
[Automatic rollback](#automatic-rollback), and the agent reports FAILED from
the slot it started in.
