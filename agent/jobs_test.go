package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The job state machine (jobs.go) against fakes: AWS IoT Jobs and the
// shadow (fakeIoT), S3 (an HTTPS test server), rauc and the reboot
// (fakeSystem). A reboot is played by changing the fixture's slot, boot
// ID, image version and health files and starting the agent again.

const (
	greenVersion = "2026.12.08+abc1234.green"
	blueVersion  = "2026.12.08+abc1234.blue"
	redVersion   = "2026.12.08+abc1234.red-app-init"
	testJobID    = "rollout-blue-1"
)

type fakeJob struct {
	id, status string
	doc        any
}

type jobUpdate struct {
	id, status string
	details    map[string]string
}

// thingRequest answers the Jobs and shadow topics of the test thing.
func (f *fakeIoT) thingRequest(topic string, payload []byte) ([]byte, error) {
	switch {
	case topic == nextJobTopic(testThing):
		for _, j := range f.jobs {
			if j.status == "QUEUED" || j.status == JobInProgress {
				doc, _ := json.Marshal(j.doc)
				return json.Marshal(map[string]any{"execution": map[string]any{
					"jobId": j.id, "status": j.status, "jobDocument": json.RawMessage(doc)}})
			}
		}
		return []byte(`{"timestamp":1}`), nil
	case topic == shadowUpdateTopic(testThing):
		var doc struct {
			State struct {
				Reported Reported `json:"reported"`
			} `json:"state"`
		}
		if err := json.Unmarshal(payload, &doc); err != nil {
			f.t.Fatalf("shadow update %s: %v", payload, err)
		}
		f.shadows = append(f.shadows, doc.State.Reported)
		return []byte(`{}`), nil
	case strings.HasSuffix(topic, "/update"):
		var req struct {
			Status  string            `json:"status"`
			Details map[string]string `json:"statusDetails"`
		}
		if err := json.Unmarshal(payload, &req); err != nil {
			f.t.Fatalf("job update %s: %v", payload, err)
		}
		for _, j := range f.jobs {
			if jobUpdateTopic(testThing, j.id) != topic {
				continue
			}
			if j.status != "QUEUED" && j.status != JobInProgress {
				return nil, &Rejected{Topic: topic, StatusCode: 409, ErrorCode: "TerminalStateReached", ErrorMessage: "job is " + j.status}
			}
			j.status = req.Status
			f.updates = append(f.updates, jobUpdate{j.id, req.Status, req.Details})
			return []byte(`{}`), nil
		}
		return nil, &Rejected{Topic: topic, StatusCode: 404, ErrorCode: "ResourceNotFound", ErrorMessage: "no such job"}
	}
	f.t.Fatalf("unexpected topic %s", topic)
	return nil, nil
}

// terminal: the updates that ended a job
func (f *fakeIoT) terminal() []jobUpdate {
	var out []jobUpdate
	for _, u := range f.updates {
		if u.status != JobInProgress {
			out = append(out, u)
		}
	}
	return out
}

func (f *fakeIoT) phases() []string {
	var out []string
	for _, u := range f.updates {
		if u.status == JobInProgress {
			out = append(out, u.details["phase"])
		}
	}
	return out
}

type fakeSystem struct {
	installs   [][]byte // the bundles installed
	reboots    int
	installErr error
	// rauc status; nil: no slots
	slots         map[string]Slot
	markActive    int // rauc status mark-active other
	markActiveErr error
}

func (s *fakeSystem) Slots(context.Context) (map[string]Slot, error) { return s.slots, nil }

func (s *fakeSystem) MarkActiveOther(context.Context) error {
	s.markActive++
	return s.markActiveErr
}

func (s *fakeSystem) Install(_ context.Context, bundle string) error {
	data, err := os.ReadFile(bundle)
	if err != nil {
		return err
	}
	s.installs = append(s.installs, data)
	return s.installErr
}

func (s *fakeSystem) Reboot() error { s.reboots++; return nil }

// boots sets the running system: slot, image version (and its colour),
// boot ID
func (fx fixture) boots(t *testing.T, slot, version, bootID string) {
	t.Helper()
	colour := strings.SplitN(strings.SplitN(version, ".", 4)[3], "-", 2)[0]
	os.WriteFile(fx.image, []byte("COLOUR="+colour+"\nVERSION="+version+"\nCOMMIT=abc1234\n"), 0o644)
	os.WriteFile(fx.cmdline, []byte("console=ttyS0,115200 rootwait rauc.slot="+slot+"\n"), 0o644)
	os.WriteFile(fx.boot, []byte(bootID+"\n"), 0o644)
}

// healthOf writes demo-ota-health's result file of a slot
func (fx fixture) healthOf(slot, state, reason, bootID string) {
	os.WriteFile(filepath.Join(fx.health, slot), []byte("# Health check of slot "+slot+"\n[health-check]\nstate="+state+
		"\nreason="+reason+"\nboot_id="+bootID+"\ntime=2026-12-08T12:00:00Z\nwait_seconds=60\n"), 0o644)
}

// bundleServer plays S3: the bundle at /bundle, AccessDenied elsewhere
type bundleServer struct {
	*httptest.Server
	hits   int
	bundle []byte
}

func newBundleServer(t *testing.T, fx *fixture) *bundleServer {
	b := &bundleServer{bundle: []byte("a signed RAUC bundle")}
	b.Server = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b.hits++
		if r.URL.Path != "/bundle" {
			w.WriteHeader(http.StatusForbidden)
			w.Write([]byte(`<?xml version="1.0"?><Error><Code>AccessDenied</Code><Message>Request has expired</Message></Error>`))
			return
		}
		w.Write(b.bundle)
	}))
	t.Cleanup(b.Close)
	fx.http = b.Client()
	return b
}

func (b *bundleServer) sha() string {
	h := sha256.Sum256(b.bundle)
	return hex.EncodeToString(h[:])
}

func (b *bundleServer) install(version string) JobDocument {
	return JobDocument{Operation: OpInstall, Version: version, URL: b.URL + "/bundle?X-Amz-Signature=secret", SHA256: b.sha()}
}

// provisioned: a device that has its identity, running green in slot A
func provisioned(t *testing.T) (fixture, *fakeIoT, *bundleServer) {
	t.Helper()
	fx := newFixture(t)
	srv := newBundleServer(t, &fx)
	iot := newFakeIoT(t, testSerial)
	run(t, fx, iot, 1, nil)
	iot.shadows, iot.payloads = nil, nil
	return fx, iot, srv
}

func pendingExists(fx fixture) bool {
	_, err := os.Stat(filepath.Join(fx.state, jobFile))
	return err == nil
}

func TestStartReportsShadowAndSubscribes(t *testing.T) {
	fx := newFixture(t)
	iot := newFakeIoT(t, testSerial)
	run(t, fx, iot, 1, nil)
	if iot.subs[notifyNextTopic(testThing)] == nil {
		t.Error("not subscribed to notify-next")
	}
	if len(iot.shadows) != 1 {
		t.Fatalf("shadow updates: %+v", iot.shadows)
	}
	if r := iot.shadows[0]; r.Version != greenVersion || r.Colour != "green" || r.Slot != "A" || r.LastJob != nil {
		t.Errorf("shadow at start: %+v", r)
	}
}

// Connected without a job: the reported state again every shadowEvery,
// last_job left as it is (#77)
func TestShadowHeartbeat(t *testing.T) {
	fx, iot, _ := provisioned(t)
	// The connect, then 25 minutes of 30 s ticks: two heartbeats
	sleeps := int(25*time.Minute/statusEvery) + 1
	run(t, fx, iot, sleeps, nil)
	if len(iot.shadows) != 3 {
		t.Fatalf("shadow updates in 25 minutes: %d, want 3", len(iot.shadows))
	}
	for i, r := range iot.shadows {
		if r.Version != greenVersion || r.Colour != "green" || r.Slot != "A" || r.LastJob != nil {
			t.Errorf("shadow update %d: %+v", i, r)
		}
	}
}

func TestInstallRebootsAndSucceedsAfterHealthCheck(t *testing.T) {
	fx, iot, srv := provisioned(t)
	iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: srv.install(blueVersion)}}
	run(t, fx, iot, 1, nil)

	if len(fx.sys.installs) != 1 || string(fx.sys.installs[0]) != string(srv.bundle) || fx.sys.reboots != 1 {
		t.Fatalf("installs %d, reboots %d", len(fx.sys.installs), fx.sys.reboots)
	}
	if got := strings.Join(iot.phases(), ","); got != "downloading,installing,rebooting" {
		t.Errorf("IN_PROGRESS phases: %s", got)
	}
	if len(iot.terminal()) != 0 {
		t.Fatalf("reported before the reboot: %+v", iot.terminal())
	}
	if _, err := os.Stat(filepath.Join(fx.state, bundleFile)); err == nil {
		t.Error("the bundle is still in the state directory")
	}
	p, _ := loadPending(fx.state)
	if p == nil || p.JobID != testJobID || p.FromSlot != "A" || p.ToSlot != "B" || p.InstallBootID != "boot-1" {
		t.Fatalf("job.json: %+v", p)
	}
	if s := readStatusFile(t, fx.status); s.Job == nil || s.Job.Phase != PhaseRebooting {
		t.Errorf("status: %+v", s.Job)
	}

	// The new slot boots; the health check is still waiting
	fx.boots(t, "B", blueVersion, "boot-2")
	fx.healthOf("B", "waiting", "checks the web app 60 s after its start", "boot-2")
	run(t, fx, iot, 2, nil)
	if len(iot.terminal()) != 0 || !pendingExists(fx) {
		t.Fatalf("reported before the health check decided: %+v", iot.terminal())
	}
	if s := readStatusFile(t, fx.status); s.Job == nil || s.Job.Phase != PhaseHealthCheck {
		t.Errorf("status: %+v", s.Job)
	}

	// It passes
	fx.healthOf("B", "passed", "the web app answers /status and was not restarted; slot marked good", "boot-2")
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobSucceeded {
		t.Fatalf("result: %+v", end)
	}
	d := end[0].details
	if d["from_version"] != greenVersion || d["to_version"] != blueVersion || d["from_slot"] != "A" || d["to_slot"] != "B" ||
		!strings.Contains(d["reason"], "passed the health check") {
		t.Errorf("statusDetails: %v", d)
	}
	if pendingExists(fx) {
		t.Error("job.json kept after the result was reported")
	}
	last := iot.shadows[len(iot.shadows)-1]
	if last.Version != blueVersion || last.Colour != "blue" || last.Slot != "B" || last.LastJob == nil ||
		last.LastJob.ID != testJobID || last.LastJob.Result != JobSucceeded {
		t.Errorf("shadow: %+v %+v", last, last.LastJob)
	}
	if s := readStatusFile(t, fx.status); s.Job == nil || s.Job.Result != JobSucceeded || s.Job.Phase != PhaseDone {
		t.Errorf("status: %+v", s.Job)
	}
	if len(fx.sys.installs) != 1 {
		t.Error("installed again after the reboot")
	}
}

func TestSameVersionSucceedsWithoutDownload(t *testing.T) {
	fx, iot, srv := provisioned(t)
	iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: srv.install(greenVersion)}}
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobSucceeded || !strings.Contains(end[0].details["reason"], "already running") {
		t.Fatalf("result: %+v", end)
	}
	if srv.hits != 0 || len(fx.sys.installs) != 0 || fx.sys.reboots != 0 || len(iot.phases()) != 0 {
		t.Errorf("downloads %d, installs %d, reboots %d, IN_PROGRESS %v", srv.hits, len(fx.sys.installs), fx.sys.reboots, iot.phases())
	}
}

// red-app-init / red-app-run: the new slot boots, its health check fails
// and falls back; the old slot reports
func TestFailedHealthCheckReportsAfterFallback(t *testing.T) {
	fx, iot, srv := provisioned(t)
	fx.healthOf("B", "passed", "an older boot", "boot-0")
	iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: srv.install(redVersion)}}
	run(t, fx, iot, 1, nil)

	fx.boots(t, "B", redVersion, "boot-2")
	fx.healthOf("B", "failed", "the web app does not answer /status; slot marked bad, rebooting into slot A", "boot-2")
	run(t, fx, iot, 1, nil)
	if len(iot.terminal()) != 0 {
		t.Fatalf("the red slot reported: %+v", iot.terminal())
	}

	fx.boots(t, "A", greenVersion, "boot-3")
	fx.healthOf("A", "passed", "slot marked good", "boot-3")
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobFailed {
		t.Fatalf("result: %+v", end)
	}
	if r := end[0].details["reason"]; !strings.Contains(r, "fell back to slot A") || !strings.Contains(r, "does not answer /status") {
		t.Errorf("reason: %s", r)
	}
	if last := iot.shadows[len(iot.shadows)-1]; last.Version != greenVersion || last.Slot != "A" || last.LastJob.Result != JobFailed {
		t.Errorf("shadow: %+v", last)
	}
}

// red-boot: the new slot never runs; boot counting falls back. Its health
// file is from before the install and must not be taken as the reason.
func TestSlotThatNeverBootsReportsFailed(t *testing.T) {
	fx, iot, srv := provisioned(t)
	fx.healthOf("B", "passed", "an older boot", "boot-0")
	iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: srv.install("2026.12.08+abc1234.red-boot")}}
	run(t, fx, iot, 1, nil)

	fx.boots(t, "A", greenVersion, "boot-4")
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobFailed || !strings.Contains(end[0].details["reason"], "slot B did not boot") {
		t.Fatalf("result: %+v", end)
	}
}

func TestFailuresBeforeTheRebootReportFailed(t *testing.T) {
	for name, tc := range map[string]struct {
		change func(*JobDocument, *fakeSystem)
		reason string
	}{
		"checksum": {func(d *JobDocument, _ *fakeSystem) { d.SHA256 = strings.Repeat("0", 64) }, "checksum"},
		"download": {func(d *JobDocument, _ *fakeSystem) { d.URL = strings.Replace(d.URL, "/bundle", "/expired", 1) }, "HTTP 403 AccessDenied"},
		"install": {func(_ *JobDocument, s *fakeSystem) {
			s.installErr = errors.New("rauc install: signature verification failed")
		}, "signature verification failed"},
		"document":   {func(d *JobDocument, _ *fakeSystem) { d.URL = "${aws:iot:s3-presigned-url:https://x}" }, "job document"},
		"unknown op": {func(d *JobDocument, _ *fakeSystem) { d.Operation = "format" }, "unknown operation"},
	} {
		t.Run(name, func(t *testing.T) {
			fx, iot, srv := provisioned(t)
			doc := srv.install(blueVersion)
			tc.change(&doc, fx.sys)
			iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: doc}}
			run(t, fx, iot, 1, nil)
			end := iot.terminal()
			if len(end) != 1 || end[0].status != JobFailed || !strings.Contains(end[0].details["reason"], tc.reason) {
				t.Fatalf("result: %+v", end)
			}
			if strings.Contains(end[0].details["reason"], "secret") {
				t.Errorf("the pre-signed URL's signature is in the reason: %s", end[0].details["reason"])
			}
			if fx.sys.reboots != 0 || pendingExists(fx) {
				t.Errorf("reboots %d, job.json %v", fx.sys.reboots, pendingExists(fx))
			}
			if _, err := os.Stat(filepath.Join(fx.state, bundleFile)); err == nil {
				t.Error("the bundle is left in the state directory")
			}
		})
	}
}

func rollbackJob() []*fakeJob {
	return []*fakeJob{{id: "rollback-1", status: "QUEUED", doc: JobDocument{Operation: OpRollback}}}
}

// After blue was installed into slot B and passed, the device runs blue
// in slot B; the rollback switches back to green in slot A (#76)
func TestRollbackSwitchesAndSucceedsAfterHealthCheck(t *testing.T) {
	fx, iot, _ := provisioned(t)
	fx.boots(t, "B", blueVersion, "boot-2")
	fx.healthOf("A", "passed", "an older boot", "boot-1")
	fx.sys.slots = map[string]Slot{"A": {"good", greenVersion}, "B": {"good", blueVersion}}
	iot.jobs = rollbackJob()
	run(t, fx, iot, 1, nil)

	if fx.sys.markActive != 1 || fx.sys.reboots != 1 || len(fx.sys.installs) != 0 {
		t.Fatalf("mark-active %d, reboots %d, installs %d", fx.sys.markActive, fx.sys.reboots, len(fx.sys.installs))
	}
	if got := strings.Join(iot.phases(), ","); got != PhaseSwitching+","+PhaseRebooting {
		t.Errorf("IN_PROGRESS phases: %s", got)
	}
	if len(iot.terminal()) != 0 {
		t.Fatalf("reported before the reboot: %+v", iot.terminal())
	}
	p, _ := loadPending(fx.state)
	if p == nil || p.Operation != OpRollback || p.FromSlot != "B" || p.ToSlot != "A" || p.ToVersion != greenVersion || p.StaleHealthBootID != "boot-1" {
		t.Fatalf("job.json: %+v", p)
	}

	// Slot A boots; its old health result does not count
	fx.boots(t, "A", greenVersion, "boot-3")
	run(t, fx, iot, 1, nil)
	if len(iot.terminal()) != 0 {
		t.Fatalf("decided on an old health result: %+v", iot.terminal())
	}
	fx.healthOf("A", "passed", "the web app answers /status and was not restarted; slot marked good", "boot-3")
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobSucceeded {
		t.Fatalf("result: %+v", end)
	}
	d := end[0].details
	if d["operation"] != OpRollback || d["from_version"] != blueVersion || d["to_version"] != greenVersion ||
		d["from_slot"] != "B" || d["to_slot"] != "A" || !strings.Contains(d["reason"], "rolled back to slot A") {
		t.Errorf("statusDetails: %v", d)
	}
	last := iot.shadows[len(iot.shadows)-1]
	if last.Colour != "green" || last.Slot != "A" || last.LastJob == nil || last.LastJob.Operation != OpRollback || last.LastJob.Result != JobSucceeded {
		t.Errorf("shadow: %+v %+v", last, last.LastJob)
	}
	if pendingExists(fx) {
		t.Error("job.json kept after the result was reported")
	}
}

// After a fresh flash RAUC knows no bundle version for the other slot:
// the result names the version that booted
func TestRollbackToTheFlashedImageReportsTheBootedVersion(t *testing.T) {
	fx, iot, _ := provisioned(t)
	fx.sys.slots = map[string]Slot{"A": {"good", ""}, "B": {"good", ""}}
	iot.jobs = rollbackJob()
	run(t, fx, iot, 1, nil)
	fx.boots(t, "B", greenVersion, "boot-2")
	fx.healthOf("B", "passed", "slot marked good", "boot-2")
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobSucceeded || end[0].details["to_version"] != greenVersion {
		t.Fatalf("result: %+v", end)
	}
}

func TestRollbackRefusedWhenTheOtherSlotIsNotGood(t *testing.T) {
	for name, slots := range map[string]map[string]Slot{
		"bad":     {"A": {"good", ""}, "B": {"bad", "2026.12.08+abc1234.red-boot"}},
		"missing": {"A": {"good", ""}},
	} {
		t.Run(name, func(t *testing.T) {
			fx, iot, _ := provisioned(t)
			fx.sys.slots = slots
			iot.jobs = rollbackJob()
			run(t, fx, iot, 1, nil)
			end := iot.terminal()
			if len(end) != 1 || end[0].status != JobFailed || end[0].details["operation"] != OpRollback {
				t.Fatalf("result: %+v", end)
			}
			if name == "bad" && !strings.Contains(end[0].details["reason"], "slot B is not good (boot status bad)") {
				t.Errorf("reason: %s", end[0].details["reason"])
			}
			if fx.sys.markActive != 0 || fx.sys.reboots != 0 || pendingExists(fx) {
				t.Errorf("mark-active %d, reboots %d, job.json %v", fx.sys.markActive, fx.sys.reboots, pendingExists(fx))
			}
		})
	}
}

func TestRollbackMarkActiveFails(t *testing.T) {
	fx, iot, _ := provisioned(t)
	fx.sys.slots = map[string]Slot{"A": {"good", ""}, "B": {"good", blueVersion}}
	fx.sys.markActiveErr = errors.New("rauc status mark-active other: exit status 1: failed")
	iot.jobs = rollbackJob()
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobFailed || !strings.Contains(end[0].details["reason"], "mark-active") {
		t.Fatalf("result: %+v", end)
	}
	if fx.sys.reboots != 0 || pendingExists(fx) {
		t.Errorf("reboots %d, job.json %v", fx.sys.reboots, pendingExists(fx))
	}
}

// The slot rolled back to fails its health check now: the health check
// falls back, and the slot the rollback started from reports
func TestRollbackFallsBack(t *testing.T) {
	fx, iot, _ := provisioned(t)
	fx.sys.slots = map[string]Slot{"A": {"good", ""}, "B": {"good", blueVersion}}
	iot.jobs = rollbackJob()
	run(t, fx, iot, 1, nil)
	fx.boots(t, "B", blueVersion, "boot-2")
	fx.healthOf("B", "failed", "the web app does not answer /status; slot marked bad, rebooting into slot A", "boot-2")
	run(t, fx, iot, 1, nil)
	fx.boots(t, "A", greenVersion, "boot-3")
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobFailed || !strings.Contains(end[0].details["reason"], "fell back to slot A") {
		t.Fatalf("result: %+v", end)
	}
}

// job.json of an agent before #76 has no operation: an install
func TestPendingWithoutOperationIsAnInstall(t *testing.T) {
	fx, iot, _ := provisioned(t)
	os.MkdirAll(fx.state, 0o700)
	os.WriteFile(filepath.Join(fx.state, jobFile), []byte(`{"job_id":"`+testJobID+`","from_version":"`+greenVersion+
		`","to_version":"`+blueVersion+`","from_slot":"A","to_slot":"B","install_boot_id":"boot-1"}`), 0o600)
	iot.jobs = []*fakeJob{{id: testJobID, status: JobInProgress, doc: JobDocument{Operation: OpInstall}}}
	fx.boots(t, "B", blueVersion, "boot-2")
	fx.healthOf("B", "passed", "ok", "boot-2")
	run(t, fx, iot, 1, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobSucceeded || end[0].details["operation"] != OpInstall {
		t.Fatalf("result: %+v", end)
	}
}

func TestParseRaucSlots(t *testing.T) {
	out := `RAUC_SYSTEM_COMPATIBLE='demo-ota-rpi4'
RAUC_SYSTEM_BOOTED_BOOTNAME='B'
RAUC_BOOT_PRIMARY='rootfs.1'
RAUC_SYSTEM_SLOTS='rootfs.1 rootfs.0'
RAUC_SLOT_STATE_1='booted'
RAUC_SLOT_CLASS_1='rootfs'
RAUC_SLOT_DEVICE_1='/dev/demo-ota/rootfs-b'
RAUC_SLOT_BOOTNAME_1='B'
RAUC_SLOT_BOOT_STATUS_1='good'
RAUC_SLOT_STATUS_BUNDLE_COMPATIBLE_1='demo-ota-rpi4'
RAUC_SLOT_STATUS_BUNDLE_VERSION_1='` + blueVersion + `'
RAUC_SLOT_STATE_2='inactive'
RAUC_SLOT_BOOTNAME_2='A'
RAUC_SLOT_BOOT_STATUS_2='bad'
`
	got := parseRaucSlots([]byte(out))
	if len(got) != 2 || got["B"] != (Slot{"good", blueVersion}) || got["A"] != (Slot{"bad", ""}) {
		t.Errorf("slots: %+v", got)
	}
}

func TestNotifyNextStartsJob(t *testing.T) {
	fx, iot, srv := provisioned(t)
	run(t, fx, iot, 3, func(n int) {
		if n == 1 {
			iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: srv.install(greenVersion)}}
			iot.subs[notifyNextTopic(testThing)]([]byte(`{"execution":{}}`))
		}
	})
	if end := iot.terminal(); len(end) != 1 || end[0].status != JobSucceeded {
		t.Fatalf("result: %+v", end)
	}
}

func TestCancelledJobIsDropped(t *testing.T) {
	fx, iot, srv := provisioned(t)
	job := &fakeJob{id: testJobID, status: "QUEUED", doc: srv.install(blueVersion)}
	iot.jobs = []*fakeJob{job}
	// Cancelled between $next/get and the first update
	conn := &fakeConn{f: iot}
	j := &jobs{a: &Agent{StateDir: fx.state, HealthDir: fx.health, HTTP: fx.http, System: fx.sys, Now: time.Now}, conn: conn, thing: testThing}
	doc, _ := json.Marshal(job.doc)
	job.status = "CANCELED"
	if err := j.run(context.Background(), Device{Version: greenVersion, Slot: "A", BootID: "boot-1"},
		jobExecution{JobID: testJobID, Status: "QUEUED", JobDocument: doc}); err != nil {
		t.Fatal(err)
	}
	if srv.hits != 0 || len(fx.sys.installs) != 0 || fx.sys.reboots != 0 {
		t.Errorf("a cancelled job went on: downloads %d, installs %d", srv.hits, len(fx.sys.installs))
	}
}

func TestRestartBeforeTheRebootRebootsAgain(t *testing.T) {
	fx, iot, srv := provisioned(t)
	iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: srv.install(blueVersion)}}
	run(t, fx, iot, 1, nil)
	run(t, fx, iot, 2, nil) // same boot: the agent was restarted
	if fx.sys.reboots != 2 || len(fx.sys.installs) != 1 || len(iot.terminal()) != 0 {
		t.Errorf("reboots %d, installs %d, results %+v", fx.sys.reboots, len(fx.sys.installs), iot.terminal())
	}
}

func TestResultIsRetriedUntilAccepted(t *testing.T) {
	fx, iot, srv := provisioned(t)
	iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: srv.install(blueVersion)}}
	run(t, fx, iot, 1, nil)
	fx.boots(t, "B", blueVersion, "boot-2")
	fx.healthOf("B", "passed", "ok", "boot-2")

	iot.silent = "/update"
	run(t, fx, iot, 1, nil)
	if !pendingExists(fx) {
		t.Fatal("job.json removed although the result got no answer")
	}
	if s := readStatusFile(t, fx.status); !strings.Contains(s.LastError, "no answer") {
		t.Errorf("status: %+v", s)
	}
	iot.silent = ""
	run(t, fx, iot, 1, nil)
	if end := iot.terminal(); len(end) != 1 || end[0].status != JobSucceeded || pendingExists(fx) {
		t.Fatalf("result: %+v", end)
	}
}

func TestNoHealthResultTimesOut(t *testing.T) {
	fx, iot, srv := provisioned(t)
	iot.jobs = []*fakeJob{{id: testJobID, status: "QUEUED", doc: srv.install(blueVersion)}}
	run(t, fx, iot, 1, nil)
	fx.boots(t, "B", blueVersion, "boot-2") // no health file for this boot
	run(t, fx, iot, int(healthTimeout/statusEvery)-1, nil)
	if len(iot.terminal()) != 0 {
		t.Fatalf("gave up early: %+v", iot.terminal())
	}
	run(t, fx, iot, int(healthTimeout/statusEvery)+2, nil)
	end := iot.terminal()
	if len(end) != 1 || end[0].status != JobFailed || !strings.Contains(end[0].details["reason"], "no result of the health check") {
		t.Fatalf("result: %+v", end)
	}
}

func TestJobDocumentValidate(t *testing.T) {
	good := JobDocument{Operation: OpInstall, Version: blueVersion, URL: "https://b.s3.eu-north-1.amazonaws.com/k?X-Amz-Signature=s", SHA256: strings.Repeat("a", 64)}
	if err := good.validate(); err != nil {
		t.Error(err)
	}
	for _, bad := range []JobDocument{
		{Operation: OpInstall, Version: "", URL: good.URL, SHA256: good.SHA256},
		{Operation: OpInstall, Version: "a b", URL: good.URL, SHA256: good.SHA256},
		{Operation: OpInstall, Version: blueVersion, URL: "http://x", SHA256: good.SHA256},
		{Operation: OpInstall, Version: blueVersion, URL: good.URL, SHA256: strings.Repeat("A", 64)},
		{Operation: "reboot"},
	} {
		if bad.validate() == nil {
			t.Errorf("accepted %+v", bad)
		}
	}
}

// A failed rauc install's reason is RAUC's LastError, not the closing
// "Installing ... failed" line (#88).
func TestRaucErrorPicksLastError(t *testing.T) {
	for name, tc := range map[string]struct{ out, want string }{
		"signature": {
			out: "installing\n" +
				"  0% Installing\n" +
				"  0% Determining slot states\n" +
				" 20% Determining slot states done.\n" +
				" 20% Checking bundle\n" +
				" 20% Verifying signature\n" +
				" 40% Verifying signature failed.\n" +
				" 40% Checking bundle failed.\n" +
				"100% Installing failed.\n" +
				"LastError: signature verification failed: Verify error: unsuitable certificate purpose\n" +
				"Installing `/data/demo-ota-agent/bundle.raucb` failed\n",
			want: "signature verification failed: Verify error: unsuitable certificate purpose",
		},
		"no LastError": {
			out:  "rauc: error: Failed to connect to the RAUC service\n",
			want: "rauc: error: Failed to connect to the RAUC service",
		},
		"empty LastError": {
			out:  "LastError: \nInstalling `/data/demo-ota-agent/bundle.raucb` failed\n",
			want: "Installing `/data/demo-ota-agent/bundle.raucb` failed",
		},
	} {
		t.Run(name, func(t *testing.T) {
			if got := raucError([]byte(tc.out)); got != tc.want {
				t.Errorf("raucError = %q, want %q", got, tc.want)
			}
		})
	}
}
