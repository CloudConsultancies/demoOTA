package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// testServer returns a server with fixed values and the sample uptime.
func testServer() *server {
	return &server{
		image:      ImageInfo{Colour: "blue", Version: "2026.12.02+abc1234", Commit: "abc1234"},
		slot:       Slot{Bootname: "B", Name: "rootfs.1"},
		uptimePath: "testdata/uptime",
		diag:       testDiagPaths(),
	}
}

// get sends a request straight to the handler: httptest.NewRecorder
// records the response, no network needed.
func get(t *testing.T, s *server, method, path string) *httptest.ResponseRecorder {
	t.Helper()
	rec := httptest.NewRecorder()
	s.routes().ServeHTTP(rec, httptest.NewRequest(method, path, nil))
	return rec
}

func TestStatusJSON(t *testing.T) {
	rec := get(t, testServer(), "GET", "/status")
	if rec.Code != http.StatusOK {
		t.Fatalf("status code %d", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("Content-Type %q", ct)
	}
	// Decode into a map to check the JSON names, not only the values
	var got map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{
		"colour":         "blue",
		"version":        "2026.12.02+abc1234",
		"commit":         "abc1234",
		"slot":           "B",
		"slot_name":      "rootfs.1",
		"uptime_seconds": float64(3723), // JSON numbers decode as float64
	}
	if len(got) != len(want) {
		t.Errorf("got %d fields, want %d: %v", len(got), len(want), got)
	}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s: got %v, want %v", k, got[k], v)
		}
	}
}

func TestPage(t *testing.T) {
	rec := get(t, testServer(), "GET", "/")
	if rec.Code != http.StatusOK {
		t.Fatalf("status code %d", rec.Code)
	}
	body := rec.Body.String()
	for _, want := range []string{
		"background: #1565c0", // blue
		"<h1>blue</h1>",
		"2026.12.02&#43;abc1234", // html/template escapes the +
		"B (rootfs.1)",
		"1h2m3s", // 3723 s
		"sda (usb, 32.0 GB)",
		"order B A, A 3, B 3",
		"<td>A good, B good</td>",
		"<td>passed</td>", // slot A's result of this boot (testdata/health/A)
		"<td>demo-ota-100000001234abcd, connected; last job rollout-blue-1: SUCCEEDED</td>", // testdata/agent-status.json
		`href="/diag"`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("page does not contain %q", want)
		}
	}
}

func TestUptimeError(t *testing.T) {
	s := testServer()
	s.uptimePath = "testdata/missing"
	for _, path := range []string{"/", "/status"} {
		if rec := get(t, s, "GET", path); rec.Code != http.StatusInternalServerError {
			t.Errorf("%s: status code %d, want 500", path, rec.Code)
		}
	}
}

func TestRoutes(t *testing.T) {
	s := testServer()
	if rec := get(t, s, "GET", "/other"); rec.Code != http.StatusNotFound {
		t.Errorf("/other: status code %d, want 404", rec.Code)
	}
	if rec := get(t, s, "POST", "/status"); rec.Code != http.StatusMethodNotAllowed {
		t.Errorf("POST /status: status code %d, want 405", rec.Code)
	}
}

// The page shows "unknown" where the diagnostics could not be read, and
// still answers.
func TestPageWithoutDiag(t *testing.T) {
	s := testServer()
	s.diag = diagPaths{cmdline: "testdata/missing", mountinfo: "testdata/missing",
		sysBlock: "testdata/missing", ubootEnv: "testdata/missing", raucStatus: "testdata/missing",
		healthDir: "testdata/missing", bootID: "testdata/missing", agent: "testdata/missing"}
	rec := get(t, s, "GET", "/")
	if rec.Code != http.StatusOK {
		t.Fatalf("status code %d", rec.Code)
	}
	if n := strings.Count(rec.Body.String(), "<td>unknown</td>"); n != 5 {
		t.Errorf("%d rows unknown, want 5", n)
	}
}

// The health check row while the check waits and after it failed
func TestPageHealthCheck(t *testing.T) {
	for _, tc := range []struct{ result, want string }{
		{"state=waiting\nreason=checks the web app 60 s after its start\nwait_seconds=60\nnew_slot=no\ncloud_seconds=300\n", "<td>waiting (60 s)</td>"},
		{"state=waiting\nreason=checks the web app 60 s after its start; new slot: waits up to 300 s for AWS IoT Core\nwait_seconds=60\nnew_slot=yes\ncloud_seconds=300\n",
			"<td>waiting (60 s; new slot: up to 300 s for AWS IoT Core)</td>"},
		{"state=failed\nreason=cloud not reached: the agent did not connect to AWS IoT Core within 300 s\nnew_slot=yes\n",
			"<td>failed: cloud not reached: the agent did not connect to AWS IoT Core within 300 s</td>"},
		{"state=failed\nreason=the web app does not answer /status\n", "<td>failed: the web app does not answer /status</td>"},
	} {
		s := testServer()
		s.diag.healthDir = t.TempDir()
		result := "[health-check]\nboot_id=8c2b6f1e-3d4a-4e5b-9c6d-7e8f9a0b1c2d\n" + tc.result
		if err := os.WriteFile(filepath.Join(s.diag.healthDir, "A"), []byte(result), 0o644); err != nil {
			t.Fatal(err)
		}
		if body := get(t, s, "GET", "/").Body.String(); !strings.Contains(body, tc.want) {
			t.Errorf("page does not contain %q", tc.want)
		}
	}
}
