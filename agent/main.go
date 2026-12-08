// The demoOTA device agent (#72). On the first start of a freshly flashed
// device it provisions it by claim: it makes the device's own key, gets a
// certificate for it from AWS IoT through a CSR and registers the thing
// demo-ota-<serial number>. Afterwards it connects with that identity,
// never with the claim certificate. Its state is in a status file the web
// app shows at /diag. See docs/provisioning.md.
//
// Rollouts (IoT Jobs, rauc install) come in #74.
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
	serial := flag.String("serial", "/proc/device-tree/serial-number", "file with the Pi's serial number")
	flag.Parse()
	log.SetFlags(0) // journald adds the time

	roots, err := amazonRoots()
	if err != nil {
		log.Fatal(err)
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	a := &Agent{
		Dir:        *dir,
		StatusPath: *status,
		SerialPath: *serial,
		Dial:       mqttDialer(roots),
		Now:        time.Now,
		Sleep:      sleepCtx,
	}
	if err := a.Run(ctx); err != nil && ctx.Err() == nil {
		log.Fatal(err)
	}
}
