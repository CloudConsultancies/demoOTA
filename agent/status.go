package main

import (
	"encoding/json"
	"os"
	"path/filepath"
)

// States of the agent, in status.json
const (
	StateStarting     = "starting"     // reading its configuration
	StateProvisioning = "provisioning" // talking to AWS IoT with the claim certificate
	StateRejected     = "rejected"     // AWS IoT refused (for example: serial number not on the allow-list); retrying
	StateFailed       = "failed"       // something else went wrong (no configuration, no network, ...); retrying
	StateProvisioned  = "provisioned"  // has its own identity; connects with it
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
	Updated   string `json:"updated"`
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
