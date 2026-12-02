# Demo web app

A small HTTP service on the device that shows, at a glance, which image a
Raspberry Pi runs. The page's background is the image colour (green, blue or
red). It shows:

- the colour, the image version and the git commit it was built from
- the active RAUC slot: the one the device booted from, e.g. `A (rootfs.0)`
- the system uptime (it restarts at 0 after an update or a rollback)

The page reloads every 5 seconds, so an update, a reboot or a rollback shows
up without a click. `GET /status` returns the same values as JSON, for the
Phase 2 health check and for the fleet:

```json
{"colour":"green","version":"2026.12.02+abc1234","commit":"abc1234…","slot":"A","slot_name":"rootfs.0","uptime_seconds":3723}
```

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
`-image`, `-cmdline` and `-uptime` change where the app listens and what it
reads (`go run . -h` lists them); on the device it runs with the defaults.

## Code structure

One Go module (`go.mod`, module path `github.com/CloudConsultancies/demoOTA/app`),
one package, `main`, so it builds to one program. Standard library only.

| File | What |
|---|---|
| [`main.go`](main.go) | start: flags, read the values, run the HTTP server, stop cleanly on SIGTERM (systemd stop) |
| [`status.go`](status.go) | reading the three sources into the types `ImageInfo`, `Slot` and `Status` |
| [`server.go`](server.go) | the HTTP handlers for `/` and `/status` and the HTML template |
| [`status_test.go`](status_test.go), [`server_test.go`](server_test.go) | unit tests (`go test` runs every `TestXxx` function in `*_test.go`) |
| [`testdata/`](testdata/) | sample `image`, `cmdline` and `uptime` files for the tests and `make app-run` (`go` ignores this directory when building) |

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

## On the device

The Yocto recipe `demo-ota-app` ([yocto/README.md](../yocto/README.md#web-app))
cross-compiles this directory for the Pi, installs `/usr/bin/demo-ota-app`
and `demo-ota-app.service`, and writes `/etc/demo-ota/image`. The service
runs as a dynamic user (not root) with only the right to bind port 80.

The Go version in `go.mod` (1.22) is the one Yocto scarthgap builds with.
A newer local Go keeps to the language of 1.22, but not to its standard
library: code that calls a newer function still builds locally. CI tests
with Go 1.22 and catches it, before the image build would fail.
