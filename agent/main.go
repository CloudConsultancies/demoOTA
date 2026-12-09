// The demoOTA device agent (#72). On the first start of a freshly flashed
// device it provisions it by claim: it makes the device's own key, gets a
// certificate for it from AWS IoT through a CSR and registers the thing
// demo-ota-<serial number>. Afterwards it connects with that identity,
// never with the claim certificate, and carries out IoT jobs: it installs
// the job's bundle with RAUC, reboots and reports the result once the
// health check has decided (#74). Its state is in a status file the web
// app shows at /diag. See docs/provisioning.md and docs/fleet-jobs.md.
package main

import (
	"context"
	"flag"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	dir := flag.String("dir", "/data/fleet", "fleet directory in the data partition: claim, configuration, the device's identity")
	status := flag.String("status", "/run/demo-ota-agent/status.json", "status file, shown by the web app at /diag")
	connected := flag.String("connected", "/run/demo-ota-agent/connected", "written after each connect with the device certificate; the health check of a new slot waits for it")
	serial := flag.String("serial", "/proc/device-tree/serial-number", "file with the Pi's serial number")
	state := flag.String("state", "/data/demo-ota-agent", "the agent's state directory in the data partition: the job across a reboot, the download")
	health := flag.String("health", "/data/demo-ota-health", "demo-ota-health's results, one file per slot")
	timeSynced := flag.String("time-synced", "/run/systemd/timesync/synchronized", "created by systemd-timesyncd once it has set the clock; the agent connects only after that")
	flag.Parse()
	log.SetFlags(0) // journald adds the time

	roots, err := amazonRoots()
	if err != nil {
		log.Fatal(err)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	a := &Agent{
		Dir:            *dir,
		StatusPath:     *status,
		ConnectedPath:  *connected,
		SerialPath:     *serial,
		StateDir:       *state,
		HealthDir:      *health,
		ImagePath:      "/etc/demo-ota/image",
		Cmdline:        "/proc/cmdline",
		BootIDPath:     "/proc/sys/kernel/random/boot_id",
		TimeSyncedPath: *timeSynced,
		Dial:           mqttDialer(roots),
		HTTP:           httpClient(roots),
		System:         raucSystem{},
		Now:            time.Now,
		Sleep:          sleepCtx,
		Wait:           waitCtx,
	}
	if err := a.Run(ctx); err != nil && ctx.Err() == nil {
		log.Fatal(err)
	}
}
