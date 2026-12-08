package main

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

// Device is what the running system says about itself: the image it runs
// and the slot and boot it runs in. Read again on every connect and job.
type Device struct {
	Version string // VERSION in /etc/demo-ota/image: <date>+<sha>.<variant>, e.g. 2026.12.08+abc1234.blue
	Colour  string // COLOUR in /etc/demo-ota/image
	Slot    string // rauc.slot= on the kernel command line: A or B ("" outside a RAUC slot)
	BootID  string // /proc/sys/kernel/random/boot_id: a new value on every boot
}

// readDevice reads the image file (KEY=value lines, written at build
// time by the demo-ota-app recipe), the kernel command line and the boot
// ID.
func readDevice(imagePath, cmdlinePath, bootIDPath string) (Device, error) {
	kv, err := readKeyValues(imagePath)
	if err != nil {
		return Device{}, fmt.Errorf("image file: %w", err)
	}
	d := Device{Version: kv["VERSION"], Colour: kv["COLOUR"]}
	if d.Version == "" {
		return Device{}, fmt.Errorf("%s has no VERSION", imagePath)
	}
	cmdline, err := os.ReadFile(cmdlinePath)
	if err != nil {
		return Device{}, err
	}
	for _, arg := range strings.Fields(string(cmdline)) {
		if v, ok := strings.CutPrefix(arg, "rauc.slot="); ok && (v == "A" || v == "B") {
			d.Slot = v
		}
	}
	id, err := os.ReadFile(bootIDPath)
	if err != nil {
		return Device{}, err
	}
	d.BootID = strings.TrimSpace(string(id))
	return d, nil
}

// otherSlot is the slot rauc install writes to: the one not booted.
func otherSlot(slot string) string {
	switch slot {
	case "A":
		return "B"
	case "B":
		return "A"
	}
	return ""
}

// Health is the result file of demo-ota-health for one slot,
// /data/demo-ota-health/<slot>: state waiting, passed or failed, written
// in the boot BootID.
type Health struct {
	State  string
	Reason string
	BootID string
}

// readHealth returns nil, nil if the slot has no result file yet.
func readHealth(dir, slot string) (*Health, error) {
	kv, err := readKeyValues(filepath.Join(dir, slot))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &Health{State: kv["state"], Reason: kv["reason"], BootID: kv["boot_id"]}, nil
}

// readKeyValues reads KEY=value lines; blank lines, # comments and
// [section] headers are skipped. Values may be quoted as in os-release.
func readKeyValues(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	kv := map[string]string{}
	sc := bufio.NewScanner(bytes.NewReader(data))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, "[") {
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		kv[strings.TrimSpace(key)] = strings.Trim(strings.TrimSpace(value), `"'`)
	}
	return kv, sc.Err()
}
