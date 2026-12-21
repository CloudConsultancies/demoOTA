#!/usr/bin/env python3
"""Report of a released image's re-scan for vulnerabilities (#119).

    scripts/sbom-rescan-report.py --release R --variant V --grype G.json
        --kev KEV.json --kernel-status STATUS.inc [--osv OSV.json]
        --json OUT.json --markdown OUT.md

Inputs, all from the same run of make sbom-rescan (scripts/sbom-rescan.sh):

- --grype: Grype's JSON for the image's recipes (scripts/sbom-merge.py), the
  C/C++ components of Yocto, matched by CPE
- --osv: OSV-Scanner's JSON for the Go modules of the agent and the web app
  (their go.mod at the release tag): the SBOM has no module versions
- --kev: CISA's Known Exploited Vulnerabilities catalogue, current
- --kernel-status: the release's linux-raspberrypi-cve-status.inc, the
  kernel CVEs our kernel version has the fix for (vulns.git, #56)

The report is the current state of the release, with no comparison to its
build-time report or an earlier scan (decision on #119). Each finding is one
CVE in one component (a GHSA or GO id when no CVE is known), in a group:

- kernel: linux-raspberrypi. CVEs the status file marks as patched (fixed
  in a stable release up to ours) are left out, as in the build-time
  report; Grype doesn't know them.
- other: the other Yocto recipes. Grype doesn't read a recipe's patches, so
  a CVE Yocto fixed by a backport still shows.
- go: a Go module's advisory.

A finding in the KEV catalogue is actively exploited: it is listed first,
and it is what makes the run fail (sbom-rescan.sh decides from the JSON).

Writes the report (JSON, every finding) and a Markdown summary. In Actions
(GITHUB_ACTIONS set) also prints an ::error annotation per KEV finding.
Never fails on what it finds. Python 3 standard library only.
"""
import argparse
import datetime
import json
import os
import re
import sys

SEVERITIES = ["critical", "high", "medium", "low", "unknown"]
GROUPS = {"kernel": "Kernel", "other": "Other components", "go": "Go modules"}
KERNEL_RECIPE = "linux-raspberrypi"
MAX_ANNOTATIONS = 10  # GitHub shows at most 10 errors per step


def severity_of(score):
    """CVSS v3/v4 rating of a base score."""
    if score is None:
        return "unknown"
    if score >= 9.0:
        return "critical"
    if score >= 7.0:
        return "high"
    if score >= 4.0:
        return "medium"
    if score > 0:
        return "low"
    return "unknown"


def load_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def kernel_patched(path):
    status = re.compile(r'^CVE_STATUS\[(CVE-\d+-\d+)\] = "(fixed-version|cpe-stable-backport):')
    with open(path, encoding="utf-8") as f:
        return {m.group(1) for m in map(status.match, f) if m}


def kev_catalogue(path):
    data = load_json(path)
    entries = {v["cveID"]: v for v in data["vulnerabilities"]}
    return entries, data.get("catalogVersion", "?"), data.get("dateReleased", "?")


def grype_score(vuln):
    scores = [c.get("metrics", {}).get("baseScore") for c in vuln.get("cvss", [])
              if str(c.get("version", "")).startswith(("3", "4"))]
    scores = [s for s in scores if isinstance(s, (int, float))]
    return max(scores) if scores else None


def fixes_for(version, fixes):
    """The fix versions on the component's own line (6.12.94 for 6.12.93), else all."""
    line = ".".join(re.split(r"[.+~-]", version)[:2]) + "."
    own = [f for f in fixes if f.startswith(line)]
    return ", ".join(own or fixes)


def grype_findings(path, patched, skipped):
    """One finding per (CVE, recipe) from Grype's matches."""
    findings = {}
    for match in load_json(path).get("matches", []):
        vuln, artifact = match["vulnerability"], match["artifact"]
        related = match.get("relatedVulnerabilities", [])
        ids = [vuln["id"]] + [r["id"] for r in related]
        cve = next((i for i in ids if i.startswith("CVE-")), vuln["id"])
        recipe = artifact["name"]
        if recipe == KERNEL_RECIPE and cve in patched:
            skipped.add(cve)
            continue
        if (cve, recipe) in findings:
            continue
        score = grype_score(vuln)
        for r in related:
            if score is None:
                score = grype_score(r)
        severity = (vuln.get("severity") or "").lower()
        if severity not in SEVERITIES[:-1]:
            severity = severity_of(score)
        findings[(cve, recipe)] = {
            "id": cve,
            "component": recipe,
            "version": artifact.get("version", ""),
            "score": score,
            "severity": severity,
            "fixed_in": fixes_for(artifact.get("version", ""), vuln.get("fix", {}).get("versions", [])),
            "group": "kernel" if recipe == KERNEL_RECIPE else "other",
            "source": "grype",
        }
    return list(findings.values())


def osv_findings(path):
    """One finding per advisory group (a GO id and its GHSA and CVE aliases) and module."""
    merged = {}
    for result in load_json(path).get("results", []):
        used_by = os.path.basename(os.path.dirname(result["source"]["path"]))
        for pkg in result.get("packages", []):
            info = pkg["package"]
            for group in pkg.get("groups", []):
                ids = group.get("aliases") or group.get("ids", [])
                cve = next((i for i in sorted(ids) if i.startswith("CVE-")), group["ids"][0])
                key = (cve, info["name"], info.get("version", ""))
                if key in merged:  # the agent and the app share the module
                    users = set(merged[key]["used_by"].split(", ")) | {used_by}
                    merged[key]["used_by"] = ", ".join(sorted(users))
                    continue
                try:
                    score = float(group.get("max_severity") or "")
                except ValueError:
                    score = None
                merged[key] = {
                    "id": cve,
                    "component": info["name"],
                    "version": info.get("version", ""),
                    "score": score,
                    "severity": severity_of(score),
                    "fixed_in": "",
                    "advisories": sorted(i for i in ids if not i.startswith("CVE-")),
                    "used_by": used_by,
                    "group": "go",
                    "source": "osv-scanner",
                }
    return list(merged.values())


def by_score(f):
    return (-(f["score"] or 0), f["id"], f["component"])


def link(cve):
    if cve.startswith("CVE-"):
        return f"[{cve}](https://nvd.nist.gov/vuln/detail/{cve})"
    return f"[{cve}](https://osv.dev/vulnerability/{cve})"


def score_text(f):
    return f"{f['score']:.1f}" if f["score"] is not None else "-"


def counts(items):
    c = {s: 0 for s in SEVERITIES}
    for f in items:
        c[f["severity"]] += 1
    return c


def markdown(report, max_rows):
    findings = report["findings"]
    kev = [f for f in findings if "kev" in f]
    lines = [
        f"### Re-scan of {report['release']}: {report['variant']}",
        "",
        f"State on {report['scanned_at']}: Grype {report['scanners']['grype']} "
        f"(database built {report['scanners']['grype_db']}), OSV-Scanner "
        f"{report['scanners']['osv_scanner']}, CISA KEV catalogue "
        f"{report['kev']['version']} ({report['kev']['released']}).",
        "",
    ]
    if kev:
        lines += [f"#### :rotating_light: Actively exploited (CISA KEV): {len(kev)}", "",
                  "| CVE | Component | Version | Score | Fixed in | Added to KEV | Due | Ransomware |",
                  "|---|---|---|---:|---|---|---|---|"]
        for f in sorted(kev, key=by_score):
            k = f["kev"]
            lines.append(f"| {link(f['id'])} | {f['component']} | {f['version']} | {score_text(f)} "
                         f"| {f['fixed_in'] or '-'} | {k['dateAdded']} | {k['dueDate']} "
                         f"| {k['knownRansomwareCampaignUse']} |")
    else:
        lines += ["#### Actively exploited (CISA KEV): none"]
    lines += ["", "| Findings | KEV | " + " | ".join(s.capitalize() for s in SEVERITIES) + " | Total |",
              "|---|" + "---:|" * (len(SEVERITIES) + 2)]
    for group, title in GROUPS.items():
        items = [f for f in findings if f["group"] == group]
        c = counts(items)
        lines.append(f"| {title} | {sum('kev' in f for f in items)} | "
                     + " | ".join(str(c[s]) for s in SEVERITIES) + f" | **{len(items)}** |")
    lines += ["", f"Kernel CVEs left out as patched by the release's kernel CVE status: "
                  f"{report['kernel_patched_skipped']}. Every finding is in the JSON report.", ""]

    def table(title, items, extra):
        rows = sorted(items, key=by_score)
        out = [f"<details><summary>{title} ({len(rows)})</summary>", "",
               f"| CVE | Component | Version | Score | Severity | {extra[0]} |",
               "|---|---|---|---:|---|---|"]
        for f in rows[:max_rows]:
            out.append(f"| {link(f['id'])} | {f['component']} | {f['version']} | {score_text(f)} "
                       f"| {f['severity']} | {extra[1](f)} |")
        if len(rows) > max_rows:
            out.append(f"| ... {len(rows) - max_rows} more in the JSON report | | | | | |")
        return out + ["", "</details>", ""]

    other = [f for f in findings if f["group"] == "other" and f["severity"] in ("critical", "high")]
    go = [f for f in findings if f["group"] == "go"]
    if other:
        lines += table("Other components: critical and high", other,
                       ("Fixed in", lambda f: f["fixed_in"] or "-"))
    if go:
        lines += table("Go modules", go, ("Advisories; used by",
                                          lambda f: f"{', '.join(f['advisories'])}; {f['used_by']}"))
    lines += [
        "Limits: Grype matches Yocto recipes by CPE and doesn't read their patches, so a "
        "CVE fixed by a backport still shows. Kernel CVEs published after the release's "
        "kernel CVE status (vulns.git) count as open. Go modules come from go.mod at the "
        "release tag. Details: docs/releasing.md.",
        "",
    ]
    return "\n".join(lines)


def annotate(report):
    if not os.environ.get("GITHUB_ACTIONS"):
        return
    kev = sorted((f for f in report["findings"] if "kev" in f), key=by_score)
    for f in kev[:MAX_ANNOTATIONS]:
        print(f"::error title=KEV in {report['release']} {report['variant']}::{f['id']} in "
              f"{f['component']} {f['version']} is actively exploited (CISA KEV, added "
              f"{f['kev']['dateAdded']}, due {f['kev']['dueDate']})")
    if len(kev) > MAX_ANNOTATIONS:
        print(f"::error::{len(kev) - MAX_ANNOTATIONS} more KEV findings in {report['variant']}: see the summary")


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--release", required=True)
    p.add_argument("--variant", required=True)
    p.add_argument("--grype", required=True)
    p.add_argument("--osv")
    p.add_argument("--kev", required=True)
    p.add_argument("--kernel-status", required=True)
    p.add_argument("--json", required=True)
    p.add_argument("--markdown", required=True)
    p.add_argument("--max-rows", type=int, default=200)
    p.add_argument("--scanners", default="{}", help="JSON: grype, grype_db, osv_scanner versions")
    a = p.parse_args()

    kev, kev_version, kev_released = kev_catalogue(a.kev)
    skipped = set()
    findings = grype_findings(a.grype, kernel_patched(a.kernel_status), skipped)
    if a.osv:
        findings += osv_findings(a.osv)
    for f in findings:
        if f["id"] in kev:
            f["kev"] = {k: kev[f["id"]].get(k, "") for k in
                        ("dateAdded", "dueDate", "knownRansomwareCampaignUse", "vulnerabilityName")}
    findings.sort(key=by_score)

    report = {
        "release": a.release,
        "variant": a.variant,
        "scanned_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "scanners": {"grype": "?", "grype_db": "?", "osv_scanner": "?", **json.loads(a.scanners)},
        "kev": {"version": kev_version, "released": kev_released},
        "kernel_patched_skipped": len(skipped),
        "counts": {"kev": sum("kev" in f for f in findings),
                   **{g: len([f for f in findings if f["group"] == g]) for g in GROUPS}},
        "findings": findings,
    }
    with open(a.json, "w", encoding="utf-8") as f:
        json.dump(report, f, indent=1)
    with open(a.markdown, "w", encoding="utf-8") as f:
        f.write(markdown(report, a.max_rows))
    annotate(report)


if __name__ == "__main__":
    sys.exit(main())
