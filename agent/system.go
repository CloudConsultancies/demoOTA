package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"
)

// System is what a job does to the device: install a bundle with RAUC,
// switch slots, reboot. A fake in the tests.
type System interface {
	// Install runs rauc install: RAUC checks the bundle's signature
	// against its keyring, writes the slot not booted and makes it the
	// one U-Boot boots next.
	Install(ctx context.Context, bundle string) error
	// Slots is rauc status: each slot's boot status and the version of
	// the bundle installed into it, by bootname (A, B).
	Slots(ctx context.Context) (map[string]Slot, error)
	// MarkActiveOther runs rauc status mark-active other: the slot not
	// booted becomes the one U-Boot boots next (rollback, #76).
	MarkActiveOther(ctx context.Context) error
	// Reboot asks systemd to reboot; the agent is stopped on the way.
	Reboot() error
}

// raucSystem runs the rauc and systemctl commands. rauc install talks to
// the RAUC service over D-Bus, which does the writing.
type raucSystem struct{}

func (raucSystem) Install(ctx context.Context, bundle string) error {
	out, err := exec.CommandContext(ctx, "rauc", "install", bundle).CombinedOutput()
	if err != nil {
		return fmt.Errorf("rauc install: %v: %s", err, raucError(out))
	}
	return nil
}

// raucError picks the reason from the output of a failed rauc install.
// The client prints its progress, then "LastError: <why>" and, last,
// "Installing `<bundle>` failed", which says nothing about why (#88).
// Without a LastError line it falls back to the last line.
func raucError(out []byte) string {
	for _, line := range strings.Split(string(out), "\n") {
		if why, ok := strings.CutPrefix(strings.TrimSpace(line), "LastError:"); ok && strings.TrimSpace(why) != "" {
			return strings.TrimSpace(why)
		}
	}
	return lastLine(out)
}

// Slot is one RAUC slot as rauc status shows it
type Slot struct {
	// BootStatus is the bootloader's view: good (U-Boot: in BOOT_ORDER
	// with tries left) or bad
	BootStatus string
	// Version of the bundle RAUC installed into the slot; empty for a
	// slot that holds the flashed image
	Version string
}

func (raucSystem) Slots(ctx context.Context) (map[string]Slot, error) {
	out, err := exec.CommandContext(ctx, "rauc", "status", "--detailed", "--output-format=shell").Output()
	if err != nil {
		return nil, fmt.Errorf("rauc status: %v", err)
	}
	return parseRaucSlots(out), nil
}

// parseRaucSlots reads rauc status --detailed --output-format=shell:
// NAME='value' lines, the slots numbered 1, 2, ... in no fixed order
// (RAUC_SLOT_BOOTNAME_<n>, RAUC_SLOT_BOOT_STATUS_<n>,
// RAUC_SLOT_STATUS_BUNDLE_VERSION_<n>). Slots without a bootname (none in
// demoOTA) are left out.
func parseRaucSlots(out []byte) map[string]Slot {
	vars := map[string]string{}
	for _, line := range strings.Split(string(out), "\n") {
		k, v, ok := strings.Cut(strings.TrimSpace(line), "=")
		if ok {
			vars[k] = strings.Trim(v, "'")
		}
	}
	slots := map[string]Slot{}
	for k, name := range vars {
		n, ok := strings.CutPrefix(k, "RAUC_SLOT_BOOTNAME_")
		if !ok || name == "" {
			continue
		}
		slots[name] = Slot{BootStatus: vars["RAUC_SLOT_BOOT_STATUS_"+n], Version: vars["RAUC_SLOT_STATUS_BUNDLE_VERSION_"+n]}
	}
	return slots
}

func (raucSystem) MarkActiveOther(ctx context.Context) error {
	out, err := exec.CommandContext(ctx, "rauc", "status", "mark-active", "other").CombinedOutput()
	if err != nil {
		return fmt.Errorf("rauc status mark-active other: %v: %s", err, lastLine(out))
	}
	return nil
}

func (raucSystem) Reboot() error {
	out, err := exec.Command("systemctl", "reboot").CombinedOutput()
	if err != nil {
		return fmt.Errorf("systemctl reboot: %v: %s", err, lastLine(out))
	}
	return nil
}

// lastLine of a command's output: rauc's error message is its last line.
func lastLine(out []byte) string {
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	return strings.TrimSpace(lines[len(lines)-1])
}

// httpClient downloads bundles from S3 over HTTPS, trusting only the
// Amazon roots built into the agent (S3 chains to Amazon Root CA 1).
func httpClient(roots *x509.CertPool) *http.Client {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.TLSClientConfig = &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}
	t.Proxy = nil
	return &http.Client{Transport: t}
}

// download writes the body of rawURL to path and checks its SHA-256. A
// failed download leaves no file behind.
func download(ctx context.Context, client *http.Client, rawURL, path, wantSHA256 string) (err error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		// The URL is pre-signed: its query is a credential, not for logs
		var uerr *url.Error
		if errors.As(err, &uerr) {
			err = uerr.Err
		}
		return fmt.Errorf("download from %s: %w", redact(rawURL), err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return fmt.Errorf("download from %s: HTTP %d %s", redact(rawURL), resp.StatusCode, s3ErrorCode(body))
	}

	f, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			os.Remove(path)
		}
	}()
	h := sha256.New()
	n, err := io.Copy(io.MultiWriter(f, h), resp.Body)
	if err != nil {
		f.Close()
		return fmt.Errorf("download from %s after %d bytes: %w", redact(rawURL), n, err)
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if got := hex.EncodeToString(h.Sum(nil)); got != wantSHA256 {
		return fmt.Errorf("checksum: the bundle's SHA-256 is %s, the job expects %s", got, wantSHA256)
	}
	return nil
}

// redact drops the query of a pre-signed URL (signature, credential).
func redact(rawURL string) string {
	u, err := url.Parse(rawURL)
	if err != nil {
		return "the job's URL"
	}
	u.RawQuery, u.Fragment = "", ""
	return u.String()
}

// s3ErrorCode picks <Code> from an S3 error body (AccessDenied,
// NoSuchKey, ...; an expired pre-signed URL is AccessDenied).
func s3ErrorCode(body []byte) string {
	_, rest, ok := bytes.Cut(body, []byte("<Code>"))
	if !ok {
		return ""
	}
	code, _, _ := bytes.Cut(rest, []byte("</Code>"))
	return string(code)
}

// Timeouts of the steps of a job
const (
	downloadTimeout = 30 * time.Minute
	installTimeout  = 30 * time.Minute
	// rauc status and rauc status mark-active
	raucTimeout = time.Minute
	// After the reboot into the new slot: how long the agent waits for
	// demo-ota-health's result before it reports FAILED. The check itself
	// takes DEMO_OTA_HEALTH_WAIT_SECONDS (minutes at most).
	healthTimeout = 20 * time.Minute
)
