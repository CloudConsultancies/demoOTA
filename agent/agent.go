package main

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"log"
	"path/filepath"
	"time"
)

// Retries: 10 s after the first failure, doubling up to 15 min
const (
	backoffMin = 10 * time.Second
	backoffMax = 15 * time.Minute
	// How often the status file is refreshed while connected
	statusEvery = 30 * time.Second
	// How long one request to AWS IoT may take
	requestTimeout = 30 * time.Second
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
// own identity afterwards.
type Agent struct {
	Dir        string // fleet directory in the data partition
	StatusPath string // status file for /diag
	SerialPath string // /proc/device-tree/serial-number
	Dial       DialFunc
	Now        func() time.Time
	Sleep      func(ctx context.Context, d time.Duration) error

	status  Status
	pending *issuedCert // a certificate waiting for RegisterThing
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

func (a *Agent) report() {
	a.status.Updated = a.Now().UTC().Format(time.RFC3339)
	if err := writeStatus(a.StatusPath, a.status); err != nil {
		log.Printf("status file: %v", err)
	}
}

// Run works until ctx is cancelled: provision if there is no identity,
// then stay connected with it. Every failure is retried with backoff.
func (a *Agent) Run(ctx context.Context) error {
	a.status = Status{State: StateStarting}
	a.report()
	for {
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

// connect connects with the device's own certificate (never the claim)
// and keeps the status file up to date until ctx is cancelled. The MQTT
// client reconnects by itself.
func (a *Agent) connect(ctx context.Context, conf FleetConf, id *Identity) error {
	a.status.State = StateProvisioned
	a.status.Thing = id.Thing
	conn, err := a.Dial(ctx, conf.Endpoint, id.Thing, id.Cert)
	if err != nil {
		return fmt.Errorf("connect as %s: %w", id.Thing, err)
	}
	defer conn.Close()
	log.Printf("connected to %s as %s", conf.Endpoint, id.Thing)
	a.status.Attempts, a.status.LastError, a.status.NextRetry = 0, "", ""
	for {
		a.status.Connected = conn.IsConnected()
		a.report()
		if err := a.Sleep(ctx, statusEvery); err != nil {
			return err
		}
	}
}
