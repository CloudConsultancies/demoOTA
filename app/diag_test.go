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
// in the slot (mmcblk0) with nothing mounted from it. Slot A passed its
// health check in this boot; slot B failed one in an earlier boot (a red
// image, before blue was installed).
func testDiagPaths() diagPaths {
	return diagPaths{
		cmdline:    "testdata/cmdline",
		mountinfo:  "testdata/mountinfo",
		sysBlock:   "testdata/sys/block",
		ubootEnv:   "testdata/uboot.env",
		raucStatus: "testdata/central.raucs",
		healthDir:  "testdata/health",
		bootID:     "testdata/boot_id",
		agent:      "testdata/agent-status.json",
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
	if want := map[string]string{"A": "good", "B": "good"}; !reflect.DeepEqual(d.SlotBootStatus, want) {
		t.Errorf("slot boot status %v", d.SlotBootStatus)
	}
	if d.HealthCheck != "passed" {
		t.Errorf("health check %q", d.HealthCheck)
	}
	yes, no := true, false
	wantChecks := map[string]HealthCheck{
		"A": {State: "passed", Reason: "the web app answers /status and was not restarted; slot marked good",
			Time: "2026-12-07T09:21:01Z", TimeSynced: &yes, WaitSeconds: 60, ThisBoot: true},
		// Written before the clock was set: the image's date (#92)
		"B": {State: "failed", Reason: "cloud not reached: the agent did not connect to AWS IoT Core within 300 s; slot marked bad, rebooting into slot A",
			Time: "2025-06-26T08:44:17Z", TimeSynced: &no, WaitSeconds: 60, NewSlot: true, CloudSeconds: 300, ThisBoot: false},
	}
	if !reflect.DeepEqual(d.HealthChecks, wantChecks) {
		t.Errorf("health checks %+v", d.HealthChecks)
	}
}

// A result written before #92 has no time_synced: unknown, left out of
// the JSON; "no" is shown as false
func TestHealthCheckTimeSynced(t *testing.T) {
	dir := t.TempDir()
	os.WriteFile(filepath.Join(dir, "A"), []byte("[health-check]\nstate=passed\ntime=2026-12-07T09:21:01Z\n"), 0o644)
	os.WriteFile(filepath.Join(dir, "B"), []byte("[health-check]\nstate=waiting\ntime=2025-06-26T08:44:17Z\ntime_synced=no\n"), 0o644)
	checks, err := readHealthChecks(dir, "testdata/boot_id")
	if err != nil {
		t.Fatal(err)
	}
	a, _ := json.Marshal(checks["A"])
	b, _ := json.Marshal(checks["B"])
	if strings.Contains(string(a), "time_synced") || !strings.Contains(string(b), `"time_synced":false`) {
		t.Errorf("JSON: A %s, B %s", a, b)
	}
}

// RAUC's rule for U-Boot: good if in BOOT_ORDER with tries left (hex)
func TestSlotBootStatus(t *testing.T) {
	for _, tc := range []struct {
		counters map[string]string
		want     map[string]string
	}{
		// After mark-good of A
		{map[string]string{"BOOT_ORDER": "A B", "BOOT_A_LEFT": "3", "BOOT_B_LEFT": "3"},
			map[string]string{"A": "good", "B": "good"}},
		// After mark-bad of B: out of the order, no tries left
		{map[string]string{"BOOT_ORDER": "A", "BOOT_A_LEFT": "2", "BOOT_B_LEFT": "0"},
			map[string]string{"A": "good", "B": "bad"}},
		// Out of the order with tries left: bad; tries in hex
		{map[string]string{"BOOT_ORDER": "B", "BOOT_A_LEFT": "3", "BOOT_B_LEFT": "a"},
			map[string]string{"A": "bad", "B": "good"}},
		// Tries used up in the order: bad; no counter: unknown
		{map[string]string{"BOOT_ORDER": "B A", "BOOT_B_LEFT": "0"},
			map[string]string{"A": "unknown", "B": "bad"}},
	} {
		if got := slotBootStatus(tc.counters); !reflect.DeepEqual(got, tc.want) {
			t.Errorf("%v: got %v, want %v", tc.counters, got, tc.want)
		}
	}
}

// No result yet in this boot: "not started"; none at all: no error
func TestHealthCheckNotStarted(t *testing.T) {
	p := testDiagPaths()
	p.bootID = writeFile(t, "ffffffff-0000-4000-8000-000000000000\n")
	d := readDiag(p)
	if d.HealthCheck != "not started" || d.HealthChecks["A"].ThisBoot || len(d.Errors) != 0 {
		t.Errorf("health check %q, checks %+v, errors %v", d.HealthCheck, d.HealthChecks, d.Errors)
	}
	p.healthDir = "testdata/missing"
	d = readDiag(p)
	if d.HealthCheck != "not started" || d.HealthChecks != nil || len(d.Errors) != 0 {
		t.Errorf("without results: health check %q, checks %+v, errors %v", d.HealthCheck, d.HealthChecks, d.Errors)
	}
	// No RAUC slot (a PC): no health check
	p.cmdline = writeFile(t, "root=/dev/sda2\n")
	if d := readDiag(p); d.HealthCheck != "" {
		t.Errorf("without a slot: health check %q", d.HealthCheck)
	}
}

func TestReadHealthChecksErrors(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "B"), []byte("[health-check]\nstate=fine\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := readHealthChecks(dir, "testdata/boot_id"); err == nil {
		t.Error("unknown state: no error")
	}
	if _, err := readHealthChecks("testdata/health", "testdata/missing"); err == nil {
		t.Error("no boot ID: no error")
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

func TestAgentStatus(t *testing.T) {
	d := readDiag(testDiagPaths())
	if a := d.Agent; a == nil || a.State != "provisioned" || a.Thing != "demo-ota-100000001234abcd" ||
		a.Serial != "100000001234abcd" || !a.Connected {
		t.Fatalf("agent: %+v", a)
	}
	if j := d.Agent.Job; j == nil || j.ID != "rollout-blue-1" || j.Result != "SUCCEEDED" || j.ToVersion != "2026.12.02+abc1234.blue" {
		t.Errorf("agent job: %+v", j)
	}

	p := testDiagPaths()
	p.agent = "testdata/missing"
	d = readDiag(p)
	if d.Agent != nil || len(d.Errors) != 1 || !strings.Contains(d.Errors[0], "is demo-ota-agent running?") {
		t.Errorf("without a status file: agent %+v, errors %v", d.Agent, d.Errors)
	}

	for _, c := range []struct {
		s    *AgentStatus
		want string
	}{
		{nil, "unknown"},
		{&AgentStatus{State: "provisioned", Thing: "demo-ota-1", Connected: true}, "demo-ota-1, connected"},
		{&AgentStatus{State: "provisioned", Thing: "demo-ota-1", LastError: "no route"}, "demo-ota-1, not connected"},
		{&AgentStatus{State: "rejected", LastError: "403 AccessDenied"}, "rejected: 403 AccessDenied"},
		{&AgentStatus{State: "provisioning"}, "provisioning"},
		{&AgentStatus{State: "waiting-for-time", WaitedSeconds: 15}, "waiting for the clock (NTP sync), 15 s"},
		{&AgentStatus{State: "provisioned", Thing: "demo-ota-1", Connected: true, Job: &AgentJob{ID: "j1", Phase: "downloading"}},
			"demo-ota-1, connected; job j1: downloading"},
		{&AgentStatus{State: "provisioned", Thing: "demo-ota-1", Connected: true, Job: &AgentJob{ID: "j1", Phase: "done", Result: "FAILED"}},
			"demo-ota-1, connected; last job j1: FAILED"},
	} {
		if got := agentSummary(c.s); got != c.want {
			t.Errorf("agentSummary(%+v) = %q, want %q", c.s, got, c.want)
		}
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
	for _, key := range []string{"cmdline", "root_partuuid", "boot_disk", "data_fills_disk", "disks", "boot_counters", "rauc_status",
		"slot_boot_status", "health_check", "health_checks", "agent", "errors"} {
		if _, ok := got[key]; !ok {
			t.Errorf("no %q in %v", key, got)
		}
	}
	// The device number is internal: lower case field, not in the JSON
	if strings.Contains(rec.Body.String(), `"dev"`) {
		t.Error("JSON contains the device number")
	}
}
