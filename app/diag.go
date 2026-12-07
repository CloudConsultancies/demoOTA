package main

// This file reads the read-only diagnostics of /diag (#49): where the
// system booted from and the state of the boot counters, so the boot can be
// checked over the network. The image has no login, so this is the only
// way to see it. Sources:
//
//   - /proc/cmdline: root=PARTUUID=... and rauc.slot=, from U-Boot
//   - /proc/self/mountinfo: which block device each mount comes from
//   - /sys/block: the disks (SD card slot: mmcblk*, USB: sd*), their
//     partitions and sizes
//   - /boot/uboot.env: the boot counters, as U-Boot and fw_setenv write them
//   - /data/central.raucs: RAUC's slot status, once it installed a bundle
//
// Nothing here writes, and nothing here is secret (the Wi-Fi config in
// /data is not read). Every part is read on its own: one that fails is
// listed in Errors, and the rest is still shown.

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// diagPaths are the files and directories the diagnostics read. Flags set
// them; on the device the defaults apply, in tests the samples in testdata/.
type diagPaths struct {
	cmdline    string
	mountinfo  string
	sysBlock   string
	ubootEnv   string
	raucStatus string
}

// Diag is everything /diag returns. omitempty leaves a field out of the
// JSON when it is empty (nil map, empty string).
type Diag struct {
	Cmdline       string                       `json:"cmdline"`
	RootPARTUUID  string                       `json:"root_partuuid,omitempty"`
	BootDisk      string                       `json:"boot_disk,omitempty"`
	DataFillsDisk bool                         `json:"data_fills_disk"`
	Disks         []Disk                       `json:"disks"`
	BootCounters  map[string]string            `json:"boot_counters,omitempty"`
	RaucStatus    map[string]map[string]string `json:"rauc_status,omitempty"`
	Errors        []string                     `json:"errors"`
}

// Disk is one disk the kernel sees: the boot disk and any other.
type Disk struct {
	Name       string      `json:"name"`   // sda, mmcblk0
	Medium     string      `json:"medium"` // usb or sd-card
	Boot       bool        `json:"boot"`   // holds the mounted /
	SizeBytes  int64       `json:"size_bytes"`
	Partitions []Partition `json:"partitions"`
}

// Partition is one partition of a disk, with where it is mounted.
type Partition struct {
	Name        string   `json:"name"` // sda1
	Number      int      `json:"number"`
	StartSector int64    `json:"start_sector"`
	SizeBytes   int64    `json:"size_bytes"`
	MountedAt   []string `json:"mounted_at"`
	dev         string   // major:minor; lower case, so not in the JSON
}

// sectorSize is the unit of the size and start files in sysfs: always 512
// bytes, whatever the disk's own sector size.
const sectorSize = 512

// dataPartition is the number of the data partition (wks: p4), and
// dataEndSlack the sectors it may end before the disk's end and still count
// as grown: 4 MiB, the alignment. demo-ota-disk-setup uses the same rule.
const (
	dataPartition = 4
	dataEndSlack  = 8192
)

// diskName matches the disks of a Pi 4: the SD card slot (mmcblk0) and
// USB drives (sda, sdb, ...). Loop, RAM and device-mapper devices are not
// disks to boot from. regexp.MustCompile stops the program at start if the
// pattern is wrong, like template.Must.
var diskName = regexp.MustCompile(`^(mmcblk[0-9]+|sd[a-z]+)$`)

// readDiag collects the diagnostics. It never fails as a whole.
func readDiag(p diagPaths) Diag {
	d := Diag{Errors: []string{}}
	// fail records an error; a function literal (a closure) that sees d
	fail := func(what string, err error) {
		d.Errors = append(d.Errors, fmt.Sprintf("%s: %v", what, err))
	}

	if data, err := os.ReadFile(p.cmdline); err != nil {
		fail("cmdline", err)
	} else {
		d.Cmdline = strings.TrimSpace(string(data))
		d.RootPARTUUID = rootPARTUUID(d.Cmdline)
	}

	mounts, err := readMounts(p.mountinfo)
	if err != nil {
		fail("mounts", err)
	}
	disks, err := readDisks(p.sysBlock, mounts)
	if err != nil {
		fail("disks", err)
	}
	d.Disks = disks
	for _, disk := range disks {
		if disk.Boot {
			d.BootDisk = disk.Name
			d.DataFillsDisk = dataFillsDisk(disk)
		}
	}
	if d.BootDisk == "" && err == nil {
		fail("disks", errors.New("no disk holds the mounted /"))
	}

	if d.BootCounters, err = readUbootEnv(p.ubootEnv); err != nil {
		fail("boot counters", err)
	}
	// RAUC writes the file at its first start ([system] boot-id); a fresh
	// /data may not have it yet: not an error
	if d.RaucStatus, err = readIni(p.raucStatus); err != nil && !errors.Is(err, fs.ErrNotExist) {
		fail("rauc status", err)
	}
	return d
}

// rootPARTUUID returns the value of the last root=PARTUUID= on the command
// line: the firmware puts its own root= first, U-Boot's comes later and is
// the one the kernel uses.
func rootPARTUUID(cmdline string) string {
	uuid := ""
	for _, arg := range strings.Fields(cmdline) {
		if v, found := strings.CutPrefix(arg, "root=PARTUUID="); found {
			uuid = v
		}
	}
	return uuid
}

// readMounts maps each block device (major:minor) to the paths it is
// mounted at. A mountinfo line looks like
//
//	36 25 8:2 / / ro,relatime shared:1 - ext4 /dev/root ro
//
// field 3 is the device, field 5 the mount point. systemd's sandbox of this
// service mounts some paths again (read-only); each path is listed once.
func readMounts(path string) (map[string][]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	mounts := make(map[string][]string)
	seen := make(map[string]bool)
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 5 {
			continue
		}
		dev, target := fields[2], unescapeMount(fields[4])
		if key := dev + " " + target; !seen[key] {
			seen[key] = true
			mounts[dev] = append(mounts[dev], target)
		}
	}
	for _, targets := range mounts {
		sort.Strings(targets)
	}
	return mounts, scanner.Err()
}

// unescapeMount undoes mountinfo's octal escapes (\040 is a space).
func unescapeMount(s string) string {
	if !strings.Contains(s, `\`) {
		return s
	}
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+3 < len(s) {
			if n, err := strconv.ParseUint(s[i+1:i+4], 8, 8); err == nil {
				b.WriteByte(byte(n))
				i += 3
				continue
			}
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

// readDisks lists the disks in sysBlock (/sys/block) with their partitions
// and marks the one whose partition is mounted at /. A partition is a
// subdirectory of its disk that has a file named "partition".
func readDisks(sysBlock string, mounts map[string][]string) ([]Disk, error) {
	entries, err := os.ReadDir(sysBlock)
	if err != nil {
		return nil, err
	}
	disks := []Disk{}
	for _, e := range entries {
		name := e.Name()
		if !diskName.MatchString(name) {
			continue
		}
		dir := filepath.Join(sysBlock, name)
		sectors, err := readInt(filepath.Join(dir, "size"))
		if err != nil {
			return disks, err
		}
		disk := Disk{
			Name:       name,
			Medium:     "usb",
			SizeBytes:  sectors * sectorSize,
			Partitions: []Partition{},
		}
		if strings.HasPrefix(name, "mmcblk") {
			disk.Medium = "sd-card"
		}

		subdirs, err := os.ReadDir(dir)
		if err != nil {
			return disks, err
		}
		for _, s := range subdirs {
			pdir := filepath.Join(dir, s.Name())
			number, err := readInt(filepath.Join(pdir, "partition"))
			if err != nil {
				continue // not a partition
			}
			part, err := readPartition(pdir, s.Name(), int(number))
			if err != nil {
				return disks, err
			}
			part.MountedAt = mounts[part.dev]
			if part.MountedAt == nil {
				part.MountedAt = []string{} // [] in the JSON, not null
			}
			for _, m := range part.MountedAt {
				if m == "/" {
					disk.Boot = true
				}
			}
			disk.Partitions = append(disk.Partitions, part)
		}
		// sort.Slice sorts with the "less" function given
		sort.Slice(disk.Partitions, func(i, j int) bool {
			return disk.Partitions[i].Number < disk.Partitions[j].Number
		})
		disks = append(disks, disk)
	}
	return disks, nil
}

// readPartition reads start, size and device number of a partition.
func readPartition(dir, name string, number int) (Partition, error) {
	start, err := readInt(filepath.Join(dir, "start"))
	if err != nil {
		return Partition{}, err
	}
	sectors, err := readInt(filepath.Join(dir, "size"))
	if err != nil {
		return Partition{}, err
	}
	dev, err := os.ReadFile(filepath.Join(dir, "dev"))
	if err != nil {
		return Partition{}, err
	}
	return Partition{
		Name:        name,
		Number:      number,
		StartSector: start,
		SizeBytes:   sectors * sectorSize,
		dev:         strings.TrimSpace(string(dev)),
	}, nil
}

// dataFillsDisk tells whether the data partition ends within dataEndSlack
// sectors of the disk's end: grown by demo-ota-disk-setup on first boot.
func dataFillsDisk(disk Disk) bool {
	for _, p := range disk.Partitions {
		if p.Number == dataPartition {
			end := p.StartSector + p.SizeBytes/sectorSize
			return disk.SizeBytes/sectorSize-end < dataEndSlack
		}
	}
	return false
}

// readInt reads a file that holds one integer, as sysfs files do.
func readInt(path string) (int64, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return 0, err
	}
	return strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
}

// readUbootEnv reads a U-Boot environment file: a CRC-32 of the rest
// (4 bytes, little-endian), then "name=value" entries, each ended by a
// zero byte, and an empty entry after the last one. The boot script writes
// it with `env export -c`, fw_setenv in the same format (fw_env.config:
// one copy, no redundant one).
func readUbootEnv(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if len(data) < 5 {
		return nil, fmt.Errorf("%s: too short (%d bytes)", path, len(data))
	}
	stored := binary.LittleEndian.Uint32(data[:4])
	if sum := crc32.ChecksumIEEE(data[4:]); sum != stored {
		return nil, fmt.Errorf("%s: CRC %08x, want %08x", path, sum, stored)
	}
	env := make(map[string]string)
	for _, entry := range bytes.Split(data[4:], []byte{0}) {
		if len(entry) == 0 {
			break // the end of the entries; the rest is padding
		}
		name, value, found := strings.Cut(string(entry), "=")
		if !found {
			return nil, fmt.Errorf("%s: entry without =: %q", path, entry)
		}
		env[name] = value
	}
	return env, nil
}

// readIni reads a key file as RAUC writes it: [section] lines, then
// key=value lines. Blank lines and lines starting with # are skipped.
func readIni(path string) (map[string]map[string]string, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	sections := make(map[string]map[string]string)
	var current map[string]string
	scanner := bufio.NewScanner(f)
	for lineNo := 1; scanner.Scan(); lineNo++ {
		line := strings.TrimSpace(scanner.Text())
		switch {
		case line == "" || strings.HasPrefix(line, "#"):
			continue
		case strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]"):
			current = make(map[string]string)
			sections[line[1:len(line)-1]] = current
		default:
			key, value, found := strings.Cut(line, "=")
			if !found || current == nil {
				return nil, fmt.Errorf("%s:%d: not key=value in a [section]: %q", path, lineNo, line)
			}
			current[key] = value
		}
	}
	return sections, scanner.Err()
}
