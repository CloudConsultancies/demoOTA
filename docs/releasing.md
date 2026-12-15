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
