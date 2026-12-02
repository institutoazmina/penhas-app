import copy
import hashlib
import json
import unittest
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest.mock import Mock
from subprocess import CompletedProcess

from recovery_acceptance import AcceptanceError, Device, verify
import recovery_acceptance as recovery


class RecoveryAcceptanceTests(unittest.TestCase):
    def test_signal_kill_rejects_non_ascii_pid(self):
        args = recovery.parse_args(["--serial", "test", "--output", "test",
                                    "--mode", "process-death", "--kill-method", "signal"])
        for pid in ("١٢٣", "-1", "123;id"):
            device = Mock()
            device.shell.side_effect = ["boot", "", pid]
            with self.subTest(pid=pid), self.assertRaisesRegex(AcceptanceError, "Invalid process ID"):
                recovery.interrupt(device, args, {})
            self.assertEqual(device.shell.call_count, 3)

    def test_validation_is_not_disabled_by_python_optimization(self):
        result = subprocess.run(
            [sys.executable, "-O", "-c",
             "from recovery_acceptance import verify; "
             "verify({'journal': []}, {'journal': [1]})"],
            cwd=Path(__file__).parent, capture_output=True, text=True)
        self.assertIn("Signed chain changed", result.stderr)

    def test_output_names_cannot_select_external_paths(self):
        for name in ("../escape", "/tmp/escape", "a/b", ".", "--output", ""):
            with self.subTest(name=name), self.assertRaises(ValueError):
                recovery.create_output(name)

    def test_output_is_private_unique_and_does_not_follow_report_symlinks(self):
        with tempfile.TemporaryDirectory() as directory:
            with unittest.mock.patch.object(recovery.tempfile, "tempdir", directory):
                first = recovery.create_output("preflight")
                second = recovery.create_output("preflight")
            self.assertNotEqual(first, second)
            self.assertEqual(first.stat().st_mode & 0o777, 0o700)
            victim = Path(directory, "victim")
            victim.write_text("retained")
            (first / "result.json").symlink_to(victim)
            with self.assertRaises(OSError):
                recovery.write_snapshot(first, "result.json", {"result": "blocked"})
            self.assertEqual(victim.read_text(), "retained")

    def test_compose_selection_is_limited_to_disposable_fixture(self):
        for value in ("--project-directory=/tmp", "/tmp/compose.yml", "../compose.yml"):
            with self.subTest(value=value), self.assertRaises(ValueError):
                recovery.compose_fixture(value)
        self.assertEqual(recovery.compose_fixture(str(recovery.COMPOSE_FILE)),
                         recovery.COMPOSE_FILE)
        with tempfile.TemporaryDirectory() as directory:
            alias = Path(directory, "compose.yml")
            alias.symlink_to(recovery.COMPOSE_FILE)
            with self.assertRaises(ValueError):
                recovery.compose_fixture(str(alias))

    def test_preflight_and_process_death_keep_evidence_and_relaunch_checks(self):
        before, after = self.snapshots()
        journal = recovery.ROOT + "/signed/" + "a" * 64 + "/11111111-1111-4111-8111-111111111111/signed-records.json"
        for mode in ("preflight", "process-death"):
            args = recovery.parse_args(["--serial", "test", "--output", "test", "--mode", mode,
                                        "--restore-compose", str(recovery.COMPOSE_FILE)])
            device = Mock()
            device.snapshot.side_effect = [before, after, after]
            device.shell.side_effect = [journal, "boot", "", "123", "", "", "", ""]
            report = {}
            with tempfile.TemporaryDirectory() as output, \
                    unittest.mock.patch.object(recovery, "Device", return_value=device), \
                    unittest.mock.patch.object(recovery.subprocess, "run") as command:
                recovery.run_acceptance(args, Path(output), report)
                self.assertEqual(json.loads(Path(output, "before.json").read_text()), before)
                if mode == "preflight":
                    self.assertEqual(report["result"], "ready")
                    command.assert_not_called()
                else:
                    self.assertEqual(report["result"], "passed")
                    self.assertEqual(json.loads(Path(output, "repeated.json").read_text()), after)
                    command.assert_called_once_with(
                        ["docker", "compose", "-f", str(recovery.COMPOSE_FILE), "unpause", "web"],
                        check=True, timeout=60)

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
            with self.assertRaises(AcceptanceError):
                verify(before, after)

    def test_rejects_lost_work_and_duplicate_live_jobs(self):
        for duplicate in (False, True):
            before, after = self.snapshots()
            if duplicate:
                after["activeWork"] = [{"id": "one"}, {"id": "two"}]
            else:
                after["work"] = []
            with self.assertRaises(AcceptanceError):
                verify(before, after)

    def test_repeated_launch_cannot_replace_durable_receipt(self):
        _, accepted = self.snapshots()
        repeated = copy.deepcopy(accepted)
        repeated["receipts"]["1"]["id"] = "33333333-3333-4333-8333-333333333333"
        with self.assertRaises(AcceptanceError):
            verify(accepted, repeated)


if __name__ == "__main__":
    unittest.main()
