"""Unit tests of the pre-provisioning hook, with a fake IoT client (make fleet-hook-test)."""

import json
import logging
import os
import unittest
from unittest import mock

import hook

CLAIM = "claimcert0001"
PREFIX = "demo-ota-"
CANARY = "100000001234abcd"
REGULAR = "10000000deadbeef"
ARN = "arn:aws:iot:eu-north-1:123456789012:cert/"


class NotFound(Exception):
    pass


class FakeIot:
    """Things with their principals; records the calls that change something."""

    class exceptions:
        ResourceNotFoundException = NotFound

    def __init__(self, things=None, page_size=2):
        self.things = things or {}
        self.page_size = page_size
        self.calls = []

    def list_thing_principals(self, thingName, nextToken=None):
        if thingName not in self.things:
            raise NotFound(thingName)
        start = int(nextToken or 0)
        principals = self.things[thingName]
        page = {"principals": principals[start : start + self.page_size]}
        if start + self.page_size < len(principals):
            page["nextToken"] = str(start + self.page_size)
        return page

    def update_certificate(self, certificateId, newStatus):
        self.calls.append(("update_certificate", certificateId, newStatus))

    def detach_thing_principal(self, thingName, principal):
        self.calls.append(("detach_thing_principal", thingName, principal))


def event(serial, claim=CLAIM, certificate="newcert"):
    return {
        "claimCertificateId": claim,
        "certificateId": certificate,
        "certificatePem": "-----BEGIN CERTIFICATE-----",
        "templateArn": "arn:aws:iot:eu-north-1:123456789012:provisioningtemplate/demo-ota-claim",
        "clientId": PREFIX + str(serial),
        "parameters": {"SerialNumber": serial},
    }


ENV = {
    "CLAIM_CERTIFICATE_ID": CLAIM,
    "THING_PREFIX": PREFIX,
    "DEVICES": json.dumps({CANARY: "canary", REGULAR: "regular"}),
}


@mock.patch.dict(os.environ, ENV)
class HookTest(unittest.TestCase):
    def setUp(self):
        self.iot = FakeIot()
        hook._iot = self.iot
        logging.disable(logging.CRITICAL)

    def tearDown(self):
        hook._iot = None
        logging.disable(logging.NOTSET)

    def test_listed_serial_gets_its_role(self):
        self.assertEqual(
            hook.handler(event(CANARY), None),
            {"allowProvisioning": True, "parameterOverrides": {"SerialNumber": CANARY, "Role": "canary"}},
        )
        self.assertEqual(hook.handler(event(REGULAR), None)["parameterOverrides"]["Role"], "regular")

    def test_serial_is_normalised(self):
        result = hook.handler(event("  " + CANARY.upper() + "\n"), None)
        self.assertTrue(result["allowProvisioning"])
        self.assertEqual(result["parameterOverrides"]["SerialNumber"], CANARY)

    def test_device_cannot_choose_its_role(self):
        e = event(REGULAR)
        e["parameters"]["Role"] = "canary"
        self.assertEqual(hook.handler(e, None)["parameterOverrides"]["Role"], "regular")

    def test_unlisted_serial_is_refused(self):
        self.assertEqual(hook.handler(event("1000000000000000"), None), {"allowProvisioning": False})

    def test_malformed_or_missing_serial_is_refused(self):
        for serial in ["", "abc", CANARY + "0", "zzzzzzzzzzzzzzzz", None]:
            with self.subTest(serial=serial):
                e = event(serial)
                if serial is None:
                    del e["parameters"]["SerialNumber"]
                self.assertEqual(hook.handler(e, None), {"allowProvisioning": False})
        self.assertEqual(hook.handler({"claimCertificateId": CLAIM}, None), {"allowProvisioning": False})

    def test_other_claim_certificate_is_refused(self):
        self.assertEqual(hook.handler(event(CANARY, claim="other"), None), {"allowProvisioning": False})
        self.assertEqual(self.iot.calls, [])

    def test_new_thing_revokes_nothing(self):
        self.assertTrue(hook.handler(event(CANARY), None)["allowProvisioning"])
        self.assertEqual(self.iot.calls, [])

    def test_existing_thing_revokes_and_detaches_older_certificates(self):
        thing = PREFIX + CANARY
        self.iot.things[thing] = [ARN + "old1", ARN + "old2", ARN + "newcert", "arn:aws:cognito:x"]
        self.assertTrue(hook.handler(event(CANARY), None)["allowProvisioning"])
        self.assertEqual(
            self.iot.calls,
            [
                ("update_certificate", "old1", "REVOKED"),
                ("detach_thing_principal", thing, ARN + "old1"),
                ("update_certificate", "old2", "REVOKED"),
                ("detach_thing_principal", thing, ARN + "old2"),
            ],
        )

    def test_refused_serial_touches_no_certificate(self):
        self.iot.things[PREFIX + "1000000000000000"] = [ARN + "old1"]
        hook.handler(event("1000000000000000"), None)
        self.assertEqual(self.iot.calls, [])


if __name__ == "__main__":
    unittest.main()
