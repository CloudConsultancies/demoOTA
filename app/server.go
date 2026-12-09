package main

// This file holds the HTTP side: the page (/) and the JSON (/status and
// /diag).

import (
	"encoding/json"
	"fmt"
	"html/template"
	"log"
	"net/http"
	"time"
)

// server holds what the handlers need. The image values and the slot do not
// change while the system runs, so they are read once at start; the uptime
// and the diagnostics are read for every request.
type server struct {
	image      ImageInfo
	slot       Slot
	uptimePath string
	diag       diagPaths
}

// routes returns the handler for all requests. Since Go 1.22 a pattern can
// name the HTTP method ("GET /status"); other methods get 405. "/{$}"
// matches only "/" itself, not every path below it.
func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", s.handlePage)
	mux.HandleFunc("GET /status", s.handleStatus)
	mux.HandleFunc("GET /diag", s.handleDiag)
	return mux
}

// status collects the current values. (s *server) makes it a method of
// server: called as s.status(), with s pointing at the server.
func (s *server) status() (Status, error) {
	uptime, err := readUptime(s.uptimePath)
	if err != nil {
		return Status{}, err
	}
	return Status{ImageInfo: s.image, Slot: s.slot, UptimeSeconds: uptime}, nil
}

// handleStatus answers /status with the values as JSON.
func (s *server) handleStatus(w http.ResponseWriter, r *http.Request) {
	st, err := s.status()
	if err != nil {
		log.Printf("status: %v", err)
		http.Error(w, "status not available", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(st)
}

// handleDiag answers /diag with the diagnostics as JSON. It always answers
// 200: what could not be read is in the "errors" field.
func (s *server) handleDiag(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ") // read by people, in a browser
	enc.Encode(readDiag(s.diag))
}

// pageData is what the page template gets: the status plus the values that
// are only for display.
type pageData struct {
	Status
	Background   string
	Uptime       string
	BootDisk     string
	BootCounters string
	SlotStatus   string
	HealthCheck  string
	Fleet        string
}

// handlePage answers / with the HTML page, background in the image colour.
func (s *server) handlePage(w http.ResponseWriter, r *http.Request) {
	st, err := s.status()
	if err != nil {
		log.Printf("page: %v", err)
		http.Error(w, "status not available", http.StatusInternalServerError)
		return
	}
	data := pageData{
		Status:     st,
		Background: colours[st.Colour],
		// time.Duration counts nanoseconds; its String gives e.g. "1h2m3s"
		Uptime: (time.Duration(st.UptimeSeconds) * time.Second).String(),
	}
	d := readDiag(s.diag)
	data.BootDisk, data.BootCounters, data.SlotStatus, data.HealthCheck = diagSummary(d)
	data.Fleet = agentSummary(d.Agent)
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	if err := page.Execute(w, data); err != nil {
		log.Printf("page: %v", err)
	}
}

// page is parsed once, when the program starts; template.Must stops the
// program if the template has a syntax error. html/template escapes every
// value it inserts, so no value can inject HTML. {{.Version}} is the field
// Version of the data given to Execute.
var page = template.Must(template.New("page").Parse(`<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<!-- Reload every 5 s: an update, reboot or rollback shows without a click -->
<meta http-equiv="refresh" content="5">
<title>demoOTA: {{.Colour}}</title>
<style>
  body { margin: 0; min-height: 100vh; display: flex; align-items: center;
         justify-content: center; background: {{.Background}}; color: #fff;
         font-family: system-ui, sans-serif; }
  main { text-align: center; }
  h1 { font-size: 5rem; margin: 0 0 1rem; text-transform: uppercase; }
  table { margin: 0 auto; font-size: 1.4rem; border-spacing: 1.5rem 0.4rem; }
  th { text-align: right; font-weight: normal; opacity: 0.8; }
  td { text-align: left; font-family: ui-monospace, monospace; }
  a { color: #fff; opacity: 0.8; }
</style>
</head>
<body>
<main>
<h1>{{.Colour}}</h1>
<table>
<tr><th>Version</th><td>{{.Version}}</td></tr>
<tr><th>Commit</th><td>{{.Commit}}</td></tr>
<tr><th>Active slot</th><td>{{.Bootname}} ({{.Name}})</td></tr>
<tr><th>Uptime</th><td>{{.Uptime}}</td></tr>
<tr><th>Boot disk</th><td>{{.BootDisk}}</td></tr>
<tr><th>Boot counters</th><td>{{.BootCounters}}</td></tr>
<tr><th>Slot status</th><td>{{.SlotStatus}}</td></tr>
<tr><th>Health check</th><td>{{.HealthCheck}}</td></tr>
<tr><th>Fleet</th><td>{{.Fleet}}</td></tr>
</table>
<p><a href="/diag">Diagnostics (JSON)</a></p>
</main>
</body>
</html>
`))

// diagSummary gives the page rows of the diagnostics, for example
// "sda (usb, 32.0 GB)", "order B A, A 3, B 3", "A good, B bad" and
// "waiting (60 s)"; "unknown" for what could not be read.
func diagSummary(d Diag) (bootDisk, counters, slotStatus, health string) {
	bootDisk, counters, slotStatus, health = "unknown", "unknown", "unknown", "unknown"
	for _, disk := range d.Disks {
		if disk.Boot {
			bootDisk = fmt.Sprintf("%s (%s, %.1f GB)", disk.Name, disk.Medium, float64(disk.SizeBytes)/1e9)
		}
	}
	if c := d.BootCounters; c != nil {
		counters = fmt.Sprintf("order %s, A %s, B %s", c["BOOT_ORDER"], c["BOOT_A_LEFT"], c["BOOT_B_LEFT"])
	}
	if st := d.SlotBootStatus; st != nil {
		slotStatus = fmt.Sprintf("A %s, B %s", st["A"], st["B"])
	}
	if d.HealthCheck != "" {
		health = d.HealthCheck
		// The booted slot's result of this boot, if there is one
		for _, h := range d.HealthChecks {
			if !h.ThisBoot || h.State != d.HealthCheck {
				continue
			}
			switch h.State {
			case "waiting":
				health = fmt.Sprintf("waiting (%d s)", h.WaitSeconds)
				if h.NewSlot {
					health = fmt.Sprintf("waiting (%d s; new slot: up to %d s for AWS IoT Core)", h.WaitSeconds, h.CloudSeconds)
				}
			case "failed":
				health = "failed: " + h.Reason
			}
		}
	}
	return bootDisk, counters, slotStatus, health
}
