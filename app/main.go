// Command demo-ota-app is the demoOTA web app: a page in the image colour
// that shows the image version, git commit, active RAUC slot, uptime, boot
// disk, boot counters, the slots' boot status and the health check; the
// first values as JSON at /status, the diagnostics (boot disk, mounts,
// counters, RAUC status, health check) at /diag.
//
// On the device systemd starts it (demo-ota-app.service) with the defaults.
// For development, point the flags at the sample files in testdata/:
//
//	go run . -addr :8080 -image testdata/image -cmdline testdata/cmdline \
//	  -mountinfo testdata/mountinfo -sys-block testdata/sys/block \
//	  -uboot-env testdata/uboot.env -rauc-status testdata/central.raucs \
//	  -health-dir testdata/health -boot-id testdata/boot_id
package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

func main() {
	// flag.String returns a pointer (*string): the value is set by
	// flag.Parse, so it is read with *addr afterwards.
	addr := flag.String("addr", ":80", "address to listen on")
	imagePath := flag.String("image", "/etc/demo-ota/image", "image values file")
	cmdlinePath := flag.String("cmdline", "/proc/cmdline", "kernel command line")
	uptimePath := flag.String("uptime", "/proc/uptime", "system uptime file")
	// The diagnostics (diag.go); read for every request, so a missing file
	// shows in /diag, it doesn't stop the app
	// (cmdline is the flag above, set after flag.Parse).
	diag := diagPaths{
		mountinfo:  "/proc/self/mountinfo",
		sysBlock:   "/sys/block",
		ubootEnv:   "/boot/uboot.env",
		raucStatus: "/data/central.raucs",
		healthDir:  "/data/demo-ota-health",
		bootID:     "/proc/sys/kernel/random/boot_id",
		agent:      "/run/demo-ota-agent/status.json",
	}
	// flag.StringVar stores the value straight into a variable that exists
	// already, here the fields of diag
	flag.StringVar(&diag.mountinfo, "mountinfo", diag.mountinfo, "mount table of the process")
	flag.StringVar(&diag.sysBlock, "sys-block", diag.sysBlock, "block devices in sysfs")
	flag.StringVar(&diag.ubootEnv, "uboot-env", diag.ubootEnv, "U-Boot environment with the boot counters")
	flag.StringVar(&diag.raucStatus, "rauc-status", diag.raucStatus, "RAUC's central slot status file")
	flag.StringVar(&diag.healthDir, "health-dir", diag.healthDir, "results of the health check, one file per slot")
	flag.StringVar(&diag.bootID, "boot-id", diag.bootID, "the kernel's ID of this boot")
	flag.StringVar(&diag.agent, "agent-status", diag.agent, "the device agent's status file")
	flag.Parse()
	diag.cmdline = *cmdlinePath

	// No time stamps in the log: journald adds its own
	log.SetFlags(0)

	image, err := readImageInfo(*imagePath)
	if err != nil {
		// log.Fatalf logs and exits with status 1: systemd sees the
		// service fail
		log.Fatalf("image values: %v", err)
	}
	slot, err := readSlot(*cmdlinePath)
	if err != nil {
		log.Fatalf("slot: %v", err)
	}
	// Fail at start, not at the first request, if the uptime can't be read
	if _, err := readUptime(*uptimePath); err != nil {
		log.Fatalf("uptime: %v", err)
	}

	// & takes the address of the new struct: s is a *server (a pointer)
	s := &server{image: image, slot: slot, uptimePath: *uptimePath, diag: diag}
	srv := &http.Server{
		Addr:              *addr,
		Handler:           s.routes(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	// ctx is cancelled when systemd stops the service (SIGTERM) or on
	// Ctrl-C (SIGINT)
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	// go runs the function in a new goroutine (a lightweight thread), so
	// main can go on and wait for the signal. errCh carries a start error
	// (port in use, for example) back to main; make(chan error, 1) gives
	// it room for one value, so the goroutine never blocks on sending.
	errCh := make(chan error, 1)
	go func() {
		log.Printf("demo-ota-app %s (%s, slot %s) listening on %s",
			image.Version, image.Colour, slot.Bootname, *addr)
		errCh <- srv.ListenAndServe()
	}()

	// select waits until one of its cases can go on
	select {
	case err := <-errCh:
		log.Fatalf("server: %v", err)
	case <-ctx.Done():
	}

	// Let requests in progress finish, for at most 5 s
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Printf("shutdown: %v", err)
	}
	log.Print("stopped")
}
