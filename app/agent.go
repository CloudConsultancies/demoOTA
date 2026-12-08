package main

// The device agent's state for /diag and the page (#72). The agent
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
	// starting, provisioning, rejected, failed or provisioned
	State     string `json:"state"`
	Serial    string `json:"serial,omitempty"` // the Pi's serial number
	Thing     string `json:"thing,omitempty"`  // thing name, once provisioned
	Endpoint  string `json:"endpoint,omitempty"`
	Connected bool   `json:"connected"`
	LastError string `json:"last_error,omitempty"`
	Attempts  int    `json:"attempts"`
	NextRetry string `json:"next_retry,omitempty"`
	Updated   string `json:"updated"`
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
// "demo-ota-100000001234abcd, connected" or "rejected: ...".
func agentSummary(s *AgentStatus) string {
	switch {
	case s == nil:
		return "unknown"
	case s.State == "provisioned" && s.Connected:
		return s.Thing + ", connected"
	case s.State == "provisioned":
		return s.Thing + ", not connected"
	case s.LastError != "":
		return s.State + ": " + s.LastError
	default:
		return s.State
	}
}
