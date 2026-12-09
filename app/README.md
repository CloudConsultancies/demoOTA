# Demo web app

A small HTTP service on the device that shows, at a glance, which image a
Raspberry Pi runs. The page's background is the image colour (green, blue or
red). It shows:

- the colour, the image version and the git commit it was built from
- the active RAUC slot: the one the device booted from, e.g. `A (rootfs.0)`
- the system uptime (it restarts at 0 after an update or a rollback)
- the boot disk, e.g. `sda (usb, 32.0 GB)`, and the boot counters, e.g.
  `order A B, A 3, B 3` (from the [diagnostics](#diagnostics))
- each slot's boot status, e.g. `A good, B bad`, and the health check of
  this boot: `not started`, `waiting (60 s)`, `passed` or `failed: <reason>`
  (from the [diagnostics](#diagnostics))

The page reloads every 5 seconds, so an update, a reboot or a rollback shows
up without a click. `GET /status` returns the first values as JSON, for the
health check and for the fleet:

```json
{"colour":"green","version":"2026.12.02+abc1234","commit":"abc1234…","slot":"A","slot_name":"rootfs.0","uptime_seconds":3723}
```

## Diagnostics

`GET /diag` returns, as indented JSON, what the boot checks of
[docs/boot-media.md](../docs/boot-media.md#checking-on-the-device) need. The
image has no login (no SSH, root locked), so this is how to see them, over
the network. Read-only, and nothing in it is secret: the Wi-Fi config in
`/data` and the keys in `/data/fleet` are not read.

| Field | What | Source |
|---|---|---|
| `cmdline`, `root_partuuid` | the kernel command line and the `root=PARTUUID=` U-Boot passed | `/proc/cmdline` |
| `boot_disk` | the disk that holds the mounted `/` | the device of `/` in `/proc/self/mountinfo` |
| `disks` | every disk (`mmcblk*`: `sd-card`, `sd*`: `usb`) with its partitions, their start and size, and where each is mounted | `/sys/block`, `/proc/self/mountinfo` |
| `data_fills_disk` | partition 4 of the boot disk ends within 4 MiB of the disk's end: `demo-ota-disk-setup` grew it on the first boot | `/sys/block` |
| `boot_counters` | `BOOT_ORDER`, `BOOT_A_LEFT`, `BOOT_B_LEFT` (CRC checked) | `/boot/uboot.env` |
| `rauc_status` | RAUC's status file: `[system]` with the `boot-id` RAUC last saw, and a `[slot.rootfs.N]` section for each slot it installed into (bundle version, time, count) | `/data/central.raucs` |
| `slot_boot_status` | `good` or `bad` for slots A and B, by RAUC's rule for U-Boot: good if the slot is in `BOOT_ORDER` and has tries left (what `rauc status` shows) | `/boot/uboot.env` |
| `health_check` | the [health check](../docs/boot-media.md#health-check) of the booted slot in this boot: `not started`, `waiting`, `passed` or `failed`; left out without `rauc.slot=` | `/data/demo-ota-health/<slot>`, `/proc/sys/kernel/random/boot_id` |
| `health_checks` | the last result of each slot's health check (state, reason, time, `time_synced`: `false` if the time was written before the clock was set, so it is not the real date, wait, `new_slot` and `cloud_seconds`: a slot installed by an update also waits for AWS IoT Core, `this_boot`), also from earlier boots: after a fallback, why the other slot failed | `/data/demo-ota-health/A` and `B` |
| `agent` | the [device agent](../docs/provisioning.md)'s state: `state` (`starting`, `waiting-for-time`, `provisioning`, `rejected`, `failed`, `provisioned`), `waited_seconds` while it waits for the clock, the Pi's `serial`, the `thing` name once provisioned, `connected`, the `last_error` and `next_retry` while it retries, and its current or last update `job` (id, versions, phase, result, reason; [docs/fleet-jobs.md](../docs/fleet-jobs.md)); `null` if the agent isn't running | `/run/demo-ota-agent/status.json`, written by the agent |
| `errors` | what couldn't be read; the other fields are still filled | |

The diagnostics are read for every request, and they never stop the app:
a part that fails is listed in `errors`, and the page shows `unknown` for
it. `/status` stays as it is (the health check reads it).

## Where the values come from

| Value | Source | When it is read |
|---|---|---|
| colour, version, commit | `/etc/demo-ota/image` (`COLOUR=`, `VERSION=`, `COMMIT=`), written by the Yocto recipe at build time | once, at start |
| active slot | `rauc.slot=A` or `B` in `/proc/cmdline`, set by U-Boot | once, at start |
| uptime | `/proc/uptime` | for every request |

`/etc/demo-ota/image` is in the read-only root file system, so its values
belong to the image in the slot, never to the device or the data partition.
The version is exactly the RAUC bundle version.

The app does not start (exit status 1, the reason in the journal) if
`/etc/demo-ota/image` is missing, has a colour other than green, blue or red,
or has no version or commit. A broken image then shows as a failed
service. Without `rauc.slot=` on the kernel command line (a PC, for example)
the slot is `unknown`.

## Run and test

Needs Go (the version in [`go.mod`](go.mod) or newer).

```sh
make app-test   # gofmt check, go vet, unit tests (also CI, on PRs touching app/)
make app-run    # http://127.0.0.1:8080 with the sample values in testdata/
```

`make app-run` takes `APP_ADDR` for another address. The flags `-addr`,
`-image`, `-cmdline`, `-uptime`, `-mountinfo`, `-sys-block`, `-uboot-env`,
`-rauc-status`, `-health-dir` and `-boot-id` change where the app listens and what it reads (`go run
. -h` lists them); on the device it runs with the defaults.

## Code structure

One Go module (`go.mod`, module path `github.com/CloudConsultancies/demoOTA/app`),
one package, `main`, so it builds to one program. Standard library only.

| File | What |
|---|---|
| [`main.go`](main.go) | start: flags, read the values, run the HTTP server, stop cleanly on SIGTERM (systemd stop) |
| [`status.go`](status.go) | reading the three sources into the types `ImageInfo`, `Slot` and `Status` |
| [`diag.go`](diag.go) | reading the diagnostics into `Diag`: disks, mounts, boot counters, the slots' boot status, RAUC status, health check |
| [`agent.go`](agent.go) | reading the device agent's status file into `AgentStatus`, and its row on the page (Fleet) |
| [`server.go`](server.go) | the HTTP handlers for `/`, `/status` and `/diag` and the HTML template |
| [`status_test.go`](status_test.go), [`diag_test.go`](diag_test.go), [`server_test.go`](server_test.go) | unit tests (`go test` runs every `TestXxx` function in `*_test.go`) |
| [`testdata/`](testdata/) | samples for the tests and `make app-run` (`go` ignores this directory when building): `image`, `cmdline`, `uptime`, and a Pi booted from a USB drive with an SD card in the slot: `mountinfo`, `sys/block/`, `uboot.env`, `central.raucs`, `boot_id`, `health/` (slot A passed its health check in this boot, B failed one earlier: cloud not reached) and `agent-status.json` (a provisioned, connected device) |

Go points that the code uses, with comments where they appear:

- **Errors are values.** A function that can fail returns `(result, error)`;
  the caller checks `if err != nil`. No exceptions.
- **Structs and methods.** `server` holds what the handlers need; a method
  like `func (s *server) status()` is called as `s.status()`.
- **Struct tags** (`` `json:"colour"` ``) name the fields in JSON, and an
  embedded struct (`Status` embeds `ImageInfo` and `Slot`) puts its fields
  directly into the outer one.
- **Routing.** Since Go 1.22, `http.ServeMux` patterns can name the method:
  `"GET /status"`. Other methods get 405, unknown paths 404.
- **`html/template`** escapes every value it inserts, so no value can
  inject HTML.
- **Goroutines and channels.** `main` runs the server in a goroutine and
  waits with `select` for either a server error or the stop signal.
- **Table-driven tests.** A list of cases, each run as a subtest with
  `t.Run`.
- **Binary formats.** `encoding/binary` reads the CRC at the start of
  `uboot.env` (little-endian), `hash/crc32` checks it, `bytes.Split` cuts
  the entries at the zero bytes.
- **Unexported fields.** A struct field in lower case (`Partition.dev`) is
  visible only inside the package, and `encoding/json` leaves it out.

## On the device

The Yocto recipe `demo-ota-app` ([yocto/README.md](../yocto/README.md#web-app))
cross-compiles this directory for the Pi, installs `/usr/bin/demo-ota-app`
and `demo-ota-app.service`, and writes `/etc/demo-ota/image`. The service
runs as a dynamic user (not root) with only the right to bind port 80.

The Go version in `go.mod` (1.22) is the one Yocto scarthgap builds with.
A newer local Go keeps to the language of 1.22, but not to its standard
library: code that calls a newer function still builds locally. CI tests
with Go 1.22 and catches it, before the image build would fail.
