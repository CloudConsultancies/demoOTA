package main

import (
	"bufio"
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// Files in the fleet directory of the data partition (/data/fleet). CI
// writes the first three into the SD card image (scripts/sdcard-data.sh);
// the agent writes the others when the device provisions. See
// docs/provisioning.md.
const (
	claimCertFile = "claim.crt"  // claim certificate, the same on every card
	claimKeyFile  = "claim.key"  // its private key (0600)
	confFile      = "fleet.conf" // ENDPOINT and TEMPLATE
	deviceKeyFile = "device.key" // the device's own key (0600), made here
	deviceCrtFile = "device.crt" // its certificate, signed by AWS IoT
	thingFile     = "thing"      // the thing name AWS IoT registered
)

// thingPrefix: things are named demo-ota-<serial number> (infra/fleet).
// The MQTT client ID is the thing name, also while provisioning: the
// claim policy allows client IDs with this prefix only.
const thingPrefix = "demo-ota-"

// FleetConf is fleet.conf: what CI knows about the fleet backend.
type FleetConf struct {
	Endpoint string // AWS IoT data endpoint (ATS)
	Template string // fleet provisioning template
}

var (
	endpointRe = regexp.MustCompile(`^[a-z0-9]+-ats\.iot\.[a-z0-9-]+\.amazonaws\.com$`)
	templateRe = regexp.MustCompile(`^[A-Za-z0-9_-]{1,36}$`)
	serialRe   = regexp.MustCompile(`^[0-9a-f]{16}$`)
)

// readConf reads KEY=value lines; blank lines and # comments are skipped.
func readConf(dir string) (FleetConf, error) {
	path := filepath.Join(dir, confFile)
	data, err := os.ReadFile(path)
	if err != nil {
		return FleetConf{}, fmt.Errorf("no fleet configuration: %w (the SD card image was not written by CI, docs/provisioning.md)", err)
	}
	var c FleetConf
	sc := bufio.NewScanner(bytes.NewReader(data))
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			return FleetConf{}, fmt.Errorf("%s line %d: not KEY=value", path, n)
		}
		switch strings.TrimSpace(key) {
		case "ENDPOINT":
			c.Endpoint = strings.TrimSpace(value)
		case "TEMPLATE":
			c.Template = strings.TrimSpace(value)
		default:
			return FleetConf{}, fmt.Errorf("%s line %d: unknown key %q", path, n, key)
		}
	}
	if !endpointRe.MatchString(c.Endpoint) {
		return FleetConf{}, fmt.Errorf("%s: ENDPOINT %q is not an AWS IoT data endpoint (ATS)", path, c.Endpoint)
	}
	if !templateRe.MatchString(c.Template) {
		return FleetConf{}, fmt.Errorf("%s: TEMPLATE %q is not a provisioning template name", path, c.Template)
	}
	return c, nil
}

// readSerial reads the Pi's serial number from the device tree: 16 hex
// digits, NUL-terminated. Lowercased, as the allow-list has it.
func readSerial(path string) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("serial number: %w", err)
	}
	serial := strings.ToLower(strings.TrimSpace(strings.TrimRight(string(data), "\x00")))
	if !serialRe.MatchString(serial) {
		return "", fmt.Errorf("serial number in %s is %q, not 16 hex digits", path, serial)
	}
	return serial, nil
}
