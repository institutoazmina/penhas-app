import copy
import hashlib
import json
import unittest
from unittest.mock import Mock
from subprocess import CompletedProcess

from recovery_acceptance import Device, verify


class RecoveryAcceptanceTests(unittest.TestCase):
    def test_missing_optional_device_file_never_parses_exec_out_error_text(self):
        device = Device("adb", "serial", "package")
        device.run = Mock(return_value=CompletedProcess([], 1, b"", b""))
        self.assertEqual(device.read("missing.json", optional=True), b"")
        device.run.assert_called_once_with(
            "shell", "run-as", "package", "test", "-f", "missing.json", check=False)

    def snapshots(self):
        payload = json.dumps({"session_id": "11111111-1111-4111-8111-111111111111",
                              "type": "segment", "audio_bytes": 16044}).encode()
        before = {"journal": [{"payload": payload.hex(), "signature": "fixture"}],
                  "receipts": {}, "originals": {"audio.penc": "retained-ciphertext"},
                  "statuses": {"audio": "pending"}, "activeWork": [{"id": "work", "state": 0}],
                  "work": [{"id": "work", "state": 0}]}
        after = copy.deepcopy(before)
        after.update(receipts={"1": {"id": "22222222-2222-4222-8222-222222222222",
                                    "session": "11111111-1111-4111-8111-111111111111", "sequence": 1,
                                    "sha256": hashlib.sha256(payload).hexdigest(), "bytes": 16044,
                                    "objectVersion": "version", "receivedAt": "2026-11-30T00:00:00Z"}},
                     statuses={"audio": "uploaded"}, activeWork=[], work=[{"id": "work", "state": 2}])
        return before, after

    def test_restored_work_receipts_and_originals(self):
        verify(*self.snapshots())

    def test_rejects_lost_original_or_changed_receipt_binding(self):
        for field in ("originals", "receipts"):
            before, after = self.snapshots()
            if field == "originals":
                after[field] = {}
            else:
                after[field]["1"]["sha256"] = "wrong"
            with self.assertRaises(AssertionError):
                verify(before, after)

    def test_rejects_lost_work_and_duplicate_live_jobs(self):
        for duplicate in (False, True):
            before, after = self.snapshots()
            if duplicate:
                after["activeWork"] = [{"id": "one"}, {"id": "two"}]
            else:
                after["work"] = []
            with self.assertRaises(AssertionError):
                verify(before, after)

    def test_repeated_launch_cannot_replace_durable_receipt(self):
        _, accepted = self.snapshots()
        repeated = copy.deepcopy(accepted)
        repeated["receipts"]["1"]["id"] = "33333333-3333-4333-8333-333333333333"
        with self.assertRaises(AssertionError):
            verify(accepted, repeated)


if __name__ == "__main__":
    unittest.main()
