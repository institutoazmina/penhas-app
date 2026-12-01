#!/usr/bin/env python3
"""Host-driven acceptance for a prepared, stopped, pending signed test session."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import tempfile
import time
import uuid

ROOT = "no_backup/penhas-evidence"


def verify(before, after):
    """Require immutable originals, stable receipts and a fully acknowledged chain."""
    assert before["journal"] == after["journal"], "Signed chain changed during upload recovery"
    assert before["originals"], "Fixture must contain retained original audio"
    assert before["originals"] == after["originals"], "Retained original bytes changed or disappeared"
    for sequence, receipt in before["receipts"].items():
        assert after["receipts"].get(sequence) == receipt, "Previously durable receipt changed"
    records = after["journal"]
    assert set(after["receipts"]) == {str(i) for i in range(1, len(records) + 1)}, "Incomplete receipt chain"
    for i, record in enumerate(records, 1):
        payload = bytes.fromhex(record["payload"])
        manifest = json.loads(payload)
        receipt = after["receipts"][str(i)]
        assert receipt["sequence"] == i and receipt["session"].lower() == manifest["session_id"].lower()
        assert receipt["sha256"] == hashlib.sha256(payload).hexdigest(), "Receipt does not bind signed record"
        uuid.UUID(receipt["id"])
        assert receipt["receivedAt"]
        if manifest["type"] == "segment":
            assert receipt["bytes"] == manifest["audio_bytes"]
            assert receipt["objectVersion"] and receipt["objectVersion"] != "null"
        else:
            assert receipt["bytes"] == len(payload) and receipt["objectVersion"] is None
    assert all(status == "uploaded" for status in after["statuses"].values()), "Audio confirmation not recovered"
    assert after["work"], "Restored WorkManager history missing"
    assert {row["id"] for row in before["activeWork"]} <= {row["id"] for row in after["work"]}, (
        "Original scheduled work was lost during recovery")
    assert len(after["activeWork"]) <= 1, "Duplicate live WorkManager jobs"


class Device:
    def __init__(self, adb, serial, package):
        self.adb, self.serial, self.package = adb, serial, package

    def run(self, *args, check=True):
        result = subprocess.run([self.adb, "-s", self.serial, *args], capture_output=True, timeout=90)
        if check and result.returncode:
            raise RuntimeError(result.stderr.decode(errors="replace") or result.stdout.decode(errors="replace"))
        return result

    def shell(self, *args, check=True):
        return self.run("shell", *args, check=check).stdout.decode().strip()

    def read(self, path, optional=False):
        # exec-out does not reliably propagate the remote command's exit status.
        exists = self.run("shell", "run-as", self.package, "test", "-f", path, check=False)
        if exists.returncode:
            if optional:
                return b""
            raise RuntimeError(f"Required device file missing: {path}")
        result = self.run("exec-out", "run-as", self.package, "cat", path, check=not optional)
        return result.stdout if result.returncode == 0 else b""

    def work(self, session):
        # Reject a changing copy instead of treating a torn live DB as evidence.
        names = ["androidx.work.workdb", "androidx.work.workdb-wal"]
        for _ in range(3):
            first = [self.read("no_backup/" + name, optional=True) for name in names]
            second = [self.read("no_backup/" + name, optional=True) for name in names]
            if first == second and first[0]:
                break
        else:
            raise RuntimeError("WorkManager database missing or changing; retry the acceptance run")
        with tempfile.TemporaryDirectory() as directory:
            for name, data in zip(names, first):
                if data:
                    Path(directory, name).write_bytes(data)
            with sqlite3.connect(str(Path(directory, names[0]))) as connection:
                assert connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
                rows = connection.execute(
                    "SELECT w.id,w.state FROM WorkSpec w JOIN WorkName n ON n.work_spec_id=w.id WHERE n.name=?",
                    ("penhas-evidence-signed:" + session,),
                ).fetchall()
        return [{"id": row[0], "state": row[1]} for row in rows]

    def snapshot(self, session, journal_path):
        records = json.loads(self.read(journal_path))
        directory = journal_path.rsplit("/", 1)[0]
        receipts = {}
        for i in range(1, len(records) + 1):
            data = self.read(f"{directory}/delivery-{i}.json", optional=True)
            if data:
                receipts[str(i)] = json.loads(data)
        originals, statuses = {}, {}
        metadata_files = self.shell("run-as", self.package, "find", ROOT, "-name", "metadata.properties").splitlines()
        for path in metadata_files:
            props = dict(line.split("=", 1) for line in self.read(path).decode().splitlines()
                         if "=" in line and not line.startswith("#"))
            if props.get("session", "").lower() != session.lower():
                continue
            directory = path.rsplit("/", 1)[0]
            audio = directory + ("/audio.penc" if props.get("encrypted") == "true" else "/audio.wav")
            originals[audio] = self.shell("run-as", self.package, "sha256sum", audio).split()[0]
            statuses[directory] = props["status"]
        work = self.work(session)
        return {"journal": records, "receipts": receipts, "originals": originals,
                "statuses": statuses, "work": work,
                "activeWork": [row for row in work if row["state"] in (0, 1, 4)]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial", required=True)
    parser.add_argument("--package", default="dev.penhas.com.br")
    parser.add_argument("--session", help="Signed session UUID; auto-select only when exactly one exists")
    parser.add_argument("--mode", choices=["preflight", "process-death", "reboot"], default="preflight")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--timeout", type=int, default=600)
    parser.add_argument("--reverse-port", type=int, help="Restore localhost backend forwarding after reboot")
    parser.add_argument("--kill-method", choices=["am-kill", "signal"], default="am-kill",
                        help="signal injects SIGKILL under the debug app UID, including foreground services")
    parser.add_argument("--restore-compose", type=Path,
                        help="After interruption, unpause web in this explicitly selected disposable Compose stack")
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9_.]+", args.package):
        parser.error("Invalid package")
    os.umask(0o077)
    args.output.mkdir(parents=True, exist_ok=True)
    report = {"mode": args.mode, "serial": args.serial, "result": "blocked"}
    try:
        device = Device(args.adb, args.serial, args.package)
        device.run("get-state")
        found = device.shell("run-as", args.package, "find", ROOT, "-name", "signed-records.json", check=False)
        paths = [p for p in found.splitlines()
                 if re.fullmatch(ROOT + r"/signed/[0-9a-f]{64}/[0-9a-fA-F-]{36}/signed-records.json", p)]
        if args.session:
            session = str(uuid.UUID(args.session))
            paths = [p for p in paths if p.split("/")[-2].lower() == session]
        if len(paths) != 1:
            raise RuntimeError("Prepare an authenticated native-audio test build with one stopped, pending signed recording, "
                               "or select its UUID with --session. No unique signed fixture found.")
        journal_path = paths[0]
        session = journal_path.split("/")[-2]
        report["session"] = session
        before = device.snapshot(session, journal_path)
        assert before["originals"], "No retained audio in fixture"
        assert len(before["receipts"]) < len(before["journal"]), "Fixture already synchronized"
        assert len(before["activeWork"]) == 1, "Expected one pending/running WorkManager request"
        Path(args.output, "before.json").write_text(json.dumps(before, indent=2))
        if args.mode == "preflight":
            report["result"] = "ready"
            return
        boot = device.shell("cat", "/proc/sys/kernel/random/boot_id")
        device.shell("input", "keyevent", "KEYCODE_HOME")
        if args.mode == "process-death":
            pid = device.shell("pidof", args.package, check=False)
            assert pid, "App must be running before process-death test"
            if args.kill_method == "signal":
                for process in pid.split():
                    assert process.isdigit()
                    device.shell("run-as", args.package, "kill", "-9", process)
            else:
                device.shell("am", "kill", args.package)
            report["killMethod"] = args.kill_method
            assert not set(pid.split()) & set(device.shell("pidof", args.package, check=False).split()), (
                "am kill did not terminate the process; stop capture and background the app first")
            report["terminatedPids"] = pid
        else:
            device.run("reboot")
            device.run("wait-for-device")
            deadline = time.monotonic() + args.timeout
            while device.shell("getprop", "sys.boot_completed") != "1":
                if time.monotonic() > deadline:
                    raise RuntimeError("Boot incomplete; unlock the test device and rerun")
                time.sleep(2)
            assert device.shell("cat", "/proc/sys/kernel/random/boot_id") != boot, "Reboot not observed"
        if args.reverse_port:
            device.run("reverse", f"tcp:{args.reverse_port}", f"tcp:{args.reverse_port}")
        if args.restore_compose:
            subprocess.run(["docker", "compose", "-f", str(args.restore_compose), "unpause", "web"],
                           check=True, timeout=60)
        # Explicit relaunch is part of this scenario; this does not certify
        # unattended boot scheduling or force-stop recovery.
        device.shell("monkey", "-p", args.package, "-c", "android.intent.category.LAUNCHER", "1")
        deadline = time.monotonic() + args.timeout
        last_error = "No acknowledgement observed"
        while time.monotonic() < deadline:
            after = device.snapshot(session, journal_path)
            Path(args.output, "after.json").write_text(json.dumps(after, indent=2))
            try:
                verify(before, after)
                break
            except AssertionError as error:
                last_error = str(error)
                time.sleep(3)
        else:
            raise RuntimeError(f"Recovery timed out: {last_error}")
        # Another launch must not manufacture a different receipt or live job.
        device.shell("monkey", "-p", args.package, "-c", "android.intent.category.LAUNCHER", "1")
        repeated = device.snapshot(session, journal_path)
        verify(after, repeated)
        Path(args.output, "repeated.json").write_text(json.dumps(repeated, indent=2))
        report["result"] = "passed"
        report["scope"] = "Local durable receipts, WorkManager uniqueness, retained ciphertext; not offline signature verification"
    except (AssertionError, RuntimeError, OSError, ValueError, sqlite3.Error, subprocess.TimeoutExpired) as error:
        report["error"] = str(error)
        raise SystemExit(str(error))
    finally:
        Path(args.output, "result.json").write_text(json.dumps(report, indent=2))
        print(json.dumps(report))


if __name__ == "__main__":
    main()
