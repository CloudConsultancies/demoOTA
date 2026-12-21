# Releasing

A release gives the project's state a version number. It tags the source
code and keeps a fixed set of artefacts: the image a device starts from,
the update, and the evidence (SBOM, CVE report). They are kept in S3 for
a fixed time and listed in a GitHub release. The process was introduced
in #98.

## Version numbers

Releases are named **`R<x.y.z>`**, for example `R0.3.0`. The source commit
of a release gets an annotated git tag with that name.

- **`R0.y.z`** while the [roadmap](../README.md#roadmap) is in progress.
  The minor number `y` goes up for a release with new functionality, for
  example a finished roadmap phase. The patch number `z` goes up for a
  release that only fixes something.
- **`R1.0.0`** is the release at the end of the roadmap, when every phase
  is done (a milestone of the [project charter](project-charter.md)).
- After that, the usual rules: `x` for incompatible changes (for example
  a new partition layout that needs a new SD card), `y` for new
  functionality, `z` for fixes.

Every release must have a higher version than the newest one. The Release
workflow refuses anything else.

## Making a release

Run the **Release** workflow by hand on `main` (Actions → Release → Run
workflow) and give the version as `x.y.z`, without the `R`. It releases
the commit `main` is on when the run starts.

1. **Check.**
   - The version has the form `x.y.z`.
   - The tag `R<x.y.z>` doesn't exist yet.
   - The version is higher than the newest `R*` tag.
   - The run is on `main`.
   - No Build run of the commit is still running.

   If any check fails, the run stops before anything is changed.
2. **Find a build.** The newest complete main build is reused if it is
   current. Complete means blue's bundle is signed and green's SD card
   image has the fleet's data. Current means no path that starts a
   build (the Build workflow's `on.push.paths`) changed between its
   commit and the released commit. Commits that changed only
   documentation, for example, don't need a new build.
3. **Build, only if there is no current build.** The Release workflow
   runs the Build workflow for the commit. It is a regular main build:
   the builder reads and writes the S3 download and sstate caches like
   every other build, so only what changed is built again. It also signs
   and publishes the bundles. See
   [infra/build](../infra/build/README.md#builds).
4. **Collect.** The release job downloads the release artefacts of the
   build from `builds/<stamp>/`. It checks each file against the SHA-256
   in its build-info file, so the released files are exactly the ones
   that were built, signed and tested. It also renders `README.md` and
   every presentation variant as PDF and writes the release manifest.
5. **Upload** to `s3://demo-ota-artifacts-<account ID>/release/R<x.y.z>/`.
   Every object is new (`If-None-Match`) and locked (see
   [Retention](#retention)). The manifest goes last, so a release with a
   manifest is complete.
6. **Tag** the commit `R<x.y.z>` (annotated) and push the tag.
7. **GitHub release** `R<x.y.z>` for the tag. The notes list every
   artefact with its SHA-256, followed by GitHub's generated changelog.
   The release has the files that may be public attached (see the table
   below).

A release job that failed can be re-run (Re-run failed jobs). Files that
are already in S3 with the same SHA-256, the tag and the GitHub release
are kept. A file in S3 with another SHA-256 stops the run.

All the logic is in `make release-*` targets
([scripts/release.sh](../scripts/release.sh)); the workflow is
[release.yml](../.github/workflows/release.yml).

## Release artefacts

Everything is in `release/R<x.y.z>/`, under the file names the build
gave it (`demo-ota-rpi4-<what>_<stamp>.<ext>`, see
[What ends up in S3](../infra/build/README.md#what-ends-up-in-s3)).

| Artefact | From | On the GitHub release |
|---|---|---|
| Signed blue bundle `blue-bundle_<stamp>.raucb`: the update | the build, signed with the release key | no: S3 only |
| Green SD card image `green-sdcard_<stamp>.wic.xz` and its block map `.wic.bmap`: what a device starts from | the build, with the fleet's data | **no, never**: its data partition has the fleet's Wi-Fi and the provisioning claim key ([docs/wifi.md](wifi.md)), and the repository is public |
| SBOM `<variant>-sbom_<stamp>.spdx.tar.zst`, green and blue | the build | yes |
| CVE report `<variant>-cve_<stamp>.json`, green and blue | the build | no: S3 only (the summary is enough there) |
| CVE summary `<variant>-cve-summary_<stamp>.md`, green and blue | the build | yes |
| Build-info files `<variant>-build-info_<stamp>.json`, green and blue | the build | no: S3 only |
| README as PDF `demo-ota-README_R<x.y.z>.pdf` | rendered from the released commit (pandoc, headless Chrome) | yes |
| Presentation as PDF, one per variant: `demo-ota-presentation_<n>_R<x.y.z>.pdf`, 0 without branding, 1 Cloud Consultancies | built from the released commit's [docs/presentation](presentation/demo-ota.md) (the Markdown in every Impress template `template-<n>.otp`, LibreOffice); the title slide shows the tag and the commit's date (`December 14, 2026`) | yes |
| Manifest `demo-ota-release-manifest_R<x.y.z>.json`: version, released commit, the build (commit, stamp, whether it was built for this release), the S3 location, the retention, the workflow run, and every file with its SHA-256 | the release job | yes |

The red bundles are not part of a release. They exist only for the
rollback scenarios.

## Re-scan of released SBOMs

A release's CVE report shows the state at build time. Vulnerabilities
keep being found after a release is out, so the **SBOM re-scan** workflow
checks released images against current data, without rebuilding them
(#119). The EU Cyber Resilience Act asks a manufacturer to handle
vulnerabilities for the whole support period and, from 11 September 2026,
to report an actively exploited one within 24 hours of becoming aware of
it. A regular scan is what gives that awareness. No regulation applies to
this demo; it shows the practice.

**When:** every Sunday at 04:17 UTC for the newest release, and by hand
(Actions, "SBOM re-scan", optional release `R<x.y.z>`) for any. Locally:
`make sbom-rescan [RELEASE=R<x.y.z>]`, with Docker. Scheduled runs stop
after 60 days without activity in the repository; the Actions tab
re-enables the workflow.

**What a run does** (`scripts/sbom-rescan.sh`):

1. It downloads green's and blue's SBOMs and the manifest from the GitHub
   release, and checks each SBOM's SHA-256 against the manifest.
2. The image's SPDX document only references the package documents, and
   the CPEs (the names the NVD knows a product by) are in the recipe
   documents. `scripts/sbom-merge.py` follows the references and writes
   one document with the image's recipes (95), their versions and CPEs.
   **Grype** scans it.
3. The SBOM has no Go module versions, so **OSV-Scanner** scans the
   agent's and the web app's `go.mod` at the release tag.
4. It downloads CISA's **Known Exploited Vulnerabilities (KEV)**
   catalogue, the CVEs known to be exploited in the wild.
5. `scripts/sbom-rescan-report.py` writes a JSON report (every finding)
   and a Markdown summary per variant: the KEV matches first, then the
   findings by severity for the kernel, the other components and the Go
   modules, with tables of the critical and high ones. The summaries go
   into the job summary; the reports, the KEV catalogue and the scanners'
   output are kept as a workflow artifact for 90 days.

The scanners run in containers pinned by version and digest
(`GRYPE_IMAGE`, `OSV_IMAGE` in the Makefile), so nothing is installed on
the dev machine. The run needs no AWS access: everything it reads is
public.

**A KEV match is an emergency.** The run fails, with an error annotation
per KEV CVE, and opens an issue labelled `security`, "Actively exploited
CVEs in R<x.y.z>", with the CVEs, their fix versions and the run's link.
Everyone watching the repository is notified. While that issue is open,
each later run with a KEV match comments on it. GitHub also emails the
failed scheduled run to whoever last changed the workflow's cron line.
The fix is a new release; close the issue once its re-scan passes. Other
findings never fail the run: they are the state to work down, not an
alarm.

**Current state only.** A run reports what the release contains now,
with no comparison to its build-time report or an earlier run (decision
on #119). Comparing with the build-time report doesn't separate new CVEs
from differences between the data sources: Grype also uses the affected
versions in the CVE records, which NVD hadn't analysed yet for many
kernel CVEs, so for R1.0.1 it matches about 6800 kernel CVEs where the
build-time report has about 1100.

**Limits:**

- Grype matches Yocto recipes by CPE and doesn't read their patches. A CVE
  Yocto fixed with a backported patch still shows (curl, for example).
- Kernel CVEs that the release's kernel CVE status marks as patched
  (fixed in a stable release up to ours, from vulns.git) are left out, as
  in the build-time report. CVEs published after that status was
  generated count as open.
- Go's standard library is the Go that Yocto builds with (`go-runtime`,
  matched by Grype), not the `go` line in `go.mod`.
- A more accurate check would re-run Yocto's own `cve-check` for a
  released image against a fresh NVD database. That needs the builder
  (EC2) and is not done.

The first run, on R1.0.1, found three actively exploited kernel CVEs that
the build-time report already listed as unpatched. The fix is #120.

## Retention

A release is kept for **`release_retention_days`**, a variable of
[infra/storage](../infra/storage/README.md#buckets), whose README gives
its value ([Object Lock](../infra/storage/README.md#releases-object-lock)):

- **Object Lock, governance mode.** The release job locks every object
  it uploads until the upload date plus `release_retention_days`. Until
  then, nobody can delete or overwrite it except a principal with
  `s3:BypassGovernanceRetention` (the account admin; no CI role has
  it).
- **Lifecycle rule `expire-releases`.** The rule expires `release/`
  objects after `release_retention_days`. The release job reads the
  number from this rule, so the variable is the only place it is set.

The git tag and the GitHub release are kept until someone removes them.

## Access and protection

- **AWS.** The release job uses the role `demo-ota-release`, which only
  `main` can assume ([infra/bootstrap](../infra/bootstrap/README.md)). It
  reads `builds/` and `release/` and adds new, locked objects under
  `release/`. It can't delete anything, can't lift a lock and can't start
  instances. A build the release needs runs under the build roles.
- **Tags.** The ruleset "Protect release tags" keeps `R*` tags from being
  deleted or moved. Creating a tag stays allowed: the Release workflow
  creates them with its `GITHUB_TOKEN`.
- **Signing key.** The release job has no access to it: the bundle was
  signed by the build. The job checks that `RAUC_SIGNING_KEY` is empty.

## One-time setup

Before the first release:

1. Apply the bootstrap with the role `demo-ota-release`: `make
   bootstrap-plan`, check its IAM policies with `make bootstrap-validate`,
   then `make bootstrap-apply`. Then store the role's ARN as the
   repository variable `AWS_RELEASE_ROLE_ARN` (`make
   bootstrap-github-vars`).
2. Merge the change that turns on Object Lock and adds the rule
   `expire-releases` in `infra/storage`. The Infra workflow applies it.
3. Create the tag ruleset (repository admin): `make release-tag-ruleset`.

## Cost

S3 Standard storage only, about 0.5 to 1 GB per release, mostly the SD
card image. That is a few cents per release per month in `eu-north-1`,
for `release_retention_days`; after that the release expires. Object Lock has
no extra charge. A release that needs a build also pays for that build,
like any other main build.

The SBOM re-scan costs nothing: it runs on GitHub-hosted runners, which
are free for a public repository, and reads only public data.
