package main

// IoT Jobs on the device (#74): the job document (docs/fleet-jobs.md),
// the MQTT API of AWS IoT Jobs, and what the agent does with a job.
//
// An install job goes through these steps; each one that fails reports
// FAILED, and nothing after a failure reboots:
//
//  1. Already running the job's version: SUCCEEDED, nothing else.
//  2. IN_PROGRESS, download the bundle to the state directory, check its
//     SHA-256, rauc install (into the slot not booted).
//  3. Save the job in job.json (it must survive the reboot), reboot.
//  4. After the reboot (decide): the new slot booted and its health check
//     passed in this boot: SUCCEEDED. The old slot booted again (boot
//     counting or the health check fell back): FAILED with the reason.
//     The new slot booted and its health check failed: nothing yet; the
//     health check reboots, and step 4 runs again in the old slot.
//
// A rollback job (#76) switches to the slot not booted, if RAUC sees it
// as good, and is decided after the reboot as an install is (step 4):
//
//  1. The other slot is not good (rauc status): FAILED, nothing changes.
//  2. IN_PROGRESS, rauc status mark-active other, save job.json, reboot.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Files in the agent's state directory (/data/demo-ota-agent)
const (
	jobFile    = "job.json"     // the job across the reboot
	bundleFile = "bundle.raucb" // the download, removed after the install
)

// Operations of the job document
const (
	OpInstall  = "install"
	OpRollback = "rollback"
)

// Job execution states the agent reports (AWS IoT Jobs)
const (
	JobInProgress = "IN_PROGRESS"
	JobSucceeded  = "SUCCEEDED"
	JobFailed     = "FAILED"
)

// Phases of the current job, in the status file
const (
	PhaseDownloading = "downloading"
	PhaseSwitching   = "switching slots" // rollback: rauc status mark-active
	PhaseInstalling  = "installing"
	PhaseRebooting   = "rebooting"
	PhaseHealthCheck = "waiting for the health check"
	PhaseDone        = "done"
)

// The topics of the Jobs MQTT API for a thing
// https://docs.aws.amazon.com/iot/latest/developerguide/jobs-mqtt-api.html
func notifyNextTopic(thing string) string { return "$aws/things/" + thing + "/jobs/notify-next" }
func nextJobTopic(thing string) string    { return "$aws/things/" + thing + "/jobs/$next/get" }
func jobUpdateTopic(thing, id string) string {
	return "$aws/things/" + thing + "/jobs/" + id + "/update"
}
func shadowUpdateTopic(thing string) string { return "$aws/things/" + thing + "/shadow/update" }

// JobDocument is what the rollout (#75) or rollback (#76) workflow puts
// into the job; docs/fleet-jobs.md.
type JobDocument struct {
	Operation string `json:"operation"`
	Version   string `json:"version,omitempty"`
	URL       string `json:"url,omitempty"`
	SHA256    string `json:"sha256,omitempty"`
}

var (
	versionRe = regexp.MustCompile(`^[0-9A-Za-z._+-]{1,128}$`)
	sha256Re  = regexp.MustCompile(`^[0-9a-f]{64}$`)
	jobIDRe   = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)
)

func (d JobDocument) validate() error {
	switch d.Operation {
	case OpInstall:
		if !versionRe.MatchString(d.Version) {
			return fmt.Errorf("install: version %q is not a demoOTA image version", d.Version)
		}
		if !strings.HasPrefix(d.URL, "https://") {
			return errors.New("install: url is not an https URL (IoT Jobs replaces the ${aws:iot:s3-presigned-url:...} placeholder only when the job has a presignedUrlConfig)")
		}
		if !sha256Re.MatchString(d.SHA256) {
			return fmt.Errorf("install: sha256 %q is not 64 lowercase hex digits", d.SHA256)
		}
		return nil
	case OpRollback:
		return nil
	}
	return fmt.Errorf("unknown operation %q", d.Operation)
}

// jobExecution is the part of a job execution the agent reads
type jobExecution struct {
	JobID       string          `json:"jobId"`
	Status      string          `json:"status"`
	JobDocument json.RawMessage `json:"jobDocument"`
}

// PendingJob is job.json: an installed job or a rollback waiting for the
// reboot and the health check. Written just before the reboot, removed
// once the result reached AWS IoT.
type PendingJob struct {
	JobID string `json:"job_id"`
	// install (also when empty: job.json of agents before #76) or rollback
	Operation string `json:"operation,omitempty"`
	// ToVersion: for a rollback, the bundle version RAUC knows for the
	// slot; empty for a slot with the flashed image
	FromVersion string `json:"from_version"`
	ToVersion   string `json:"to_version"`
	FromSlot    string `json:"from_slot"`
	ToSlot      string `json:"to_slot"`
	// The boot in which rauc install (rollback: mark-active) ran: the same
	// boot ID after a restart of the agent means the reboot has not
	// happened yet
	InstallBootID string `json:"install_boot_id"`
	// boot_id in the new slot's health file before the install or the
	// switch: a result
	// with this boot ID is older than the job (the Pi has no clock that
	// survives a reboot, so times can't tell)
	StaleHealthBootID string `json:"stale_health_boot_id,omitempty"`
	InstalledAt       string `json:"installed_at"`
}

func loadPending(dir string) (*PendingJob, error) {
	data, err := os.ReadFile(filepath.Join(dir, jobFile))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var p PendingJob
	if err := json.Unmarshal(data, &p); err != nil {
		return nil, fmt.Errorf("%s: %w", jobFile, err)
	}
	return &p, nil
}

func savePending(dir string, p *PendingJob) error {
	data, err := json.MarshalIndent(p, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic(filepath.Join(dir, jobFile), append(data, '\n'), 0o600)
}

// outcome is a job's end: SUCCEEDED or FAILED, and what the status
// details say about it
type outcome struct {
	Status  string
	Details map[string]string
}

// maxReason: statusDetails values are limited to 1024 characters
const maxReason = 500

func details(op string, from, to string, fromSlot, toSlot string, reason string) map[string]string {
	if len(reason) > maxReason {
		reason = reason[:maxReason] + "..."
	}
	d := map[string]string{"operation": op, "reason": reason}
	for k, v := range map[string]string{"from_version": from, "to_version": to, "from_slot": fromSlot, "to_slot": toSlot} {
		if v != "" {
			d[k] = v
		}
	}
	return d
}

// jobs is the agent's work while it is connected: it finishes a pending
// job, then asks for the next one when woken (start, notify-next,
// reconnect).
type jobs struct {
	a     *Agent
	conn  Conn
	thing string
	// set when the agent asked for the reboot in this process: asked once
	rebootAsked bool
	// the last shadow update (sent, answered or not): the next heartbeat
	// is shadowEvery after it
	shadowAt time.Time
}

// check runs once per wake-up or tick. ask: ask AWS IoT for the next job.
// It returns whether the next tick should ask again.
func (j *jobs) check(ctx context.Context, ask bool) (bool, error) {
	dev, err := j.a.device()
	if err != nil {
		return ask, err
	}
	p, err := loadPending(j.a.StateDir)
	if err != nil {
		return ask, err
	}
	if p != nil {
		done, err := j.finish(ctx, dev, p)
		if err != nil || !done {
			return ask, err
		}
		ask = true // a job may have been queued meanwhile
	}
	if !ask {
		return false, nil
	}
	return false, j.next(ctx, dev)
}

// next asks for the next pending job execution and carries it out.
func (j *jobs) next(ctx context.Context, dev Device) error {
	rctx, cancel := context.WithTimeout(ctx, requestTimeout)
	payload, err := j.conn.Request(rctx, nextJobTopic(j.thing), []byte(`{}`))
	cancel()
	if err != nil {
		return fmt.Errorf("next job: %w", err)
	}
	var resp struct {
		Execution *jobExecution `json:"execution"`
	}
	if err := json.Unmarshal(payload, &resp); err != nil {
		return fmt.Errorf("next job: %w", err)
	}
	if resp.Execution == nil {
		return nil // no job
	}
	return j.run(ctx, dev, *resp.Execution)
}

// run carries out one job execution (QUEUED, or IN_PROGRESS when it was
// interrupted before the reboot: started again from the beginning).
func (j *jobs) run(ctx context.Context, dev Device, ex jobExecution) error {
	a := j.a
	if !jobIDRe.MatchString(ex.JobID) {
		return fmt.Errorf("job ID %q", ex.JobID)
	}
	var doc JobDocument
	err := json.Unmarshal(ex.JobDocument, &doc)
	if err == nil {
		err = doc.validate()
	}
	if err != nil {
		return j.end(ctx, ex.JobID, dev, outcome{JobFailed, details(doc.Operation, dev.Version, "", dev.Slot, "", "job document: "+err.Error())})
	}
	log.Printf("job %s: %s %s (running %s in slot %s)", ex.JobID, doc.Operation, doc.Version, dev.Version, dev.Slot)
	a.setJob(&JobStatus{ID: ex.JobID, Operation: doc.Operation, FromVersion: dev.Version, ToVersion: doc.Version})

	switch {
	case doc.Operation == OpRollback:
		return j.rollback(ctx, dev, ex.JobID)
	case doc.Version == dev.Version:
		return j.end(ctx, ex.JobID, dev, outcome{JobSucceeded, details(doc.Operation, dev.Version, doc.Version, dev.Slot, dev.Slot, "already running "+doc.Version+"; nothing installed")})
	case otherSlot(dev.Slot) == "":
		return j.end(ctx, ex.JobID, dev, outcome{JobFailed, details(doc.Operation, dev.Version, doc.Version, "", "", "not booted from a RAUC slot (no rauc.slot=A or B on the kernel command line)")})
	}
	to := otherSlot(dev.Slot)
	fail := func(reason string) error {
		return j.end(ctx, ex.JobID, dev, outcome{JobFailed, details(doc.Operation, dev.Version, doc.Version, dev.Slot, to, reason)})
	}

	inProgress := func(phase string) (bool, error) {
		return j.progress(ctx, ex.JobID, details(doc.Operation, dev.Version, doc.Version, dev.Slot, to, ""), phase)
	}
	if ok, err := inProgress(PhaseDownloading); !ok {
		return err
	}
	j.shadow(ctx, dev, &LastJob{ID: ex.JobID, Operation: doc.Operation, Result: JobInProgress, FromVersion: dev.Version, ToVersion: doc.Version})

	if err := os.MkdirAll(a.StateDir, 0o700); err != nil {
		return fail("state directory: " + err.Error())
	}
	bundle := filepath.Join(a.StateDir, bundleFile)
	dctx, cancel := context.WithTimeout(ctx, downloadTimeout)
	err = download(dctx, a.HTTP, doc.URL, bundle, doc.SHA256)
	cancel()
	if ctx.Err() != nil {
		return ctx.Err() // stopped: the job stays IN_PROGRESS and starts again
	}
	if err != nil {
		return fail(err.Error())
	}
	log.Printf("job %s: downloaded, SHA-256 matches; installing into slot %s", ex.JobID, to)

	if ok, err := inProgress(PhaseInstalling); !ok {
		os.Remove(bundle)
		return err
	}
	stale := ""
	if h, err := readHealth(a.HealthDir, to); err == nil && h != nil {
		stale = h.BootID
	}
	ictx, cancel := context.WithTimeout(ctx, installTimeout)
	err = a.System.Install(ictx, bundle)
	cancel()
	os.Remove(bundle)
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err != nil {
		return fail(err.Error())
	}

	p := &PendingJob{
		JobID: ex.JobID, Operation: OpInstall, FromVersion: dev.Version, ToVersion: doc.Version, FromSlot: dev.Slot, ToSlot: to,
		InstallBootID: dev.BootID, StaleHealthBootID: stale, InstalledAt: a.Now().UTC().Format(time.RFC3339),
	}
	if err := savePending(a.StateDir, p); err != nil {
		// Without job.json the result could not be reported after the
		// reboot; the installed slot is booted next all the same
		return fail("installed, but the job could not be saved for after the reboot: " + err.Error())
	}
	if ok, err := inProgress(PhaseRebooting); !ok && err != nil {
		log.Printf("job %s: %v; rebooting all the same", ex.JobID, err)
	}
	return j.reboot(ex.JobID)
}

// progress reports IN_PROGRESS with the phase. false, nil: the update
// was rejected, the job was cancelled or timed out meanwhile; dropped.
func (j *jobs) progress(ctx context.Context, id string, d map[string]string, phase string) (bool, error) {
	j.a.setPhase(phase)
	delete(d, "reason")
	d["phase"] = phase
	err := j.update(ctx, id, JobInProgress, d)
	var rej *Rejected
	if errors.As(err, &rej) {
		log.Printf("job %s: no longer ours (%v); dropped", id, err)
		j.a.setJob(nil)
		return false, nil
	}
	return err == nil, err
}

// rollback switches to the slot not booted if RAUC sees it as good, and
// reboots; finish reports the result after the reboot (#76).
func (j *jobs) rollback(ctx context.Context, dev Device, id string) error {
	a := j.a
	to := otherSlot(dev.Slot)
	if to == "" {
		return j.end(ctx, id, dev, outcome{JobFailed, details(OpRollback, dev.Version, "", "", "", "not booted from a RAUC slot (no rauc.slot=A or B on the kernel command line)")})
	}
	rctx, cancel := context.WithTimeout(ctx, raucTimeout)
	slots, err := a.System.Slots(rctx)
	cancel()
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err != nil {
		return j.end(ctx, id, dev, outcome{JobFailed, details(OpRollback, dev.Version, "", dev.Slot, to, err.Error())})
	}
	other, ok := slots[to]
	fail := func(reason string) error {
		return j.end(ctx, id, dev, outcome{JobFailed, details(OpRollback, dev.Version, other.Version, dev.Slot, to, reason)})
	}
	switch {
	case !ok:
		return fail(fmt.Sprintf("rauc status shows no slot %s", to))
	case other.BootStatus != "good":
		status := other.BootStatus
		if status == "" {
			status = "unknown"
		}
		return fail(fmt.Sprintf("slot %s is not good (boot status %s): nothing to roll back to; nothing changed, still running %s in slot %s",
			to, status, dev.Version, dev.Slot))
	}
	a.setJob(&JobStatus{ID: id, Operation: OpRollback, FromVersion: dev.Version, ToVersion: other.Version})
	log.Printf("job %s: rollback from slot %s (%s) to slot %s (%s)", id, dev.Slot, dev.Version, to, other.Version)
	d := func() map[string]string { return details(OpRollback, dev.Version, other.Version, dev.Slot, to, "") }
	if ok, err := j.progress(ctx, id, d(), PhaseSwitching); !ok {
		return err
	}
	j.shadow(ctx, dev, &LastJob{ID: id, Operation: OpRollback, Result: JobInProgress, FromVersion: dev.Version, ToVersion: other.Version})

	// Before the switch: job.json must be writable afterwards
	if err := os.MkdirAll(a.StateDir, 0o700); err != nil {
		return fail("state directory: " + err.Error())
	}
	stale := ""
	if h, err := readHealth(a.HealthDir, to); err == nil && h != nil {
		stale = h.BootID
	}
	mctx, cancel := context.WithTimeout(ctx, raucTimeout)
	err = a.System.MarkActiveOther(mctx)
	cancel()
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err != nil {
		return fail(err.Error())
	}
	p := &PendingJob{
		JobID: id, Operation: OpRollback, FromVersion: dev.Version, ToVersion: other.Version, FromSlot: dev.Slot, ToSlot: to,
		InstallBootID: dev.BootID, StaleHealthBootID: stale, InstalledAt: a.Now().UTC().Format(time.RFC3339),
	}
	if err := savePending(a.StateDir, p); err != nil {
		// Slot to is first in the boot order now: it boots at the next
		// reboot all the same, but its result could not be reported
		return fail(fmt.Sprintf("slot %s is active, but the job could not be saved for after the reboot: %v", to, err))
	}
	if ok, err := j.progress(ctx, id, d(), PhaseRebooting); !ok && err != nil {
		log.Printf("job %s: %v; rebooting all the same", id, err)
	}
	return j.reboot(id)
}

func (j *jobs) reboot(id string) error {
	if j.rebootAsked {
		return nil
	}
	j.a.setPhase(PhaseRebooting)
	log.Printf("job %s: rebooting into the other slot", id)
	if err := j.a.System.Reboot(); err != nil {
		return err // Run retries; the pending job asks again
	}
	j.rebootAsked = true
	return nil
}

// finish decides a pending job after the reboot. done: reported (or
// dropped), job.json removed.
func (j *jobs) finish(ctx context.Context, dev Device, p *PendingJob) (bool, error) {
	a := j.a
	op := p.Operation
	if op == "" {
		op = OpInstall
	}
	toVersion := p.ToVersion
	if op == OpRollback && dev.Slot == p.ToSlot {
		// The version the slot really runs: RAUC knows none for a slot
		// with the flashed image
		toVersion = dev.Version
	}
	a.setJob(&JobStatus{ID: p.JobID, Operation: op, FromVersion: p.FromVersion, ToVersion: toVersion})
	d := func(reason string) map[string]string {
		return details(op, p.FromVersion, toVersion, p.FromSlot, p.ToSlot, reason)
	}
	var out outcome
	switch {
	case dev.BootID == p.InstallBootID:
		// The agent restarted between rauc install and the reboot
		return false, j.reboot(p.JobID)

	case dev.Slot == p.ToSlot:
		if dev.Version != p.ToVersion && op == OpInstall {
			out = outcome{JobFailed, d(fmt.Sprintf("slot %s runs %s, not %s", dev.Slot, dev.Version, p.ToVersion))}
			break
		}
		h, err := readHealth(a.HealthDir, dev.Slot)
		if err != nil {
			return false, err
		}
		if h == nil || h.BootID != dev.BootID || h.State == "waiting" || h.State == "failed" {
			// failed: the health check falls back and reboots; the old
			// slot reports
			a.setPhase(PhaseHealthCheck)
			if a.waitSince.IsZero() {
				a.waitSince = a.Now()
			}
			if a.Now().Sub(a.waitSince) < healthTimeout {
				return false, nil
			}
			out = outcome{JobFailed, d(fmt.Sprintf("no result of the health check of slot %s in this boot after %s", dev.Slot, healthTimeout))}
			break
		}
		switch {
		case h.State == "passed" && op == OpRollback:
			out = outcome{JobSucceeded, d(fmt.Sprintf("rolled back to slot %s (%s), which passed the health check: %s", dev.Slot, dev.Version, h.Reason))}
		case h.State == "passed":
			out = outcome{JobSucceeded, d(fmt.Sprintf("slot %s passed the health check: %s", dev.Slot, h.Reason))}
		default:
			out = outcome{JobFailed, d(fmt.Sprintf("slot %s: health check %s: %s", dev.Slot, h.State, h.Reason))}
		}

	case dev.Slot == p.FromSlot:
		// Fell back. The new slot's health file tells why if it was
		// written after the install; otherwise the slot never got as far
		// as the health check (red-boot: boot counting fell back).
		reason := fmt.Sprintf("fell back to slot %s (%s): slot %s did not boot, boot counting gave up on it", dev.Slot, dev.Version, p.ToSlot)
		if h, err := readHealth(a.HealthDir, p.ToSlot); err == nil && h != nil && h.BootID != "" &&
			h.BootID != p.StaleHealthBootID && h.BootID != p.InstallBootID {
			reason = fmt.Sprintf("fell back to slot %s (%s): slot %s's health check %s: %s", dev.Slot, dev.Version, p.ToSlot, h.State, h.Reason)
		}
		out = outcome{JobFailed, d(reason)}

	default:
		out = outcome{JobFailed, d(fmt.Sprintf("booted slot %q is neither %s nor %s", dev.Slot, p.FromSlot, p.ToSlot))}
	}

	if err := j.end(ctx, p.JobID, dev, out); err != nil {
		return false, err
	}
	a.waitSince = time.Time{}
	if err := os.Remove(filepath.Join(a.StateDir, jobFile)); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return false, err
	}
	return true, nil
}

// end reports a job's result, then the shadow. A rejected update (the
// job was cancelled or timed out) is logged and the job dropped; a
// request that got no answer is an error, and the agent tries again.
func (j *jobs) end(ctx context.Context, id string, dev Device, out outcome) error {
	a := j.a
	log.Printf("job %s: %s: %s", id, out.Status, out.Details["reason"])
	err := j.update(ctx, id, out.Status, out.Details)
	var rej *Rejected
	if errors.As(err, &rej) {
		log.Printf("job %s: result not accepted (%v); dropped", id, err)
	} else if err != nil {
		return err
	}
	st := a.status.Job
	if st == nil || st.ID != id {
		st = &JobStatus{ID: id}
	}
	st.Operation = out.Details["operation"]
	st.Phase, st.Result, st.Reason = PhaseDone, out.Status, out.Details["reason"]
	a.setJob(st)
	j.shadow(ctx, dev, &LastJob{
		ID: id, Operation: out.Details["operation"], Result: out.Status, Reason: out.Details["reason"],
		FromVersion: out.Details["from_version"], ToVersion: out.Details["to_version"],
		Time: a.Now().UTC().Format(time.RFC3339),
	})
	return nil
}

func (j *jobs) update(ctx context.Context, id, status string, d map[string]string) error {
	payload, err := json.Marshal(map[string]any{"status": status, "statusDetails": d})
	if err != nil {
		return err
	}
	rctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	_, err = j.conn.Request(rctx, jobUpdateTopic(j.thing, id), payload)
	return err
}

// LastJob is the shadow's last_job: the device's last job and its result
type LastJob struct {
	ID          string `json:"id"`
	Operation   string `json:"operation,omitempty"`
	Result      string `json:"result"`
	Reason      string `json:"reason,omitempty"`
	FromVersion string `json:"from_version,omitempty"`
	ToVersion   string `json:"to_version,omitempty"`
	Time        string `json:"time,omitempty"`
}

// Reported is the shadow's reported state
type Reported struct {
	Version string   `json:"version"`
	Colour  string   `json:"colour"`
	Slot    string   `json:"slot"`
	LastJob *LastJob `json:"last_job,omitempty"`
}

// shadow updates the classic shadow's reported state: at every connect
// and every shadowEvery while connected (no last_job: the shadow keeps
// the one it has), and at a job's start and end. A failure is only
// logged: the job's result is in IoT Jobs.
func (j *jobs) shadow(ctx context.Context, dev Device, last *LastJob) {
	j.shadowAt = j.a.Now()
	payload, err := json.Marshal(map[string]any{"state": map[string]any{"reported": Reported{
		Version: dev.Version, Colour: dev.Colour, Slot: dev.Slot, LastJob: last,
	}}})
	if err != nil {
		return
	}
	rctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	if _, err := j.conn.Request(rctx, shadowUpdateTopic(j.thing), payload); err != nil {
		log.Printf("shadow update: %v", err)
	}
}
