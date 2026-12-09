# Signing RAUC bundles

A device installs an update bundle only if its signature chains to the
**keyring** built into the image. This page covers the keys behind that
signature, how CI signs, how to rotate the signing certificate, and what to
do if a key leaks.

## Key hierarchy

Two levels, both EC P-256:

1. **Root CA** (`demoOTA RAUC root CA`, valid 20 years). Its certificate is
   the RAUC keyring in the image, committed at
   [`yocto/meta-demo-ota/recipes-core/rauc/files/ca.cert.pem`](../yocto/meta-demo-ota/recipes-core/rauc/files/ca.cert.pem).
   Its private key signs only signing certificates (and revocation lists). It
   is encrypted with a passphrase and kept **offline**.
2. **Signing certificate** (`demoOTA RAUC signing <date>`, valid 2 years,
   issued by the CA, key usage `digitalSignature`, extended key usage
   `codeSigning`, not a CA). CI signs bundles with its key. Because the
   devices trust the CA and not this certificate, it can be replaced without
   reflashing anything.

Nothing in the image is device-specific: every device carries the same CA
certificate. Device identity certificates for the fleet backend are not
part of this PKI: AWS IoT Core issues them when a device provisions itself
on first boot ([README, Device identity](../README.md#device-identity-fleet-provisioning-by-claim)).

## Where the keys are

| Item | Where | Who can use it |
|---|---|---|
| CA private key `ca.key.pem` | encrypted, on two USB sticks kept offline in different places; never on the dev machine, in the repo, in CI or in the cloud (see [Managing the CA key](#managing-the-ca-key)) | you, only for `make pki-init` and `make pki-rotate` |
| CA key passphrase | your password manager, apart from the key file | you |
| CA certificate `ca.cert.pem` | committed in the repo (public) | everyone; built into the image |
| Signing key and certificate | secrets `RAUC_SIGNING_KEY`, `RAUC_SIGNING_CERT` of the GitHub environment `release`; working copy in `~/.demo-ota-pki/` | jobs in the `release` environment, which only `main` may use |
| Serial counter, old signing certificates | `~/.demo-ota-pki/ca.srl`, `~/.demo-ota-pki/archive/` | you |

## Set up (once)

1. `make pki-init`. It creates the PKI in `~/.demo-ota-pki/` (change it with
   `PKI_DIR=`) and asks twice for the CA key passphrase. It refuses to run if a
   PKI already exists. It copies the CA certificate into the repo.
2. Move `~/.demo-ota-pki/ca.key.pem` to two USB sticks, store the passphrase
   in your password manager, and delete the local copy, as described in
   [Managing the CA key](#managing-the-ca-key).
3. `make pki-github-secrets` creates the `release` environment and allows
   deployments from `main` only. It then stores the signing key and
   certificate as environment secrets. It checks first that the signing
   certificate chains to the CA certificate in the repo. Do this **before**
   the signing workflow runs for the first time: GitHub creates a missing
   environment by itself, without the branch rule.
4. Commit the CA certificate.

## Managing the CA key

The CA key is the root of trust for every device. Two things must never
happen to it:

- **Someone else gets it** (the key file *and* its passphrase). They could
  issue their own signing certificates, and every device would install their
  bundles.
- **You lose it** (the key file *or* its passphrase). You could not issue a
  new signing certificate. When the current one expires or leaks, every
  device would need an image with a new CA.

The key file is encrypted with the passphrase (AES-256). Both rules follow
from that: keep **two copies of the file** and **one copy of the passphrase**,
and **never store the file and the passphrase in the same place**. A copy of
the file alone is useless to whoever finds it.

### Where to keep it

| What | Where | Why |
|---|---|---|
| Key file, copy 1 | USB stick, kept at home (for example a drawer) | used for rotation |
| Key file, copy 2 | a second USB stick, kept somewhere else (another room, office, a trusted person) | a stick can break or get lost; one fire or theft should not take both |
| Passphrase | your password manager (KeePassXC, Bitwarden, 1Password, ...), or on paper, never next to the sticks | without it the key file cannot be used, by you or by anyone who finds a stick |

Label the sticks (for example "demoOTA CA key") and use them for nothing
else. Do not put the key file into the password manager next to its
passphrase, into cloud storage, into an email, or into the repo.

A password manager entry could look like this:

- Title: `demoOTA RAUC root CA key passphrase`
- Password: the passphrase
- Notes: "Decrypts demo-ota-ca.key.pem on the two USB sticks. Needed for
  make pki-rotate. CA certificate SHA-256 fingerprint: <from `openssl x509
  -in ca.cert.pem -noout -fingerprint -sha256`>."

### Move it offline (after `make pki-init`)

Plug in a stick and find where it is mounted (`lsblk`, usually
`/media/$USER/<label>`). For each of the two sticks:

```sh
cp ~/.demo-ota-pki/ca.key.pem /media/$USER/<stick>/demo-ota-ca.key.pem
```

Check both copies before removing the original:

```sh
# same SHA-256 for the original and both copies
sha256sum ~/.demo-ota-pki/ca.key.pem /media/$USER/<stick1>/demo-ota-ca.key.pem /media/$USER/<stick2>/demo-ota-ca.key.pem
# asks for the passphrase; no error means the copy and the passphrase both work
openssl pkey -in /media/$USER/<stick1>/demo-ota-ca.key.pem -noout
```

Then delete the original. `shred` overwrites it first, so it cannot be
recovered from the disk:

```sh
shred -u ~/.demo-ota-pki/ca.key.pem
```

Unmount the sticks (`umount` or eject in the file manager) and put them
away. `~/.demo-ota-pki/` now holds only the CA certificate, the serial
counter and the signing key pair; that is how it should stay.

### Use it (rotation)

`make pki-rotate CA_KEY=/media/$USER/<stick1>/demo-ota-ca.key.pem` reads the
key directly from the stick and asks for the passphrase. Nothing is copied
to the dev machine. Unmount the stick and put it away afterwards.

### Check it once a year

Plug in each stick in turn and run the `openssl pkey ... -noout` check above.
USB sticks fail silently over the years; if one does, make a new copy from
the other one right away.

### If a stick is lost

The file is encrypted, so a lost stick alone is not a leak. Make a new copy
from the other stick. If the passphrase may have been exposed as well (for
example the stick and a note with the passphrase were lost together), treat
it as a CA key leak (see [If a key leaks](#if-a-key-leaks)).

## How CI signs

The signing key must never reach the builder: the builder runs the whole
Yocto build, and a branch build runs unreviewed code. So the builder signs
the bundle with a **throwaway key**, and a separate job re-signs it with the
release key. A build has one bundle per image variant (green, blue,
red-app-init, red-app-run, red-boot; [yocto/README.md](../yocto/README.md#image-variants)); every step below
handles each of them. A job in the `release` environment gets the OIDC subject
`…:environment:release`, which no AWS role trusts, so that job never touches
AWS. The bundle moves between the jobs of the *Build* workflow
(`.github/workflows/build.yml`) as a GitHub Actions artifact (kept 1 day).

1. **Builder** (EC2, `scripts/build-host.sh`). It creates a self-signed EC
   P-256 key and certificate for this build only, in
   `/work/build/throwaway-signing/`. The bundle recipe `demo-ota-bundle`
   (compatible `demo-ota-rpi4`, version = image version, verity format,
   the ext4 rootfs of `demo-ota-image`) signs with it. The bundle goes to
   S3 as `<builds|branches>/<stamp>/<variant>/unsigned/demo-ota-rpi4-<variant>-bundle-UNSIGNED_<stamp>.raucb`
   (names: [infra/build](../infra/build/README.md#what-ends-up-in-s3)). The key is never uploaded
   and goes away with the instance.
2. **Job `build`** (no environment, build role of its kind). It runs
   `make signing-key-absent`. `make bundle-fetch` downloads the bundle and
   build-info file and checks the bundle's SHA-256. `make
   bundle-check-unsigned` checks that the manifest has the devices'
   compatible string and its variant's version, that the build-info file
   is the variant's (`variant`, `colour`, and for the reds `red_mode`; the
   version ends in `.<variant>[.branch]`), and that the committed CA
   keyring **refuses** the throwaway signature. For a main build it passes
   the bundle on as an artifact.
3. **Job `sign`** (environment `release`, main builds only, no AWS
   credentials). `make bundle-sign` writes the key from `RAUC_SIGNING_KEY`
   into a temporary directory (mode 600) and runs `rauc resign
   --no-verify` (the throwaway signature chains to nothing) with
   `--signing-keyring` set to the CA certificate, so rauc checks the new
   signature before writing the bundle. It then checks the signed bundle
   with `rauc info` against the CA keyring, the same check a device makes,
   and that the manifest is unchanged. The key is never written into the
   workspace or the artifact.
4. **Job `publish`** (no environment, role `demo-ota-build`). It runs `make
   signing-key-absent`, then `make bundle-upload`. That target fetches
   build-info file from S3 again, checks the signed bundle against the CA
   keyring once more and uploads it to `builds/<stamp>/<variant>/` as
   `demo-ota-rpi4-<variant>-bundle_<stamp>.raucb`. It then adds the bundle's SHA-256
   and a `signed_bundle` entry (signer, time, workflow run) to that variant's
   build-info file. The role may write only these two kinds of object; the `UNSIGNED`
   name doesn't match them. The bucket is versioned, so the builder's
   original build-info file stays as an older version.

Branch builds stop after step 2: the `release` environment accepts only
`main`, so a branch never gets a bundle that devices install.

All checks use a minimal RAUC config whose `[keyring]` settings (all but
`path`) are read from the devices' `system.conf`
(`yocto/meta-demo-ota/recipes-core/rauc/files/system.conf`), so CI checks
bundles exactly as the devices do; `make image-check` fails if the scripts
keep their own copy (#88). See Notes.

### Signing workflow: the chain with a dummy bundle

The *Signing* workflow (`.github/workflows/signing.yml`) checks the PKI
without a Yocto build. It runs on `main` when the CA certificate or the
dummy bundle script changes, and you can start it by hand, for example
after a rotation.

1. The `sign` job declares `environment: release`. GitHub releases the
   environment's secrets only to jobs started from `main`. A job started from
   any other branch is refused before its first step.
2. `make bundle-dummy` signs a small dummy bundle with the release key, the
   same way as `make bundle-sign`.
3. `make bundle-verify` runs `rauc info` with the committed CA certificate as
   the keyring. It also checks that a foreign CA does not accept the bundle.
4. The `no-key` job runs without the environment and checks with
   `make signing-key-absent` that the secret is empty there.

To see that a branch cannot sign, start the workflow by hand from a feature
branch. `no-key` passes, and `sign` fails with "Branch … is not allowed to
deploy to release due to environment protection rules".

## Rotate the signing certificate

Rotate before it expires (2 years; `openssl x509 -in
~/.demo-ota-pki/signing.cert.pem -noout -enddate`), or at any time:

1. Plug in one of the CA key sticks.
2. `make pki-rotate CA_KEY=/media/$USER/<stick>/demo-ota-ca.key.pem`. The old
   signing key and certificate move to
   `~/.demo-ota-pki/archive/<date>-<serial>/`, and a new pair is issued by the
   same CA.
3. `make pki-github-secrets` replaces the secrets.
4. Unmount the stick and put it away.
5. Start the *Signing* workflow on `main` to check the new pair. The next
   main build signs its bundle with it.

Devices need nothing: the new certificate chains to the same CA. Bundles
signed with the old certificate stay installable until it expires, or until
it is revoked (below).

## If a key leaks

**Signing key leaked** (for example a compromised CI run or an exposed
secret). The attacker can sign bundles that every device accepts.

1. Rotate at once (above), so CI signs only with the new key.
2. Revoke the leaked certificate. Use the CA to issue a revocation list (CRL)
   that lists its serial, for example with `openssl ca -revoke` and
   `openssl ca -gencrl`. These need an `openssl ca` database, which
   `make pki-init` does not create; there is no make target for this yet.
3. Build an image whose keyring contains the CA certificate *and* the CRL,
   with `check-crl=true` in the `[keyring]` section of RAUC's `system.conf`.
   Sign it with the new key and roll it out to the whole fleet. Devices
   accept it because the new certificate chains to the same CA. After the
   update they refuse anything signed with the leaked key.
4. Until a device has that update, it still accepts the leaked key, so roll
   out quickly. Record the incident (see README, "Compliance and
   traceability").

**CA key leaked** (with its passphrase). The attacker can issue their own
signing certificates, so revocation lists do not help. Create a new PKI
(`make pki-init` with a new `PKI_DIR`) and roll out an image whose keyring
holds only the new CA, signed with the *current* signing key while it is still
trusted. A device the attacker updated first cannot be recovered over the
air. Reflash it.

**CA key lost** (not leaked). Existing bundles and devices keep working, but
no new signing certificate can be issued. Before the current one expires,
roll out an image whose keyring holds a new CA, as for a leak.

## Notes

- **Certificate purpose.** By default RAUC checks certificates for the
  S/MIME signing purpose, which rejects a certificate made for code signing
  only ("unsuitable certificate purpose"). The device's `system.conf`
  therefore sets `check-purpose=codesign` in the `[keyring]` section, and the
  CI checks take it from there. Devices flashed before #88 lack it and
  refuse every release-signed bundle: they need the fixed image flashed once.
- **No hardware clock on the Pi.** After a boot without network time, the
  clock can be wrong (for example the last saved time, or 1970), and RAUC
  then rejects a valid certificate as "not yet valid" or "expired". The
  device's `system.conf` therefore sets `use-bundle-signing-time=true` in the
  `[keyring]` section, so certificates are checked against the time the
  bundle was signed.
- **Development keys.** Local builds will use a separate self-signed
  development CA, which production images never trust. Which keyring goes
  into which image is decided with the first Yocto build.
- **Hardening later.** The signing key could live in AWS KMS and never leave
  the HSM. RAUC would then sign through PKCS#11, which adds complexity, so
  this is left for later.
