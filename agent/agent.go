package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

// Retries: 10 s after the first failure, doubling up to 15 min
const (
	backoffMin = 10 * time.Second
	backoffMax = 15 * time.Minute
	// How often the status file is refreshed while connected
	statusEvery = 30 * time.Second
	// How often the agent re-writes its shadow while connected (#77): the
	// shadow's timestamps then tell a device that is online from one that
	// stopped reporting (make fleet-status marks it stale after 30 min)
	shadowEvery = 10 * time.Minute
	// How long one request to AWS IoT may take
	requestTimeout = 30 * time.Second
	// How often the agent looks whether the clock is synchronized
	timeSyncPoll = 5 * time.Second
)

func backoff(attempts int) time.Duration {
	d := backoffMin
	for i := 1; i < attempts && d < backoffMax; i++ {
		d *= 2
	}
	return min(d, backoffMax)
}

// DialFunc connects to the endpoint with a client certificate.
type DialFunc func(ctx context.Context, endpoint, clientID string, cert tls.Certificate) (Conn, error)

// Agent provisions the device on its first start and connects with its
// own identity afterwards. Connected, it carries out IoT jobs (jobs.go).
type Agent struct {
	Dir        string // fleet directory in the data partition
	StatusPath string // status file for /diag
	// The marker demo-ota-health waits for on a new slot (#73): written
	// after each connect with the device certificate, in /run, so it
	// stands for this boot only
	ConnectedPath string
	SerialPath    string // /proc/device-tree/serial-number
	StateDir      string // the agent's state in the data partition: job.json, the download
	HealthDir     string // demo-ota-health's results, one file per slot
	ImagePath     string // /etc/demo-ota/image: version and colour
	Cmdline       string // /proc/cmdline: rauc.slot=
	BootIDPath    string // /proc/sys/kernel/random/boot_id
	Dial          DialFunc
	HTTP          *http.Client // downloads the bundles
	System        System       // rauc install, reboot
	Now           func() time.Time
	Sleep         func(ctx context.Context, d time.Duration) error
	// Wait is Sleep that returns early (true) when wake receives
	Wait func(ctx context.Context, d time.Duration, wake <-chan struct{}) (bool, error)
	// systemd-timesyncd creates it once it has set the clock (#92):
	// /run/systemd/timesync/synchronized. Empty: no wait (tests)
	TimeSyncedPath string

	status    Status
	pending   *issuedCert // a certificate waiting for RegisterThing
	waitSince time.Time   // since when the agent waits for a health check result
}

func sleepCtx(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// waitCtx sleeps d, or less if wake receives or ctx ends.
func waitCtx(ctx context.Context, d time.Duration, wake <-chan struct{}) (bool, error) {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-t.C:
		return false, nil
	case <-wake:
		return true, nil
	case <-ctx.Done():
		return false, ctx.Err()
	}
}

func (a *Agent) device() (Device, error) {
	return readDevice(a.ImagePath, a.Cmdline, a.BootIDPath)
}

// setJob and setPhase change the job in the status file and write it.
func (a *Agent) setJob(j *JobStatus) {
	a.status.Job = j
	a.report()
}

func (a *Agent) setPhase(phase string) {
	if a.status.Job != nil && a.status.Job.Phase != phase {
		a.status.Job.Phase = phase
		a.report()
	}
}

func (a *Agent) report() {
	a.status.Updated = a.Now().UTC().Format(time.RFC3339)
	if err := writeStatus(a.StatusPath, a.status); err != nil {
		log.Printf("status file: %v", err)
	}
}

// Run works until ctx is cancelled: wait for the clock, provision if
// there is no identity, then stay connected with it. Every failure is
// retried with backoff.
func (a *Agent) Run(ctx context.Context) error {
	a.status = Status{State: StateStarting}
	a.report()
	for {
		if err := a.waitForTime(ctx); err != nil {
			return err
		}
		err := a.step(ctx)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err == nil {
			a.status.Attempts, a.status.LastError, a.status.NextRetry = 0, "", ""
			continue
		}
		a.status.Attempts++
		wait := backoff(a.status.Attempts)
		var rej *Rejected
		if errors.As(err, &rej) {
			a.status.State = StateRejected
		} else if a.status.State != StateProvisioned {
			a.status.State = StateFailed
		}
		a.status.Connected = false
		a.status.LastError = err.Error()
		a.status.NextRetry = a.Now().Add(wait).UTC().Format(time.RFC3339)
		a.report()
		log.Printf("%s; next attempt in %s", err, wait)
		if err := a.Sleep(ctx, wait); err != nil {
			return err
		}
	}
}

// waitForTime returns once systemd-timesyncd has set the clock (#92). The
// Pi has no battery-backed clock: every boot starts at the image's date,
// and TLS refuses AWS IoT's certificate as "not yet valid" until the
// clock is set. Waiting is not a failure: no attempt is counted and the
// backoff doesn't grow. The seconds waited are counted in sleeps, not
// read from the clock, which jumps when it is set.
func (a *Agent) waitForTime(ctx context.Context) error {
	if a.TimeSyncedPath == "" {
		return nil
	}
	waited := 0
	for {
		_, err := os.Stat(a.TimeSyncedPath)
		if err == nil {
			break
		}
		if !errors.Is(err, fs.ErrNotExist) {
			log.Printf("clock sync: %v", err) // unexpected; keeps waiting
		}
		if waited == 0 {
			log.Printf("waiting for the clock to be synchronized (%s)", a.TimeSyncedPath)
		}
		a.status.State = StateWaitingForTime
		a.status.Connected = false
		a.status.WaitedSeconds = waited
		a.report()
		if err := a.Sleep(ctx, timeSyncPoll); err != nil {
			return err
		}
		waited += int(timeSyncPoll / time.Second)
	}
	if waited > 0 {
		log.Printf("clock synchronized after %d s", waited)
		a.status.State = StateStarting
		a.status.WaitedSeconds = 0
		a.report()
	}
	return nil
}

// markConnected writes the marker the health check of a new slot waits
// for: the device reached AWS IoT Core with its own certificate during
// this boot. A failure is only logged; the health check then fails the
// new slot ("cloud not reached"), and the device falls back.
func (a *Agent) markConnected(thing string) {
	if a.ConnectedPath == "" {
		return
	}
	data := fmt.Sprintf("thing=%s\ntime=%s\n", thing, a.Now().UTC().Format(time.RFC3339))
	err := os.MkdirAll(filepath.Dir(a.ConnectedPath), 0o755)
	if err == nil {
		err = writeFileAtomic(a.ConnectedPath, []byte(data), 0o644)
	}
	if err != nil {
		log.Printf("connected marker: %v", err)
	}
}

// step provisions or connects once. It returns nil when it provisioned,
// so Run goes on to connect.
func (a *Agent) step(ctx context.Context) error {
	conf, err := readConf(a.Dir)
	if err != nil {
		return err
	}
	a.status.Endpoint = conf.Endpoint
	serial, err := readSerial(a.SerialPath)
	if err != nil {
		return err
	}
	a.status.Serial = serial

	id, err := loadIdentity(a.Dir)
	if err != nil {
		return err
	}
	if id == nil {
		return a.provision(ctx, conf, serial)
	}
	return a.connect(ctx, conf, id)
}

// provision gets the device its identity with the claim certificate:
// CreateCertificateFromCsr for its own key, then RegisterThing with its
// serial number.
func (a *Agent) provision(ctx context.Context, conf FleetConf, serial string) error {
	a.status.State = StateProvisioning
	a.report()
	key, keyPEM, err := loadOrCreateKey(a.Dir)
	if err != nil {
		return fmt.Errorf("device key: %w", err)
	}
	claim, err := tls.LoadX509KeyPair(filepath.Join(a.Dir, claimCertFile), filepath.Join(a.Dir, claimKeyFile))
	if err != nil {
		return fmt.Errorf("claim certificate: %w", err)
	}
	thing := thingPrefix + serial
	conn, err := a.Dial(ctx, conf.Endpoint, thing, claim)
	if err != nil {
		return fmt.Errorf("connect with the claim certificate: %w", err)
	}
	defer conn.Close()

	if a.pending != nil && a.Now().Sub(a.pending.Issued) > tokenMaxAge {
		log.Printf("certificate %s: ownership token older than %s, requesting a new certificate", a.pending.CertificateID, tokenMaxAge)
		a.pending = nil
	}
	if a.pending == nil {
		csr, err := makeCSR(key, thing)
		if err != nil {
			return err
		}
		rctx, cancel := context.WithTimeout(ctx, requestTimeout)
		a.pending, err = createCertificate(rctx, conn, csr, a.Now())
		cancel()
		if err != nil {
			return err
		}
		log.Printf("certificate %s issued for the device key", a.pending.CertificateID)
	}

	rctx, cancel := context.WithTimeout(ctx, requestTimeout)
	name, err := registerThing(rctx, conn, conf.Template, a.pending.Token, serial)
	cancel()
	if err != nil {
		var rej *Rejected
		if errors.As(err, &rej) && rej.tokenRejected() {
			a.pending = nil
		}
		return err
	}
	if err := saveIdentity(a.Dir, []byte(a.pending.CertificatePEM), keyPEM, name); err != nil {
		return err
	}
	log.Printf("provisioned as %s (certificate %s)", name, a.pending.CertificateID)
	a.pending = nil
	a.status.Thing = name
	a.status.State = StateProvisioned
	a.report()
	return nil
}

// connect connects with the device's own certificate (never the claim),
// reports the device in its shadow and carries out jobs, keeping the
// status file up to date until ctx is cancelled. The MQTT client
// reconnects by itself; an error (a request without an answer, for
// example) closes the connection and Run connects again.
func (a *Agent) connect(ctx context.Context, conf FleetConf, id *Identity) error {
	a.status.State = StateProvisioned
	a.status.Thing = id.Thing
	dev, err := a.device()
	if err != nil {
		return err
	}
	conn, err := a.Dial(ctx, conf.Endpoint, id.Thing, id.Cert)
	if err != nil {
		return fmt.Errorf("connect as %s: %w", id.Thing, err)
	}
	defer conn.Close()
	log.Printf("connected to %s as %s (%s %s, slot %s)", conf.Endpoint, id.Thing, dev.Colour, dev.Version, dev.Slot)
	a.markConnected(id.Thing)
	a.status.Attempts, a.status.LastError, a.status.NextRetry = 0, "", ""
	a.status.Connected = conn.IsConnected()
	a.report()

	// notify-next: the next job changed. The handler also runs after a
	// reconnect (nil payload): a notification may have been missed.
	wake := make(chan struct{}, 1)
	notify := func([]byte) {
		select {
		case wake <- struct{}{}:
		default:
		}
	}
	sctx, cancel := context.WithTimeout(ctx, requestTimeout)
	err = conn.Subscribe(sctx, notifyNextTopic(id.Thing), notify)
	cancel()
	if err != nil {
		return err
	}
	j := &jobs{a: a, conn: conn, thing: id.Thing}
	j.shadow(ctx, dev, nil)

	ask := true // at start: a job may be waiting
	for {
		if ask, err = j.check(ctx, ask); err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return err
		}
		a.status.Connected = conn.IsConnected()
		a.report()
		if a.Now().Sub(j.shadowAt) >= shadowEvery {
			j.shadow(ctx, dev, nil)
		}
		woken, err := a.Wait(ctx, statusEvery, wake)
		if err != nil {
			return err
		}
		ask = ask || woken
	}
}
