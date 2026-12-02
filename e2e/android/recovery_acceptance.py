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
COMPOSE_FILE = Path(__file__).resolve().parents[2] / "packages/penhas_native_audio/integration/compose.yml"


class AcceptanceError(RuntimeError):
    """A fixture or recovered evidence failed an acceptance requirement."""


def require(condition, message):
    if not condition:
        raise AcceptanceError(message)


def create_output(name):
    """CLI input is a label, never a filesystem destination."""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", name):
        raise ValueError("--output must be a run label (letters, digits, _ or -; maximum 64 characters)")
    return Path(tempfile.mkdtemp(prefix=f"penhas-acceptance-{name}-"))


def write_snapshot(directory, name, data):
    if name not in {"before.json", "after.json", "repeated.json", "result.json"}:
        raise ValueError("Unknown report file")
    # Never follow a substituted report symlink, including during polling.
    directory_fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW,
                     0o600, dir_fd=directory_fd)
        with os.fdopen(fd, "w") as stream:
            json.dump(data, stream, indent=2)
    finally:
        os.close(directory_fd)


def compose_fixture(value):
    candidate = Path(value).absolute()
    if candidate != COMPOSE_FILE or candidate.resolve() != COMPOSE_FILE or not candidate.is_file():
        raise ValueError("--restore-compose must select the repository's disposable integration/compose.yml")
    return COMPOSE_FILE


def verify(before, after):
    """Require immutable originals, stable receipts and a fully acknowledged chain."""
    require(before["journal"] == after["journal"], "Signed chain changed during upload recovery")
    require(before["originals"], "Fixture must contain retained original audio")
    require(before["originals"] == after["originals"], "Retained original bytes changed or disappeared")
    for sequence, receipt in before["receipts"].items():
        require(after["receipts"].get(sequence) == receipt, "Previously durable receipt changed")
    records = after["journal"]
    require(set(after["receipts"]) == {str(i) for i in range(1, len(records) + 1)}, "Incomplete receipt chain")
    for i, record in enumerate(records, 1):
        payload = bytes.fromhex(record["payload"])
        manifest = json.loads(payload)
        receipt = after["receipts"][str(i)]
        require(receipt["sequence"] == i and receipt["session"].lower() == manifest["session_id"].lower(),
                "Receipt session or sequence mismatch")
        require(receipt["sha256"] == hashlib.sha256(payload).hexdigest(), "Receipt does not bind signed record")
        uuid.UUID(receipt["id"])
        require(receipt["receivedAt"], "Receipt timestamp missing")
        if manifest["type"] == "segment":
            require(receipt["bytes"] == manifest["audio_bytes"], "Receipt audio size mismatch")
            require(receipt["objectVersion"] and receipt["objectVersion"] != "null", "Object version missing")
        else:
            require(receipt["bytes"] == len(payload) and receipt["objectVersion"] is None,
                    "Non-audio receipt mismatch")
    require(all(status == "uploaded" for status in after["statuses"].values()), "Audio confirmation not recovered")
    require(after["work"], "Restored WorkManager history missing")
    require({row["id"] for row in before["activeWork"]} <= {row["id"] for row in after["work"]},
        "Original scheduled work was lost during recovery")
    require(len(after["activeWork"]) <= 1, "Duplicate live WorkManager jobs")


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
                require(connection.execute("PRAGMA integrity_check").fetchone()[0] == "ok",
                        "WorkManager database failed integrity check")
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
            props = {key: value for line in self.read(path).decode().splitlines()
                     if "=" in line and not line.startswith("#")
                     for key, value in [line.split("=", 1)]}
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


def parse_args(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--adb", default="adb")
    parser.add_argument("--serial", required=True)
    parser.add_argument("--package", default="dev.penhas.com.br")
    parser.add_argument("--session", help="Signed session UUID; auto-select only when exactly one exists")
    parser.add_argument("--mode", choices=["preflight", "process-death", "reboot"], default="preflight")
    parser.add_argument("--output", required=True, help="Run label for a new private system-temp directory")
    parser.add_argument("--timeout", type=int, default=600)
    parser.add_argument("--reverse-port", type=int, help="Restore localhost backend forwarding after reboot")
    parser.add_argument("--kill-method", choices=["am-kill", "signal"], default="am-kill",
                        help="signal injects SIGKILL under the debug app UID, including foreground services")
    parser.add_argument("--restore-compose", type=compose_fixture,
                        help="After interruption, unpause web in this explicitly selected disposable Compose stack")
    args = parser.parse_args(argv)
    if not re.fullmatch(r"[A-Za-z0-9_.]+", args.package):
        parser.error("Invalid package")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    if args.reverse_port is not None and not 1 <= args.reverse_port <= 65535:
        parser.error("--reverse-port must be between 1 and 65535")
    return args


def select_journal(device, args):
    found = device.shell("run-as", args.package, "find", ROOT, "-name", "signed-records.json", check=False)
    paths = [p for p in found.splitlines()
             if re.fullmatch(ROOT + r"/signed/[0-9a-f]{64}/[0-9a-fA-F-]{36}/signed-records.json", p)]
    if args.session:
        session = str(uuid.UUID(args.session))
        paths = [p for p in paths if p.split("/")[-2].lower() == session]
    require(len(paths) == 1,
            "Prepare an authenticated native-audio test build with one stopped, pending signed recording, "
            "or select its UUID with --session. No unique signed fixture found.")
    return paths[0]


def interrupt(device, args, report):
    boot = device.shell("cat", "/proc/sys/kernel/random/boot_id")
    device.shell("input", "keyevent", "KEYCODE_HOME")
    if args.mode == "process-death":
        pid = device.shell("pidof", args.package, check=False)
        require(pid, "App must be running before process-death test")
        if args.kill_method == "signal":
            for process in pid.split():
                require(re.fullmatch(r"\d+", process, flags=re.ASCII), "Invalid process ID")
                device.shell("run-as", args.package, "kill", "-9", process)
        else:
            device.shell("am", "kill", args.package)
        report["killMethod"] = args.kill_method
        require(not set(pid.split()) & set(device.shell("pidof", args.package, check=False).split()),
                "Kill did not terminate the process; stop capture and background the app first")
        report["terminatedPids"] = pid
        return
    device.run("reboot")
    device.run("wait-for-device")
    deadline = time.monotonic() + args.timeout
    while device.shell("getprop", "sys.boot_completed") != "1":
        if time.monotonic() > deadline:
            raise RuntimeError("Boot incomplete; unlock the test device and rerun")
        time.sleep(2)
    require(device.shell("cat", "/proc/sys/kernel/random/boot_id") != boot, "Reboot not observed")


def wait_for_recovery(device, args, output, session, journal_path, before):
    deadline = time.monotonic() + args.timeout
    last_error = "No acknowledgement observed"
    while time.monotonic() < deadline:
        after = device.snapshot(session, journal_path)
        write_snapshot(output, "after.json", after)
        try:
            verify(before, after)
            return after
        except AcceptanceError as error:
            last_error = str(error)
            time.sleep(3)
    raise RuntimeError(f"Recovery timed out: {last_error}")


def run_acceptance(args, output, report):
    device = Device(args.adb, args.serial, args.package)
    device.run("get-state")
    journal_path = select_journal(device, args)
    session = journal_path.split("/")[-2]
    report["session"] = session
    before = device.snapshot(session, journal_path)
    require(before["originals"], "No retained audio in fixture")
    require(len(before["receipts"]) < len(before["journal"]), "Fixture already synchronized")
    require(len(before["activeWork"]) == 1, "Expected one pending/running WorkManager request")
    write_snapshot(output, "before.json", before)
    if args.mode == "preflight":
        report["result"] = "ready"
        return
    interrupt(device, args, report)
    if args.reverse_port:
        device.run("reverse", f"tcp:{args.reverse_port}", f"tcp:{args.reverse_port}")
    if args.restore_compose:
        subprocess.run(["docker", "compose", "-f", str(COMPOSE_FILE), "unpause", "web"],
                       check=True, timeout=60)
    # Explicit relaunch is part of this scenario, not unattended boot recovery.
    device.shell("monkey", "-p", args.package, "-c", "android.intent.category.LAUNCHER", "1")
    after = wait_for_recovery(device, args, output, session, journal_path, before)
    device.shell("monkey", "-p", args.package, "-c", "android.intent.category.LAUNCHER", "1")
    repeated = device.snapshot(session, journal_path)
    verify(after, repeated)
    write_snapshot(output, "repeated.json", repeated)
    report["result"] = "passed"
    report["scope"] = "Local durable receipts, WorkManager uniqueness, retained ciphertext; not offline signature verification"


def main():
    args = parse_args()
    os.umask(0o077)
    output = create_output(args.output)
    report = {"mode": args.mode, "serial": args.serial, "result": "blocked", "output": str(output)}
    try:
        run_acceptance(args, output, report)
    except (RuntimeError, OSError, ValueError, KeyError, sqlite3.Error, subprocess.SubprocessError) as error:
        report["error"] = str(error)
        raise SystemExit(str(error))
    finally:
        write_snapshot(output, "result.json", report)
        print(json.dumps(report))


if __name__ == "__main__":
    main()
