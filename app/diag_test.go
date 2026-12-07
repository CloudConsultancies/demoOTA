package main

import (
	"encoding/binary"
	"encoding/json"
	"hash/crc32"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// testDiagPaths are the samples in testdata/: a Pi booted from a 32 GB USB
// drive (sda), slot A, with blue just installed into slot B, and an SD card
// in the slot (mmcblk0) with nothing mounted from it.
func testDiagPaths() diagPaths {
	return diagPaths{
		cmdline:    "testdata/cmdline",
		mountinfo:  "testdata/mountinfo",
		sysBlock:   "testdata/sys/block",
		ubootEnv:   "testdata/uboot.env",
		raucStatus: "testdata/central.raucs",
	}
}

func TestReadDiag(t *testing.T) {
	d := readDiag(testDiagPaths())
	if len(d.Errors) != 0 {
		t.Fatalf("errors: %v", d.Errors)
	}
	if d.RootPARTUUID != "4e1f0a3c-02" {
		t.Errorf("root PARTUUID %q", d.RootPARTUUID)
	}
	if d.BootDisk != "sda" || !d.DataFillsDisk {
		t.Errorf("boot disk %q, data fills disk %v", d.BootDisk, d.DataFillsDisk)
	}
	// loop0 is left out; the disks come in directory order
	if len(d.Disks) != 2 {
		t.Fatalf("got %d disks, want 2: %+v", len(d.Disks), d.Disks)
	}
	sd, usb := d.Disks[0], d.Disks[1]
	if sd.Name != "mmcblk0" || sd.Medium != "sd-card" || sd.Boot {
		t.Errorf("SD card: %+v", sd)
	}
	if usb.Name != "sda" || usb.Medium != "usb" || !usb.Boot || usb.SizeBytes != 62521344*512 {
		t.Errorf("USB drive: %+v", usb)
	}
	// Each mount once, although the sandbox mounts / and /boot again
	wantMounts := [][]string{{"/boot"}, {"/"}, {}, {"/data"}}
	for i, p := range usb.Partitions {
		if p.Number != i+1 || !reflect.DeepEqual(p.MountedAt, wantMounts[i]) {
			t.Errorf("partition %d: %+v", i+1, p)
		}
	}
	for _, p := range sd.Partitions {
		if len(p.MountedAt) != 0 {
			t.Errorf("%s mounted at %v, want nothing", p.Name, p.MountedAt)
		}
	}
	wantCounters := map[string]string{"BOOT_ORDER": "B A", "BOOT_A_LEFT": "3", "BOOT_B_LEFT": "3"}
	if !reflect.DeepEqual(d.BootCounters, wantCounters) {
		t.Errorf("boot counters %v", d.BootCounters)
	}
	if v := d.RaucStatus["slot.rootfs.1"]["bundle.version"]; v != "2026.12.05+685091d.blue" {
		t.Errorf("RAUC status: bundle.version %q", v)
	}
}

func TestDataFillsDisk(t *testing.T) {
	disk := func(dataSectors int64) Disk {
		return Disk{SizeBytes: 100000 * sectorSize, Partitions: []Partition{
			{Number: 4, StartSector: 50000, SizeBytes: dataSectors * sectorSize},
		}}
	}
	for _, tc := range []struct {
		dataSectors int64
		want        bool
	}{
		{50000, true},                    // to the last sector
		{50000 - dataEndSlack + 1, true}, // within the alignment
		{50000 - dataEndSlack, false},
		{1000, false}, // as flashed
	} {
		if got := dataFillsDisk(disk(tc.dataSectors)); got != tc.want {
			t.Errorf("data of %d sectors: got %v, want %v", tc.dataSectors, got, tc.want)
		}
	}
	if dataFillsDisk(Disk{SizeBytes: 1 << 30}) {
		t.Error("a disk without partition 4 counts as filled")
	}
}

// ubootEnv returns an environment file as `env export -c` writes it.
func ubootEnv(entries string, size int) []byte {
	data := make([]byte, size) // zero bytes: the padding
	copy(data[4:], entries)
	binary.LittleEndian.PutUint32(data, crc32.ChecksumIEEE(data[4:]))
	return data
}

func writeBytes(t *testing.T, data []byte) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestReadUbootEnv(t *testing.T) {
	path := writeBytes(t, ubootEnv("BOOT_ORDER=A B\x00BOOT_A_LEFT=2\x00BOOT_B_LEFT=0\x00\x00", 0x4000))
	env, err := readUbootEnv(path)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"BOOT_ORDER": "A B", "BOOT_A_LEFT": "2", "BOOT_B_LEFT": "0"}
	if !reflect.DeepEqual(env, want) {
		t.Errorf("got %v, want %v", env, want)
	}
}

func TestReadUbootEnvErrors(t *testing.T) {
	broken := ubootEnv("BOOT_ORDER=A B\x00\x00", 64)
	broken[10] = 'X' // the CRC no longer matches
	for name, data := range map[string][]byte{
		"bad CRC":   broken,
		"too short": {1, 2, 3},
		"no =":      ubootEnv("BOOT_ORDER\x00\x00", 64),
	} {
		if _, err := readUbootEnv(writeBytes(t, data)); err == nil {
			t.Errorf("%s: no error", name)
		}
	}
}

func TestReadIniErrors(t *testing.T) {
	if _, err := readIni(writeFile(t, "status=ok\n")); err == nil {
		t.Error("key outside a section: no error")
	}
}

func TestUnescapeMount(t *testing.T) {
	if got := unescapeMount(`/media/my\040disk`); got != "/media/my disk" {
		t.Errorf("got %q", got)
	}
}

// Missing files show as errors in /diag; the app goes on. A missing RAUC
// status file (fresh /data, RAUC not started yet) is not an error.
func TestReadDiagMissing(t *testing.T) {
	p := testDiagPaths()
	p.ubootEnv = "testdata/missing"
	p.raucStatus = "testdata/missing"
	d := readDiag(p)
	if len(d.Errors) != 1 || !strings.HasPrefix(d.Errors[0], "boot counters:") {
		t.Errorf("errors: %v", d.Errors)
	}
	if d.BootDisk != "sda" || d.RaucStatus != nil {
		t.Errorf("boot disk %q, RAUC status %v", d.BootDisk, d.RaucStatus)
	}

	p.sysBlock = "testdata/missing"
	if d := readDiag(p); d.BootDisk != "" || len(d.Errors) != 2 {
		t.Errorf("without sysfs: boot disk %q, errors %v", d.BootDisk, d.Errors)
	}
}

func TestDiagJSON(t *testing.T) {
	rec := get(t, testServer(), "GET", "/diag")
	if rec.Code != http.StatusOK {
		t.Fatalf("status code %d", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("Content-Type %q", ct)
	}
	var got map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{"cmdline", "root_partuuid", "boot_disk", "data_fills_disk", "disks", "boot_counters", "rauc_status", "errors"} {
		if _, ok := got[key]; !ok {
			t.Errorf("no %q in %v", key, got)
		}
	}
	// The device number is internal: lower case field, not in the JSON
	if strings.Contains(rec.Body.String(), `"dev"`) {
		t.Error("JSON contains the device number")
	}
}
