"""Pre-provisioning hook of the demoOTA claim template (infra/fleet).

AWS IoT calls it on every RegisterThing request with the claim
certificate, before the template runs. It:

- allows only the claim certificate of this stack (CLAIM_CERTIFICATE_ID);
- allows only serial numbers listed in fleet/devices.txt (DEVICES: a JSON
  object serial number -> role, written by Terraform);
- passes the normalised serial number and the device's role to the
  template (parameterOverrides), so the device cannot choose its role;
- revokes the older certificates of a thing that provisions again (a
  re-flashed Pi has lost its key) and detaches them from the thing. Their
  device policy stays attached, so make fleet-destroy finds them.

Every decision is logged as one JSON line; a refused serial number in the
log is how a new Pi's serial number is found.
"""

import json
import logging
import os
import re

log = logging.getLogger()
log.setLevel(logging.INFO)

# A Raspberry Pi 4's serial number: 16 hex digits (/proc/cpuinfo)
SERIAL = re.compile(r"^[0-9a-f]{16}$")

_iot = None


def iot():
    """The IoT client, created on first use (tests replace _iot)."""
    global _iot
    if _iot is None:
        import boto3

        _iot = boto3.client("iot")
    return _iot


def decision(result, **fields):
    entry = {"result": result, **fields}
    (log.info if result == "allowed" else log.warning)(json.dumps(entry, sort_keys=True))


def refuse(reason, **fields):
    decision("refused", reason=reason, **fields)
    return {"allowProvisioning": False}


def thing_principals(thing):
    """Principal ARNs attached to the thing; empty if it does not exist."""
    client = iot()
    principals, token = [], None
    while True:
        kwargs = {"thingName": thing}
        if token:
            kwargs["nextToken"] = token
        try:
            page = client.list_thing_principals(**kwargs)
        except client.exceptions.ResourceNotFoundException:
            return []
        principals += page.get("principals", [])
        token = page.get("nextToken")
        if not token:
            return principals


def revoke_older_certificates(thing, new_certificate_id):
    """Revoke and detach every certificate of the thing except the new one."""
    client = iot()
    revoked = []
    for principal in thing_principals(thing):
        if ":cert/" not in principal:
            continue
        certificate_id = principal.rsplit("/", 1)[-1]
        if certificate_id == new_certificate_id:
            continue
        client.update_certificate(certificateId=certificate_id, newStatus="REVOKED")
        client.detach_thing_principal(thingName=thing, principal=principal)
        revoked.append(certificate_id)
    return revoked


def handler(event, context):
    parameters = event.get("parameters") or {}
    serial = str(parameters.get("SerialNumber", "")).strip().lower()
    claim = event.get("claimCertificateId")

    if claim != os.environ["CLAIM_CERTIFICATE_ID"]:
        return refuse("not the claim certificate of this stack", serial=serial[:64], claim=claim)
    if not SERIAL.match(serial):
        return refuse("malformed serial number", serial=serial[:64])

    role = json.loads(os.environ["DEVICES"]).get(serial)
    if role is None:
        return refuse("serial number not in fleet/devices.txt", serial=serial)

    thing = os.environ["THING_PREFIX"] + serial
    revoked = revoke_older_certificates(thing, event.get("certificateId"))
    decision("allowed", serial=serial, role=role, thing=thing, revoked=revoked)
    return {
        "allowProvisioning": True,
        "parameterOverrides": {"SerialNumber": serial, "Role": role},
    }
