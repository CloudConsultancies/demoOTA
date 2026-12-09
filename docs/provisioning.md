# Device provisioning by claim

A freshly flashed Pi gets its own identity in AWS IoT on its first boot,
with no step after flashing (#72). The SD card image is the same for every
device: it holds a **claim certificate** that is allowed to do one thing,
ask AWS IoT for a device identity. The device makes its own private key,
which never leaves it, and registers under its serial number.

Why provisioning by claim, and what production would do instead:
[README, Device identity](../README.md#device-identity-fleet-provisioning-by-claim).
The AWS side (template, allow-list hook, policies):
[infra/fleet/README.md](../infra/fleet/README.md).

## The first boot, step by step

1. The device agent `demo-ota-agent` starts once networking is set up
   (`network.target`); it doesn't wait for a connection, it retries until
   there is one. Before it talks to AWS IoT, it waits for the clock (#92):
   the Pi has no battery-backed clock, so every boot starts at the
   image's date, and TLS refuses AWS IoT's certificate as "not yet valid"
   until systemd-timesyncd has set the clock over the network. The agent
   looks every 5 s for `/run/systemd/timesync/synchronized`, which
   systemd-timesyncd creates once it has. Waiting is not a failed attempt:
   it doesn't grow the backoff. It then finds no identity in `/data/fleet`
   (no `thing` file).
2. It reads the Pi's serial number from `/proc/device-tree/serial-number`
   (16 hex digits) and makes the device key: EC P-256, stored as
   `/data/fleet/device.key` with mode 0600. The same key is used for every
   attempt.
3. It connects to the AWS IoT endpoint over MQTT with mutual TLS, with the
   claim certificate, as client `demo-ota-<serial number>`.
4. `CreateCertificateFromCsr`: it sends a certificate signing request for
   its key. The request holds the public key only. AWS IoT returns a
   certificate and a certificate ownership token.
5. `RegisterThing` on the template `demo-ota-claim` with the parameter
   `SerialNumber`. AWS IoT calls the pre-provisioning hook, which refuses
   serial numbers not in [fleet/devices.txt](../fleet/devices.txt) and
   revokes older certificates of the thing. The template then creates the
   thing `demo-ota-<serial number>`, activates the certificate and adds the
   thing to `demo-ota-fleet` and its role group.
6. The agent stores the certificate as `/data/fleet/device.crt`, after
   checking it matches its key, and then the thing name as
   `/data/fleet/thing`. The thing file is written last, so its presence
   means a complete identity.
7. It disconnects and connects again with its own certificate, as client
   `demo-ota-<serial number>`. From then on it never uses the claim
   certificate. The MQTT client reconnects by itself when the connection
   drops.

Every failure is retried: 10 s after the first, doubling up to 15 min.
Retries don't request new certificates: the agent registers again with the
same ownership token while it is under 55 minutes old (AWS accepts it for
one hour), and asks for a new certificate only after that, or when AWS
rejects the token. The wait for the clock (step 1) comes before the first
attempt of each boot, so no attempt fails with a TLS "not yet valid"
error; a clock that is never set (no NTP, for example UDP port 123
blocked) keeps the agent waiting, with `waited_seconds` growing.

Connected, the agent carries out update jobs (IoT Jobs, `rauc install`,
the result after the health check): [fleet-jobs.md](fleet-jobs.md).

## Where each file lives

All files are in the data partition, so they survive every update and
rollback. None is in the rootfs or a RAUC bundle.

| File | Written by | Mode | What |
|---|---|---|---|
| `/data/fleet/` | CI | 0700 | the directory, owner root |
| `/data/fleet/claim.crt` | CI | 0644 | claim certificate, the same on every card (variable `FLEET_CLAIM_CERT`) |
| `/data/fleet/claim.key` | CI | 0600 | its private key (secret `FLEET_CLAIM_KEY`) |
| `/data/fleet/fleet.conf` | CI | 0644 | `ENDPOINT=` (the account's IoT data endpoint) and `TEMPLATE=` (`demo-ota-claim`) |
| `/data/fleet/device.key` | agent | 0600 | the device's own key, made on the device |
| `/data/fleet/device.crt` | agent | 0644 | its certificate, signed by AWS IoT |
| `/data/fleet/thing` | agent | 0644 | the thing name, e.g. `demo-ota-100000001234abcd` |
| `/run/demo-ota-agent/status.json` | agent | 0644 | the agent's state, in memory only (below) |
| `/run/demo-ota-agent/connected` | agent | 0644 | written after each connect with the device certificate (`thing=`, `time=`); the [health check](boot-media.md#health-check) of a new slot waits for it (#73); in memory only, so it stands for this boot |

The agent trusts only Amazon Root CA 1 and Root CA 3, which are built into
it ([agent/ca/](../agent/ca/)), so the image needs no CA bundle. Their
SHA-256 fingerprints, as published at <https://www.amazontrust.com/repository/>:

- Root CA 1: `8E:CD:E6:88:4F:3D:87:B1:12:5B:A3:1A:C3:FC:B1:3D:70:16:DE:7F:57:CC:90:4F:E1:CB:97:C6:AE:98:19:6E`
- Root CA 3: `18:CE:6C:FE:7B:F1:4E:60:B2:E3:47:B8:DF:E8:68:CB:31:D0:2E:BB:3A:DA:27:15:69:F5:03:43:B4:6D:B3:A4`

## How the claim gets into the card

The same way as the Wi-Fi ([docs/wifi.md](wifi.md#how-the-wi-fi-gets-into-the-card)),
in the same pass of `make sdcard-data` in the Build workflow's build job:

1. `make sdcard-data-check`, the job's first step, before AWS: the four
   values are set, the claim key belongs to the claim certificate, the
   endpoint and template have the right form.
2. `make sdcard-data` writes the files above into partition 4 with
   `debugfs` (owner root, the modes in the table), then checks that:
   - each file is there with its content, owner and mode, and `e2fsck`
     finds the data partition clean;
   - the claim key is in partition 4 and not in partitions 1 to 3 (boot
     and both rootfs slots);
   - the claim key is not in the rootfs of green's bundle.

   The check looks for one line of the key's base64; it is masked in the
   log like the key itself.
3. `make sdcard-upload` records under `sdcard_data.fleet` in the
   build-info file: the endpoint, the template and the claim certificate's
   ID (its SHA-256, as AWS IoT shows it). No key.

The values come from the fleet stack: `make fleet-claim-github-secret` and
`make fleet-github-vars` ([infra/fleet/README.md](../infra/fleet/README.md#what-you-run-once)).

## On the device

`demo-ota-agent.service` ([recipe](../yocto/meta-demo-ota/recipes-fleet/demo-ota-agent/demo-ota-agent.bb))
runs `/usr/bin/demo-ota-agent` as root. It may write `/data/fleet` and,
for update jobs, `/data/demo-ota-agent` ([fleet-jobs.md](fleet-jobs.md#on-the-device)),
and restarts if it stops. The source is [agent/](../agent/), in Go. Its
dependency, `paho.mqtt.golang`, is vendored in `agent/vendor/` because
bitbake allows no download while compiling (`make agent-vendor` updates
it).

The Pi has no console, so the agent's state is shown by the web app:

- the page has a **Fleet** row: `demo-ota-<serial>, connected`, or the
  state and the last error;
- `http://<address>/diag` has it under `agent`:

```json
"agent": {
  "state": "provisioned",
  "serial": "100000001234abcd",
  "thing": "demo-ota-100000001234abcd",
  "endpoint": "<prefix>-ats.iot.eu-north-1.amazonaws.com",
  "connected": true,
  "attempts": 0,
  "updated": "2026-12-08T12:00:00Z"
}
```

| `state` | Meaning |
|---|---|
| `starting` | reading its configuration |
| `waiting-for-time` | waiting until systemd-timesyncd has set the clock; `waited_seconds` says how long so far. No attempt yet, so `attempts` is 0 |
| `provisioning` | talking to AWS IoT with the claim certificate |
| `rejected` | AWS IoT refused; `last_error` says why, `next_retry` when it tries again. `403 AccessDenied`: the serial number is not on the allow-list (the hook's log has the reason). `400 InvocationError`: the hook failed or took longer than 5 seconds ([infra/fleet/README.md](../infra/fleet/README.md#provisioning-step-by-step)) |
| `failed` | something else: no `fleet.conf` (a card not written by CI), no network, a TLS error; retrying |
| `provisioned` | has its identity; `connected` says whether it is connected now |

Once the device has had an update job, `agent.job` shows it
([fleet-jobs.md](fleet-jobs.md#on-the-device)), and the Fleet row adds
`; job <id>: <phase>` or `; last job <id>: SUCCEEDED` (or `FAILED`).

`agent` is `null`, with an entry in `errors`, while the agent is not
running.

## Adding a new Pi

The allow-list is applied by the Infra workflow on `main`, and a new Pi's
serial number is shown by the Pi itself:

1. Flash a card from a recent build and boot the Pi.
2. Open `http://<address>/`: the Fleet row shows `rejected: ...
   pre-provisioning hook ...`. `/diag` shows the serial number under
   `agent.serial`. The hook's log has it too
   ([infra/fleet/README.md](../infra/fleet/README.md#adding-a-device)).
3. Add `<serial number> canary` or `<serial number> regular` to
   [fleet/devices.txt](../fleet/devices.txt) in a pull request and merge
   it. The Infra workflow applies it.
4. The agent provisions on its next retry, within 15 minutes; no
   reboot needed. The Fleet row shows `demo-ota-<serial>, connected`.

To check from a PC (read-only):

```sh
AWS_PROFILE=demo-k8s aws iot describe-thing --region eu-north-1 --thing-name demo-ota-<serial>
AWS_PROFILE=demo-k8s aws iot list-thing-groups-for-thing --region eu-north-1 --thing-name demo-ota-<serial>
AWS_PROFILE=demo-k8s aws iot list-thing-principals --region eu-north-1 --thing-name demo-ota-<serial>
```

## Re-flashing a device

A re-flashed Pi has a new data partition, so it has lost its key and
provisions again, with a new key and certificate. The thing keeps its name,
attributes and groups (the template doesn't change the groups of a thing
that exists). The hook revokes the thing's older certificates and detaches
them: `aws iot describe-certificate --certificate-id <id>` shows the old
one as `REVOKED`. It keeps the device policy, so it stays traceable and
`make fleet-destroy` removes it.

## When the claim key leaks

The claim certificate can register only serial numbers on the allow-list.
But someone who has the claim key and knows a listed serial number can
provision as that device: the hook then revokes the real device's
certificate, and the real device drops off. So act at once:

1. Make a new claim key and CSR, store the key as the secret, and commit
   the CSR: [infra/fleet/README.md, Rotating the claim key](../infra/fleet/README.md#rotating-the-claim-key).
   The Infra workflow applies it on `main` and replaces the claim
   certificate. AWS IoT then refuses the old one, and the leaked key is
   useless.
2. `make fleet-github-vars`, so the next card gets the new certificate.
3. Run the Build workflow and use the new SD card image from now on. Cards
   flashed before can't provision any more; devices already provisioned
   are not affected, they don't use the claim.
4. Check what was registered while the key was out: the hook's log
   (`allowed` and `refused` lines with serial numbers and revoked
   certificates) and each thing's certificates. A device whose
   certificate was revoked by someone else must be re-flashed with the new
   card.

## Security notes

- The device key is made on the device and never sent: requests carry the
  CSR only (the agent's tests check every request for the key).
- The claim key is in GitHub secrets and in the SD card images in the
  private artifacts bucket, like the Wi-Fi key. This is accepted for the
  demo; in production it would be replaced (README, Device identity).
- The claim policy allows only the two provisioning topics of this
  template; the device policy only the device's own jobs and shadow topics
  ([infra/fleet/README.md, Policies](../infra/fleet/README.md#policies)).

## Cost

None beyond the fleet stack: a few registry operations and MQTT messages
per provisioning, well under $0.01. AWS IoT bills connected devices per
minute of connection: three devices connected for a whole month are about
130,000 minutes, around $0.01.
