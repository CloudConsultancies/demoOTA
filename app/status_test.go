package main

// Tests live in files ending in _test.go; `go test` runs every function
// named TestXxx(t *testing.T). t.Errorf reports a failure and goes on,
// t.Fatalf stops the test.

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// writeFile writes content to a new file in a temporary directory that the
// test framework removes afterwards, and returns its path.
func writeFile(t *testing.T, content string) string {
	t.Helper() // failures point at the caller's line, not at this one
	path := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestReadImageInfo(t *testing.T) {
	info, err := readImageInfo("testdata/image")
	if err != nil {
		t.Fatal(err)
	}
	want := ImageInfo{
		Colour:  "green",
		Version: "2026.12.02+abc1234",
		Commit:  "abc1234def5678abc1234def5678abc1234def56",
	}
	// Structs of comparable fields can be compared with ==
	if info != want {
		t.Errorf("got %+v, want %+v", info, want)
	}
}

func TestReadImageInfoQuotesAndComments(t *testing.T) {
	path := writeFile(t, "# written by the recipe\n\nCOLOUR=\"blue\"\nVERSION=\"1.0\"\nCOMMIT=unknown\n")
	info, err := readImageInfo(path)
	if err != nil {
		t.Fatal(err)
	}
	if info.Colour != "blue" || info.Version != "1.0" || info.Commit != "unknown" {
		t.Errorf("got %+v", info)
	}
}

// A table-driven test: one test function, a list of cases, each run as a
// named subtest (go test -run 'TestReadImageInfoErrors/no_colour').
func TestReadImageInfoErrors(t *testing.T) {
	tests := []struct {
		name    string
		content string
		wantErr string
	}{
		{"no colour", "VERSION=1\nCOMMIT=x\n", `COLOUR is ""`},
		{"unknown colour", "COLOUR=pink\nVERSION=1\nCOMMIT=x\n", `COLOUR is "pink"`},
		{"no version", "COLOUR=red\nCOMMIT=x\n", "VERSION is missing"},
		{"no commit", "COLOUR=red\nVERSION=1\n", "COMMIT is missing"},
		{"not key=value", "COLOUR red\n", "not KEY=value"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			_, err := readImageInfo(writeFile(t, tt.content))
			if err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Errorf("got error %v, want one containing %q", err, tt.wantErr)
			}
		})
	}
}

func TestReadImageInfoMissingFile(t *testing.T) {
	if _, err := readImageInfo(filepath.Join(t.TempDir(), "none")); err == nil {
		t.Error("no error for a missing file")
	}
}

func TestReadSlot(t *testing.T) {
	tests := []struct {
		name    string
		cmdline string
		want    Slot
	}{
		{"slot A", "console=ttyS0 rauc.slot=A rootwait\n", Slot{"A", "rootfs.0"}},
		{"slot B", "rauc.slot=B", Slot{"B", "rootfs.1"}},
		{"no slot", "console=tty0 root=/dev/sda1\n", Slot{"unknown", "unknown"}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, err := readSlot(writeFile(t, tt.cmdline))
			if err != nil {
				t.Fatal(err)
			}
			if got != tt.want {
				t.Errorf("got %+v, want %+v", got, tt.want)
			}
		})
	}
}

func TestReadSlotUnknownBootname(t *testing.T) {
	if _, err := readSlot(writeFile(t, "rauc.slot=C\n")); err == nil {
		t.Error("no error for slot C")
	}
}

func TestReadUptime(t *testing.T) {
	got, err := readUptime("testdata/uptime")
	if err != nil {
		t.Fatal(err)
	}
	if got != 3723 {
		t.Errorf("got %d, want 3723", got)
	}
	for _, bad := range []string{"", "abc 1.0\n"} {
		if _, err := readUptime(writeFile(t, bad)); err == nil {
			t.Errorf("no error for %q", bad)
		}
	}
}
