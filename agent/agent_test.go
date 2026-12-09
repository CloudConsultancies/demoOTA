package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"io/fs"
	"log"
	"math/big"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	testSerial   = "100000001234abcd"
	testThing    = "demo-ota-100000001234abcd"
	testEndpoint = "abc123-ats.iot.eu-north-1.amazonaws.com"
	testTemplate = "demo-ota-claim"
)

// The agent logs every attempt; not needed in the test output
func TestMain(m *testing.M) {
	log.SetOutput(io.Discard)
	os.Exit(m.Run())
}

// fakeIoT plays AWS IoT: it signs CSRs with its own CA, registers things
// of allowed serial numbers, and records what each connection sent.
type fakeIoT struct {
	t        *testing.T
	ca       *x509.Certificate
	caKey    *ecdsa.PrivateKey
	allowed  map[string]bool
	dials    []dial
	payloads [][]byte
	csrs     int
	tokens   map[string]bool // tokens issued and not used yet
	failDial error

	// IoT Jobs and the shadow (jobs_test.go)
	subs    map[string]func([]byte)
	jobs    []*fakeJob
	updates []jobUpdate
	shadows []Reported
	// Requests to topics with this suffix get no answer
	silent string
}

type dial struct {
	clientID string
	cert     *x509.Certificate
}

func newFakeIoT(t *testing.T, allowed ...string) *fakeIoT {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "fake AWS IoT CA"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	ca, _ := x509.ParseCertificate(der)
	f := &fakeIoT{t: t, ca: ca, caKey: key, allowed: map[string]bool{}, tokens: map[string]bool{}, subs: map[string]func([]byte){}}
	for _, s := range allowed {
		f.allowed[s] = true
	}
	return f
}

func (f *fakeIoT) Dial(_ context.Context, endpoint, clientID string, cert tls.Certificate) (Conn, error) {
	if endpoint != testEndpoint {
		f.t.Errorf("endpoint %q", endpoint)
	}
	leaf, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		f.t.Fatal(err)
	}
	f.dials = append(f.dials, dial{clientID, leaf})
	if f.failDial != nil {
		return nil, f.failDial
	}
	return &fakeConn{f: f}, nil
}

func (f *fakeIoT) sign(csrPEM string) string {
	block, _ := pem.Decode([]byte(csrPEM))
	csr, err := x509.ParseCertificateRequest(block.Bytes)
	if err != nil || csr.CheckSignature() != nil {
		f.t.Fatalf("CSR does not parse or verify: %v", err)
	}
	der, err := x509.CreateCertificate(rand.Reader, &x509.Certificate{
		SerialNumber: big.NewInt(int64(f.csrs + 100)), Subject: pkix.Name{CommonName: "AWS IoT Certificate"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
	}, f.ca, csr.PublicKey, f.caKey)
	if err != nil {
		f.t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
}

type fakeConn struct{ f *fakeIoT }

func (c *fakeConn) IsConnected() bool { return true }
func (c *fakeConn) Close()            {}

func (c *fakeConn) Subscribe(_ context.Context, topic string, h func([]byte)) error {
	c.f.subs[topic] = h
	return nil
}

func (c *fakeConn) Request(_ context.Context, topic string, payload []byte) ([]byte, error) {
	f := c.f
	f.payloads = append(f.payloads, payload)
	if f.silent != "" && strings.HasSuffix(topic, f.silent) {
		return nil, errors.New(topic + ": no answer")
	}
	if strings.HasPrefix(topic, "$aws/things/") {
		return f.thingRequest(topic, payload)
	}
	switch topic {
	case csrTopic:
		var req struct {
			CSR string `json:"certificateSigningRequest"`
		}
		json.Unmarshal(payload, &req)
		f.csrs++
		token := "token-" + string(rune('a'+f.csrs))
		f.tokens[token] = true
		return json.Marshal(issuedCert{CertificateID: "cert" + token, CertificatePEM: f.sign(req.CSR), Token: token})
	case provisionTopic(testTemplate):
		var req struct {
			Token  string            `json:"certificateOwnershipToken"`
			Params map[string]string `json:"parameters"`
		}
		json.Unmarshal(payload, &req)
		if !f.tokens[req.Token] {
			return nil, &Rejected{Topic: topic, StatusCode: 400, ErrorCode: "InvalidCertificateOwnershipToken", ErrorMessage: "unknown token"}
		}
		if !f.allowed[req.Params["SerialNumber"]] {
			return nil, &Rejected{Topic: topic, StatusCode: 403, ErrorCode: "AccessDenied", ErrorMessage: "pre-provisioning hook refused"}
		}
		delete(f.tokens, req.Token)
		return json.Marshal(map[string]any{"thingName": thingPrefix + req.Params["SerialNumber"], "deviceConfiguration": map[string]string{}})
	}
	f.t.Fatalf("unexpected topic %s", topic)
	return nil, nil
}

// fixture: a data partition as CI writes it, a serial number file, and
// the running system (image file, kernel command line, boot ID) of a
// device running green in slot A, with the clock synchronized
type fixture struct {
	dir, status, serial  string
	connected            string
	timeSynced           string
	state, health        string
	image, cmdline, boot string
	claim                *x509.Certificate
	sys                  *fakeSystem
	http                 *http.Client
}

func newFixture(t *testing.T) fixture {
	t.Helper()
	root := t.TempDir()
	fx := fixture{
		dir:        filepath.Join(root, "fleet"),
		status:     filepath.Join(root, "run", "status.json"),
		connected:  filepath.Join(root, "run", "connected"),
		serial:     filepath.Join(root, "serial-number"),
		state:      filepath.Join(root, "data", "demo-ota-agent"),
		health:     filepath.Join(root, "data", "demo-ota-health"),
		image:      filepath.Join(root, "image"),
		cmdline:    filepath.Join(root, "cmdline"),
		boot:       filepath.Join(root, "boot_id"),
		timeSynced: filepath.Join(root, "run", "systemd", "timesync", "synchronized"),
		sys:        &fakeSystem{},
	}
	os.MkdirAll(fx.dir, 0o755)
	os.MkdirAll(fx.health, 0o755)
	fx.syncClock(t)
	fx.boots(t, "A", greenVersion, "boot-1")
	os.WriteFile(fx.serial, []byte(testSerial+"\x00"), 0o444)
	os.WriteFile(filepath.Join(fx.dir, confFile), []byte("# CI\nENDPOINT="+testEndpoint+"\nTEMPLATE="+testTemplate+"\n"), 0o644)

	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(7), Subject: pkix.Name{CommonName: "claim"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}
	der, _ := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	fx.claim, _ = x509.ParseCertificate(der)
	keyDER, _ := x509.MarshalPKCS8PrivateKey(key)
	os.WriteFile(filepath.Join(fx.dir, claimCertFile), pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o644)
	os.WriteFile(filepath.Join(fx.dir, claimKeyFile), pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: keyDER}), 0o600)
	return fx
}

// syncClock creates the file systemd-timesyncd creates once it has set
// the clock
func (fx fixture) syncClock(t *testing.T) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(fx.timeSynced), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fx.timeSynced, nil, 0o644); err != nil {
		t.Fatal(err)
	}
}

// clock and sleeper: time moves only when the agent sleeps; the run
// stops after the given number of sleeps
type clock struct {
	now    time.Time
	sleeps []time.Duration
	stopAt int
	cancel context.CancelFunc
	onWake func(n int)
}

func (c *clock) Now() time.Time { return c.now }

func (c *clock) Sleep(ctx context.Context, d time.Duration) error {
	c.sleeps = append(c.sleeps, d)
	c.now = c.now.Add(d)
	if c.onWake != nil {
		c.onWake(len(c.sleeps))
	}
	if len(c.sleeps) >= c.stopAt {
		c.cancel()
		return context.Canceled
	}
	return nil
}

// Wait is Sleep, then takes a wake-up if one is there: the tests send
// them from onWake
func (c *clock) Wait(ctx context.Context, d time.Duration, wake <-chan struct{}) (bool, error) {
	if err := c.Sleep(ctx, d); err != nil {
		return false, err
	}
	select {
	case <-wake:
		return true, nil
	default:
		return false, nil
	}
}

func run(t *testing.T, fx fixture, iot *fakeIoT, sleeps int, onWake func(int)) (*Agent, *clock) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	c := &clock{now: time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC), stopAt: sleeps, cancel: cancel, onWake: onWake}
	a := &Agent{
		Dir: fx.dir, StatusPath: fx.status, ConnectedPath: fx.connected, SerialPath: fx.serial,
		StateDir: fx.state, HealthDir: fx.health, ImagePath: fx.image, Cmdline: fx.cmdline, BootIDPath: fx.boot,
		TimeSyncedPath: fx.timeSynced,
		Dial:           iot.Dial, HTTP: fx.http, System: fx.sys, Now: c.Now, Sleep: c.Sleep, Wait: c.Wait,
	}
	if err := a.Run(ctx); !errors.Is(err, context.Canceled) {
		t.Fatalf("Run: %v", err)
	}
	return a, c
}

func readStatusFile(t *testing.T, path string) Status {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var s Status
	if err := json.Unmarshal(data, &s); err != nil {
		t.Fatal(err)
	}
	return s
}

func TestProvisionsThenConnectsWithOwnIdentity(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t, testSerial)
	run(t, fx, iot, 1, nil)

	// First connection: the claim; second: the device's own certificate
	if len(iot.dials) != 2 {
		t.Fatalf("dials: %d", len(iot.dials))
	}
	if !iot.dials[0].cert.Equal(fx.claim) || iot.dials[0].clientID != testThing {
		t.Errorf("provisioning connection: client %s, claim certificate %v", iot.dials[0].clientID, iot.dials[0].cert.Equal(fx.claim))
	}
	if iot.dials[1].cert.Equal(fx.claim) || iot.dials[1].clientID != testThing {
		t.Errorf("second connection must use the device certificate as %s", testThing)
	}

	keyPEM, _ := os.ReadFile(filepath.Join(fx.dir, deviceKeyFile))
	id, err := loadIdentity(fx.dir)
	if err != nil || id == nil || id.Thing != testThing {
		t.Fatalf("identity: %+v, %v", id, err)
	}
	if fi, _ := os.Stat(filepath.Join(fx.dir, deviceKeyFile)); fi.Mode().Perm() != 0o600 {
		t.Errorf("device key mode %v", fi.Mode().Perm())
	}
	// The key never leaves the device: not in anything sent
	block, _ := pem.Decode(keyPEM)
	for _, p := range iot.payloads {
		if bytes.Contains(p, keyPEM) || bytes.Contains(p, block.Bytes) || strings.Contains(string(p), "PRIVATE KEY") {
			t.Fatalf("a request holds the device key: %s", p)
		}
	}

	s := readStatusFile(t, fx.status)
	if s.State != StateProvisioned || s.Thing != testThing || !s.Connected || s.Serial != testSerial || s.LastError != "" {
		t.Errorf("status: %+v", s)
	}
}

func TestIdentityNeverUsesClaim(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t, testSerial)
	run(t, fx, iot, 1, nil) // provisions
	iot.dials = nil
	run(t, fx, iot, 1, nil) // restart with an identity
	if len(iot.dials) != 1 || iot.dials[0].cert.Equal(fx.claim) {
		t.Fatalf("with an identity the agent must connect once, with the device certificate: %+v", iot.dials)
	}
	if iot.csrs != 1 {
		t.Errorf("CSRs: %d", iot.csrs)
	}
}

func TestRejectedSerialRetriesWithBackoffAndSameCertificate(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t) // empty allow-list
	_, c := run(t, fx, iot, 4, nil)

	want := []time.Duration{10 * time.Second, 20 * time.Second, 40 * time.Second, 80 * time.Second}
	if len(c.sleeps) != len(want) {
		t.Fatalf("sleeps %v", c.sleeps)
	}
	for i := range want {
		if c.sleeps[i] != want[i] {
			t.Errorf("sleep %d: %v, want %v", i, c.sleeps[i], want[i])
		}
	}
	// One certificate for all attempts: its token is reused
	if iot.csrs != 1 {
		t.Errorf("CSRs: %d, want 1", iot.csrs)
	}
	s := readStatusFile(t, fx.status)
	if s.State != StateRejected || !strings.Contains(s.LastError, "pre-provisioning hook refused") || s.Attempts != 4 || s.NextRetry == "" {
		t.Errorf("status: %+v", s)
	}
	if _, err := os.Stat(filepath.Join(fx.dir, thingFile)); err == nil {
		t.Error("a rejected device has a thing file")
	}
}

func TestOldTokenGetsNewCertificate(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t)
	// 10+20+40+80+160+320+640 s = 21 min, then 15 min each: the 11th
	// attempt starts after 66 min
	_, _ = run(t, fx, iot, 11, nil)
	if iot.csrs != 2 {
		t.Errorf("CSRs after more than %s of retries: %d, want 2", tokenMaxAge, iot.csrs)
	}
}

func TestAllowedLaterProvisions(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t)
	// The serial number is added to the allow-list after the second attempt
	run(t, fx, iot, 3, func(n int) {
		if n == 2 {
			iot.allowed[testSerial] = true
		}
	})
	s := readStatusFile(t, fx.status)
	if s.State != StateProvisioned || s.Thing != testThing || s.LastError != "" || s.Attempts != 0 {
		t.Errorf("status: %+v", s)
	}
	if iot.csrs != 1 {
		t.Errorf("CSRs: %d", iot.csrs)
	}
}

func TestRejectedTokenGetsNewCertificate(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t)
	run(t, fx, iot, 3, func(n int) {
		if n == 1 {
			iot.tokens = map[string]bool{} // AWS forgot the token
			iot.allowed[testSerial] = true
		}
	})
	if iot.csrs != 2 {
		t.Errorf("CSRs: %d, want 2", iot.csrs)
	}
}

func TestNoConfigurationFails(t *testing.T) {
	fx := newFixture(t)
	os.Remove(filepath.Join(fx.dir, confFile))
	iot := newFakeIoT(t, testSerial)
	run(t, fx, iot, 1, nil)
	s := readStatusFile(t, fx.status)
	if s.State != StateFailed || !strings.Contains(s.LastError, "no fleet configuration") || len(iot.dials) != 0 {
		t.Errorf("status: %+v, dials %d", s, len(iot.dials))
	}
}

func TestConnectFailureKeepsProvisioned(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t, testSerial)
	run(t, fx, iot, 1, nil)
	iot.failDial = errors.New("network is unreachable")
	run(t, fx, iot, 1, nil)
	s := readStatusFile(t, fx.status)
	if s.State != StateProvisioned || s.Connected || !strings.Contains(s.LastError, "unreachable") {
		t.Errorf("status: %+v", s)
	}
}

// The health check of a new slot waits for the marker (#73): only a
// connect with the device's own certificate writes it, not provisioning
// with the claim, not a failed connect.
func TestConnectedMarker(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t) // empty allow-list: provisioning is rejected
	run(t, fx, iot, 1, nil)
	if _, err := os.Stat(fx.connected); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("marker after a rejected provisioning: %v", err)
	}

	iot = newFakeIoT(t, testSerial)
	run(t, fx, iot, 1, nil)
	data, err := os.ReadFile(fx.connected)
	if err != nil {
		t.Fatalf("no marker after the connect: %v", err)
	}
	if want := "thing=" + testThing + "\ntime=2026-12-08T12:00:00Z\n"; string(data) != want {
		t.Errorf("marker %q, want %q", data, want)
	}

	os.Remove(fx.connected) // a new boot: /run is empty
	iot.failDial = errors.New("network is unreachable")
	run(t, fx, iot, 1, nil)
	if _, err := os.Stat(fx.connected); !errors.Is(err, fs.ErrNotExist) {
		t.Errorf("marker after a failed connect: %v", err)
	}
}

// Before systemd-timesyncd has set the clock (#92) the agent neither
// provisions nor connects: TLS would refuse AWS IoT's certificate as "not
// yet valid". Waiting is no failed attempt and doesn't grow the backoff.
func TestWaitsForClockSync(t *testing.T) {
	for _, provisioned := range []bool{false, true} {
		fx := newFixture(t)
		iot := newFakeIoT(t, testSerial)
		if provisioned {
			run(t, fx, iot, 1, nil)
			iot.dials = nil
		}
		os.Remove(fx.timeSynced) // a new boot: /run is empty

		var during []Status
		_, c := run(t, fx, iot, 5, func(n int) {
			during = append(during, readStatusFile(t, fx.status))
			if n == 3 {
				fx.syncClock(t)
			}
		})
		for i, s := range during[:3] {
			if s.State != StateWaitingForTime || s.Attempts != 0 || s.Connected || s.LastError != "" || s.NextRetry != "" {
				t.Errorf("provisioned %v, sleep %d while waiting: %+v", provisioned, i+1, s)
			}
			if want := i * 5; s.WaitedSeconds != want {
				t.Errorf("provisioned %v, sleep %d: waited %d s, want %d", provisioned, i+1, s.WaitedSeconds, want)
			}
		}
		for i, d := range c.sleeps[:3] {
			if d != timeSyncPoll {
				t.Errorf("provisioned %v: sleep %d is %s, want %s", provisioned, i+1, d, timeSyncPoll)
			}
		}
		// No connect attempt before the clock is set: the dials all come
		// after the third sleep, from the connected loop's status refresh
		if len(c.sleeps) < 4 || c.sleeps[3] != statusEvery {
			t.Errorf("provisioned %v: after the sync the agent must connect and refresh its status: sleeps %v", provisioned, c.sleeps)
		}
		want := 1
		if !provisioned {
			want = 2 // claim, then the device certificate
		}
		if len(iot.dials) != want {
			t.Errorf("provisioned %v: dials %d, want %d", provisioned, len(iot.dials), want)
		}
		s := readStatusFile(t, fx.status)
		if s.State != StateProvisioned || !s.Connected || s.Attempts != 0 || s.WaitedSeconds != 0 {
			t.Errorf("provisioned %v: status after the sync: %+v", provisioned, s)
		}
	}
}

// The clock is never synchronized (no NTP): the agent keeps waiting and
// never dials, however long
func TestNoClockSyncNoAttempt(t *testing.T) {
	fx := newFixture(t)
	os.Remove(fx.timeSynced)
	iot := newFakeIoT(t, testSerial)
	_, c := run(t, fx, iot, 100, nil)
	if len(iot.dials) != 0 {
		t.Errorf("dials without a synchronized clock: %d", len(iot.dials))
	}
	s := readStatusFile(t, fx.status)
	if s.State != StateWaitingForTime || s.Attempts != 0 || s.WaitedSeconds != 99*5 {
		t.Errorf("status: %+v", s)
	}
	for _, d := range c.sleeps {
		if d != timeSyncPoll {
			t.Fatalf("a sleep of %s: the backoff must not grow while waiting", d)
		}
	}
}

func TestBackoff(t *testing.T) {
	for attempts, want := range map[int]time.Duration{
		1: 10 * time.Second, 2: 20 * time.Second, 7: 640 * time.Second, 8: 15 * time.Minute, 50: 15 * time.Minute,
	} {
		if got := backoff(attempts); got != want {
			t.Errorf("backoff(%d) = %v, want %v", attempts, got, want)
		}
	}
}

func TestReadSerial(t *testing.T) {
	path := filepath.Join(t.TempDir(), "serial")
	for in, want := range map[string]string{
		"100000001234ABCD\x00": "100000001234abcd",
		"100000001234abcd\n":   "100000001234abcd",
		"1234\x00":             "",
		"10000000zzzzzzzz":     "",
	} {
		os.WriteFile(path, []byte(in), 0o644)
		got, err := readSerial(path)
		if got != want || (want == "") != (err != nil) {
			t.Errorf("readSerial(%q) = %q, %v", in, got, err)
		}
	}
}

func TestReadConf(t *testing.T) {
	dir := t.TempDir()
	write := func(s string) { os.WriteFile(filepath.Join(dir, confFile), []byte(s), 0o644) }
	write("ENDPOINT=" + testEndpoint + "\nTEMPLATE=" + testTemplate + "\n")
	if c, err := readConf(dir); err != nil || c.Endpoint != testEndpoint || c.Template != testTemplate {
		t.Errorf("readConf: %+v, %v", c, err)
	}
	for _, bad := range []string{
		"ENDPOINT=example.com\nTEMPLATE=x\n",
		"ENDPOINT=" + testEndpoint + "\n",
		"ENDPOINT=" + testEndpoint + "\nTEMPLATE=a/b\n",
		"ENDPOINT=" + testEndpoint + "\nTEMPLATE=x\nOTHER=1\n",
	} {
		write(bad)
		if _, err := readConf(dir); err == nil {
			t.Errorf("readConf accepted %q", bad)
		}
	}
}

func TestAmazonRoots(t *testing.T) {
	if _, err := amazonRoots(); err != nil {
		t.Fatal(err)
	}
	for _, p := range [][]byte{amazonRootCA1, amazonRootCA3} {
		block, _ := pem.Decode(p)
		c, err := x509.ParseCertificate(block.Bytes)
		if err != nil || !c.IsCA || !strings.HasPrefix(c.Subject.CommonName, "Amazon Root CA ") {
			t.Errorf("embedded CA: %v %v", c.Subject, err)
		}
	}
}

func TestParseRejected(t *testing.T) {
	err := parseRejected("t", []byte(`{"statusCode":403,"errorCode":"AccessDenied","errorMessage":"no"}`))
	var r *Rejected
	if !errors.As(err, &r) || r.StatusCode != 403 || r.tokenRejected() {
		t.Errorf("%+v", r)
	}
	if !(&Rejected{ErrorCode: "InvalidCertificateOwnershipToken"}).tokenRejected() {
		t.Error("token error not recognised")
	}
}
