# Terraform and provider versions

Terraform and its providers come from HashiCorp's release pipeline. Since
HashiCorp's CI breach in December 2026 (HCSEC-2026-64, #108), every
version change is deliberate, reviewed in a pull request and checked
against HashiCorp's published hashes. Nothing changes a version silently.

## Where versions are pinned

| What | Pinned in | Changes only through |
|---|---|---|
| Terraform in CI | `TERRAFORM_VERSION` in [infra.yml](../.github/workflows/infra.yml) | a pull request; keep it equal to the local version |
| `hashicorp/setup-terraform` action | full commit SHA in [infra.yml](../.github/workflows/infra.yml), version in a comment | a pull request that replaces the SHA and the comment |
| Providers | `.terraform.lock.hcl` of each stack (`infra/bootstrap`, `infra/storage`, `infra/build`, `infra/fleet`) | `make tf-upgrade`, then a pull request |
| Terraform on the dev machine | snap `terraform`, automatic refreshes held | `sudo snap refresh --unhold terraform` |

Every `terraform init` in the Makefile (`bootstrap-init`, `infra-init`,
`tf-check`) uses `-lockfile=readonly`. A provider that does not match the
committed lock file fails the run instead of being downloaded and locked.
CI therefore uses exactly what was reviewed.

## Changing a provider version

1. `make tf-upgrade STACK=<stack>` (`storage`, `build`, `fleet` or
   `bootstrap`). It upgrades the providers within the constraints in the
   stack's `versions.tf`, rewrites the lock file and runs the hash check.
   It refuses to run while a freeze is in place (below).
2. `make tf-provider-hashes` compares the `zh:` hashes of every lock file
   with the `SHA256SUMS` HashiCorp publishes for that release. They must
   all report `MATCH`. A `DIFF` means the release changed after it was
   locked, or someone edited the lock file by hand: stop and treat it as
   a security incident (README "Compliance and traceability").
3. Open a pull request containing only the lock file change, with the
   output of `make tf-provider-hashes`. The plan in CI shows whether
   anything else changes.

To change Terraform itself, change `TERRAFORM_VERSION` in a pull request
and refresh the local snap to the same version.

## Freeze: HCSEC-2026-64

`TF_VERSION_FREEZE` in the [Makefile](../Makefile) names the advisory the
freeze is for. While it is set, `make tf-upgrade` refuses to run and no
Terraform or provider version is changed. The local snap is held as
well.

The evidence from the check is in #108: the lock-file hashes, the
Terraform hashes, the snap's source commit and the CloudTrail review of
the OIDC roles.

### Lifting the freeze

Lift it only when both are true:

- HashiCorp's bulletin says releases are safe again and the release
  signing keys have been rotated;
- any list of affected versions in the bulletin has been compared with
  the versions recorded in #108, and none of ours is on it.

Then, in this order:

1. Open a pull request that empties `TF_VERSION_FREEZE` and links the
   bulletin update. Record the result of the comparison in #108.
2. After the merge, run `sudo snap refresh --unhold terraform` on the
   dev machine.
3. Upgrade Terraform and providers one at a time, following "Changing a
   provider version" above. `-lockfile=readonly` stays.

If one of our versions turns out to be affected: go back to the last
known-good version (in #108): tighten the constraint in `versions.tf`
and re-lock with `make tf-upgrade STACK=<stack> TF_VERSION_FREEZE=`.
Clearing the variable on the command line is meant only for this
downgrade. Then run `make tf-provider-hashes` and handle it as a security
incident.
