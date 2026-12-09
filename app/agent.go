package main

// The device agent's state for /diag and the page (#72), with its current
// or last update job (#74). The agent
// (agent/ of this repository, a separate program) writes it to
// /run/demo-ota-agent/status.json; the app only reads it. It holds no
// secret: no key, no certificate.

import (
	"encoding/json"
	"fmt"
	"os"
)

// AgentStatus is the agent's status file. The fields are those of Status
// in agent/status.go; a field the app does not know is ignored.
type AgentStatus struct {
	// starting, waiting-for-time, provisioning, rejected, failed or
	// provisioned
	State     string `json:"state"`
	Serial    string `json:"serial,omitempty"` // the Pi's serial number
	Thing     string `json:"thing,omitempty"`  // thing name, once provisioned
	Endpoint  string `json:"endpoint,omitempty"`
	Connected bool   `json:"connected"`
	LastError string `json:"last_error,omitempty"`
	Attempts  int    `json:"attempts"`
	NextRetry string `json:"next_retry,omitempty"`
	// waiting-for-time (#92): how long so far
	WaitedSeconds int `json:"waited_seconds,omitempty"`
	// The job being carried out, or the last one since the agent started
	Job     *AgentJob `json:"job,omitempty"`
	Updated string    `json:"updated"`
}

// AgentJob is the agent's current or last IoT job (JobStatus in
// agent/status.go; docs/fleet-jobs.md).
type AgentJob struct {
	ID          string `json:"id"`
	Operation   string `json:"operation,omitempty"`
	FromVersion string `json:"from_version,omitempty"`
	ToVersion   string `json:"to_version,omitempty"`
	// downloading, installing, rebooting, waiting for the health check, done
	Phase  string `json:"phase,omitempty"`
	Result string `json:"result,omitempty"` // SUCCEEDED or FAILED once done
	Reason string `json:"reason,omitempty"`
}

// readAgentStatus reads the status file. The file is missing while the
// agent is not running (the directory under /run goes with the service).
func readAgentStatus(path string) (*AgentStatus, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("%w (is demo-ota-agent running?)", err)
	}
	var s AgentStatus
	if err := json.Unmarshal(data, &s); err != nil {
		return nil, err
	}
	return &s, nil
}

// agentSummary is the page row of the agent, for example
// "demo-ota-100000001234abcd, connected", "waiting for the clock (NTP
// sync), 15 s" or "rejected: ...", followed by
// its job: "; job rollout-blue-1: downloading" or "; last job
// rollout-blue-1: SUCCEEDED".
func agentSummary(s *AgentStatus) string {
	var row string
	switch {
	case s == nil:
		return "unknown"
	case s.State == "provisioned" && s.Connected:
		row = s.Thing + ", connected"
	case s.State == "provisioned":
		row = s.Thing + ", not connected"
	case s.State == "waiting-for-time":
		row = fmt.Sprintf("waiting for the clock (NTP sync), %d s", s.WaitedSeconds)
	case s.LastError != "":
		row = s.State + ": " + s.LastError
	default:
		row = s.State
	}
	switch j := s.Job; {
	case j == nil:
	case j.Result != "":
		row += "; last job " + j.ID + ": " + j.Result
	case j.Phase != "":
		row += "; job " + j.ID + ": " + j.Phase
	}
	return row
}
