package main

import (
	"encoding/json"
	"os"
	"path/filepath"
)

// States of the agent, in status.json
const (
	StateStarting = "starting" // reading its configuration
	// waiting until systemd-timesyncd has set the clock (#92); no attempt yet
	StateWaitingForTime = "waiting-for-time"
	StateProvisioning   = "provisioning" // talking to AWS IoT with the claim certificate
	StateRejected       = "rejected"     // AWS IoT refused (for example: serial number not on the allow-list); retrying
	StateFailed         = "failed"       // something else went wrong (no configuration, no network, ...); retrying
	StateProvisioned    = "provisioned"  // has its own identity; connects with it
)

// Status is what the agent reports in its status file
// (/run/demo-ota-agent/status.json), shown by the web app's /diag. It
// holds no secret.
type Status struct {
	State     string `json:"state"`
	Serial    string `json:"serial,omitempty"`
	Thing     string `json:"thing,omitempty"`
	Endpoint  string `json:"endpoint,omitempty"`
	Connected bool   `json:"connected"`
	// The last failure; kept while the agent retries
	LastError string `json:"last_error,omitempty"`
	// Failed attempts in a row, and when the next one starts (UTC)
	Attempts  int    `json:"attempts"`
	NextRetry string `json:"next_retry,omitempty"`
	// While waiting for the clock: how long so far, counted in sleeps
	WaitedSeconds int `json:"waited_seconds,omitempty"`
	// The job being carried out, or the last one since the agent started
	// (#74); none before the first job
	Job     *JobStatus `json:"job,omitempty"`
	Updated string     `json:"updated"`
}

// JobStatus is the current or last IoT job in the status file
type JobStatus struct {
	ID          string `json:"id"`
	Operation   string `json:"operation,omitempty"` // install or rollback
	FromVersion string `json:"from_version,omitempty"`
	ToVersion   string `json:"to_version,omitempty"`
	// downloading, installing, rebooting, waiting for the health check, done
	Phase string `json:"phase,omitempty"`
	// SUCCEEDED or FAILED once done, with the reason
	Result string `json:"result,omitempty"`
	Reason string `json:"reason,omitempty"`
}

// writeStatus replaces the status file. The web app runs as another
// user: the file is readable by everyone.
func writeStatus(path string, s Status) error {
	if path == "" {
		return nil
	}
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return writeFileAtomic(path, append(data, '\n'), 0o644)
}
