# Fleet backend (AWS IoT Core)

The AWS side of the fleet: thing groups, the device and claim policies,
the fleet provisioning template with its allow-list, and the role IoT
Jobs uses to hand bundles to the devices. Why IoT Core Jobs and
provisioning by claim: [README, Fleet backend](../../README.md#fleet-backend-aws-iot-core-jobs)
and [Device identity](../../README.md#device-identity-fleet-provisioning-by-claim) (#69).

State: `s3://demo-ota-tfstate-<account ID>/fleet/terraform.tfstate`.
CI plans and applies it like [storage](../storage/README.md#how-it-is-applied),
after `storage` and `build`. It needs the artifacts bucket of `storage`.

The stack stays between demos. It costs nothing while idle, and the
devices and their job history survive (#69).

## What it creates

| Resource | Name | Purpose |
|---|---|---|
| Thing groups | `demo-ota-fleet`, `demo-ota-canary`, `demo-ota-regular` | every device; canaries; every device that is not a canary |
| IoT policy | `demo-ota-device` | what a provisioned device may do (below) |
| IoT policy | `demo-ota-claim` | what the claim certificate may do (below) |
| IoT certificate | claim certificate | registered from [fleet/claim.csr](../../fleet/claim.csr): AWS signs the CSR, so no private key is in the state |
| Provisioning template | `demo-ota-claim` | fleet provisioning by claim (below) |
| IAM role | `demo-ota-provisioning` | IoT assumes it to register a device: `iot:RegisterThing` itself (on `*`, the only form IAM has), things `demo-ota-*`, their groups and certificates, the device policy |
| Lambda + IAM role | `demo-ota-provisioning-hook` | pre-provisioning hook: the allow-list ([hook/hook.py](hook/hook.py)) |
| Log group | `/aws/lambda/demo-ota-provisioning-hook` | the hook's decisions, kept 30 days (`hook_log_retention_days`) |
| IAM role | `demo-ota-jobs-presign` | IoT Jobs creates pre-signed URLs with it: `s3:GetObject` on the signed release bundles only (`builds/<stamp>/<variant>/demo-ota-rpi4-<variant>-bundle_<stamp>.raucb` in the artifacts bucket) |

The roles carry the bootstrap's permissions boundary. Everything that
takes tags carries `Project=demoOTA`, `ManagedBy=terraform` and
`Stack=demo-ota-fleet`. Things and certificates take no tags. Things
are named `demo-ota-<serial number>`, which keeps them inside the
roles' name-prefix scope.

Not in this state: the things and device certificates. Devices create
them when they provision.

### Groups

Every device is in `demo-ota-fleet` and in exactly one role group:
`demo-ota-canary` or `demo-ota-regular`. A staged rollout goes to
`demo-ota-canary` first, and to `demo-ota-fleet` only after the
canaries succeed ([docs/rollout.md](../../docs/rollout.md)). The role comes from [fleet/devices.txt](../../fleet/devices.txt)
when a device provisions for the first time. A thing that exists
already keeps its groups when it provisions again, so a device keeps
the role it got first. The demo has no step to move a device between
role groups (#75): change its groups in the AWS IoT console if needed.

The template cannot add a group conditionally: the docs list no
`Conditions` or `Fn::If`. So every device gets a role group, which the
template builds from the role (`demo-ota-<role>`).

### Policies

**Device** (`demo-ota-device`, attached to every device certificate):

- connect only with its own thing name as the client ID, and only while
  the certificate is attached to that thing;
- publish, receive and subscribe on its own jobs topics
  (`$aws/things/<thing>/jobs/*`) and shadow topics
  (`$aws/things/<thing>/shadow/*`, named shadows included);
- nothing else.

**Claim** (`demo-ota-claim`, attached to the claim certificate only):

- connect with a client ID starting with `demo-ota-`;
- publish to `$aws/certificates/create-from-csr/json` and
  `$aws/provisioning-templates/demo-ota-claim/provision/json`, and
  subscribe to and receive their `/accepted` and `/rejected` replies;
- nothing else.

### Provisioning, step by step

1. The device connects with the claim certificate and sends a CSR for
   the key it made itself (`CreateCertificateFromCsr`). AWS returns its
   certificate. The private key never leaves the device.
2. The device calls `RegisterThing` on the template `demo-ota-claim`
   with the parameter `SerialNumber`.
3. AWS IoT calls the hook first. The hook refuses the request unless it
   comes with this stack's claim certificate and the serial number (16
   hex digits, lowercased) is in `fleet/devices.txt`. It then:
   - passes the serial number and the device's role to the template. A
     `Role` sent by the device is overwritten, so a device cannot choose
     its own role;
   - if the thing `demo-ota-<serial>` exists already (a re-flashed Pi
     that lost its key), sets the thing's older certificates to `REVOKED`
     and detaches them from the thing. They keep the device policy, so
     they stay traceable and `make fleet-destroy` finds them.
4. The template creates the thing `demo-ota-<serial>` (attribute
   `serial`), activates the new certificate, attaches it and the device
   policy, and adds the thing to `demo-ota-fleet` and
   `demo-ota-<role>`.

Every decision of the hook is one JSON line in its log group, with the
result, the serial number, the role and any revoked certificates.

AWS IoT waits at most 5 seconds for the hook; if it doesn't answer in
time, the device gets `400 InvocationError` ("The provisioning hook was
not executed successfully"). So the hook creates its IoT client when
Lambda loads it, not in the call, runs with 256 MB (Lambda's CPU share
grows with the memory), and its AWS calls time out after 1 s with one
retry: a slow call shows up as an error in the log. At 128 MB, loading
boto3 in the call took the whole 5 seconds (#72).

## What you run once

All locally, by a human. The first two steps are needed only if no
claim key exists yet; `fleet/claim.csr` is committed already.

```sh
make fleet-claim-init             # claim key in ~/.demo-ota-fleet + fleet/claim.csr (commit it)
make fleet-claim-github-secret    # secret FLEET_CLAIM_KEY
# merge: the Infra workflow applies the stack on main
make fleet-github-vars            # repository variables (below), after the first apply
```

`make fleet-github-vars` stores these values, none of them secret:

| Variable | Value | Used by |
|---|---|---|
| `FLEET_IOT_ENDPOINT` | the account's IoT data endpoint (ATS) | the device agent, through the SD card image ([docs/provisioning.md](../../docs/provisioning.md)) |
| `FLEET_PROVISIONING_TEMPLATE` | `demo-ota-claim` | the device agent, through the SD card image |
| `FLEET_CLAIM_CERT` | the claim certificate (PEM) | the SD card image, with `FLEET_CLAIM_KEY` |
| `FLEET_JOBS_PRESIGN_ROLE_ARN` | `demo-ota-jobs-presign` | rollout jobs ([docs/rollout.md](../../docs/rollout.md)): the `presignedUrlConfig` of an install job ([docs/fleet-jobs.md](../../docs/fleet-jobs.md#install)) |

The bootstrap must allow the stack first: run `make bootstrap-plan`,
`make bootstrap-validate` and `make bootstrap-apply` once with this
change ([bootstrap README](../bootstrap/README.md#apply-role-scope)).

### Rotating the claim key

Move `~/.demo-ota-fleet/claim.key.pem` away, run `make fleet-claim-init`
and `make fleet-claim-github-secret`, and commit the new CSR. The apply
replaces the claim certificate. Run `make fleet-github-vars` again, and
build new SD card images. Devices that are already provisioned don't
use the claim certificate, so they are not affected.

## Adding a device

Add a line `<serial number> <role>` to [fleet/devices.txt](../../fleet/devices.txt)
and merge it; the Infra workflow updates the hook. Terraform refuses the
file if a line is malformed or a serial number appears twice.

The Pis have no console. To find a new Pi's serial number, let it try
to provision once: the web app's `/diag` shows it under `agent.serial`
([docs/provisioning.md](../../docs/provisioning.md#adding-a-new-pi)). The
hook refuses it and logs the serial number too:

```sh
AWS_PROFILE=demo-k8s aws logs filter-log-events --region eu-north-1 \
  --log-group-name /aws/lambda/demo-ota-provisioning-hook --filter-pattern refused
```

## Teardown

```sh
make fleet-destroy
```

It lists what it removes and asks first. Provisioned things and device
certificates are not in the Terraform state, and they hold the device
policy, so a plain `terraform destroy` would fail. The target first
detaches and deletes every certificate attached to `demo-ota-device`
(revoked ones too) and deletes every thing in `demo-ota-fleet`, with
its job history. Then it runs `terraform destroy` on the stack, which
asks again.

## Cost

| Resource | Pricing | Per month (up to 3 devices) |
|---|---|---|
| Thing groups, policies, certificates, template, roles | no charge | $0 |
| Hook (Lambda, arm64, 256 MB) | per request and GB-second | < $0.01 (free tier) |
| Hook log group | per GB ingested and stored | < $0.01 |

The usage assumptions for Infracost are in [infracost-usage.yml](infracost-usage.yml).
Connection minutes and MQTT messages are billed when devices connect
(about $0.01 a month for three devices, [docs/provisioning.md](../../docs/provisioning.md#cost));
shadow and job messages are about ten per device and job, well under
$0.01 per demo ([docs/fleet-jobs.md](../../docs/fleet-jobs.md#cost)).
