package main

// This file reads the values the app shows. They come from three places:
//
//   - /etc/demo-ota/image: colour, version and commit, written at build time
//     by the Yocto recipe (part of the read-only root file system, so it
//     belongs to the image, never to the device)
//   - /proc/cmdline: the RAUC slot the device booted from (rauc.slot=A|B,
//     passed to the kernel by U-Boot)
//   - /proc/uptime: seconds since the system booted

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
)

// ImageInfo holds the values the image was built with.
//
// In Go, a struct type groups named fields. The `json:"..."` parts are
// struct tags: encoding/json reads them to name the fields in JSON.
type ImageInfo struct {
	Colour  string `json:"colour"`
	Version string `json:"version"`
	Commit  string `json:"commit"`
}

// Slot is the RAUC slot the system booted from.
type Slot struct {
	Bootname string `json:"slot"`      // A or B, as U-Boot and system.conf call it
	Name     string `json:"slot_name"` // rootfs.0 or rootfs.1, as RAUC calls it
}

// Status is everything /status returns. Embedding ImageInfo and Slot (a
// field with a type but no name) puts their fields directly into Status,
// so the JSON is flat: {"colour": ..., "slot": ..., "uptime_seconds": ...}.
type Status struct {
	ImageInfo
	Slot
	UptimeSeconds int64 `json:"uptime_seconds"`
}

// colours maps every image colour to the page's background colour. A map
// literal: map[KeyType]ValueType{key: value, ...}.
var colours = map[string]string{
	"green": "#2e7d32",
	"blue":  "#1565c0",
	"red":   "#c62828",
}

// slotNames maps the bootname of a slot to its RAUC name (system.conf:
// [slot.rootfs.0] has bootname=A, [slot.rootfs.1] has bootname=B).
var slotNames = map[string]string{
	"A": "rootfs.0",
	"B": "rootfs.1",
}

// readImageInfo reads the image file, KEY=value lines as in /etc/os-release.
//
// Go functions can return several values; by convention the last one is an
// error, nil when all went well. The caller must check it.
func readImageInfo(path string) (ImageInfo, error) {
	values, err := readKeyValues(path)
	if err != nil {
		return ImageInfo{}, err
	}
	info := ImageInfo{
		Colour:  values["COLOUR"],
		Version: values["VERSION"],
		Commit:  values["COMMIT"],
	}
	// The image is broken if any of this is wrong: fail, so the service
	// does not start (and a later health check fails too).
	if _, ok := colours[info.Colour]; !ok {
		return ImageInfo{}, fmt.Errorf("%s: COLOUR is %q, not green, blue or red", path, info.Colour)
	}
	if info.Version == "" {
		return ImageInfo{}, fmt.Errorf("%s: VERSION is missing", path)
	}
	if info.Commit == "" {
		return ImageInfo{}, fmt.Errorf("%s: COMMIT is missing", path)
	}
	return info, nil
}

// readKeyValues reads KEY=value lines into a map. Blank lines and lines
// starting with # are skipped; a value may be in double quotes.
func readKeyValues(path string) (map[string]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	// defer runs f.Close() when this function returns, on every path.
	defer f.Close()

	values := make(map[string]string)
	scanner := bufio.NewScanner(f)
	for lineNo := 1; scanner.Scan(); lineNo++ {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		key, value, found := strings.Cut(line, "=")
		if !found {
			return nil, fmt.Errorf("%s:%d: not KEY=value: %q", path, lineNo, line)
		}
		// Remove one pair of surrounding double quotes, if there is one
		if len(value) >= 2 && strings.HasPrefix(value, `"`) && strings.HasSuffix(value, `"`) {
			value = value[1 : len(value)-1]
		}
		values[key] = value
	}
	// Scan returns false at the end of the file and on a read error; Err
	// tells the two apart (nil at the end of the file).
	return values, scanner.Err()
}

// readSlot finds rauc.slot=<bootname> in the kernel command line. Without
// it (a PC during development, for example) the slot is "unknown".
func readSlot(path string) (Slot, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return Slot{}, err
	}
	// strings.Fields splits at any run of white space
	for _, arg := range strings.Fields(string(data)) {
		if bootname, found := strings.CutPrefix(arg, "rauc.slot="); found {
			name, ok := slotNames[bootname]
			if !ok {
				return Slot{}, fmt.Errorf("%s: unknown slot %q", path, bootname)
			}
			return Slot{Bootname: bootname, Name: name}, nil
		}
	}
	return Slot{Bootname: "unknown", Name: "unknown"}, nil
}

// readUptime returns the whole seconds since boot: the first number in
// /proc/uptime ("3723.45 14000.12": uptime, then idle time).
func readUptime(path string) (int64, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, err
	}
	fields := strings.Fields(string(data))
	if len(fields) == 0 {
		return 0, errors.New(path + ": empty")
	}
	seconds, err := strconv.ParseFloat(fields[0], 64)
	if err != nil {
		return 0, fmt.Errorf("%s: %w", path, err) // %w wraps the error
	}
	return int64(seconds), nil
}
