"""Run with a core binary and optionally --failover and --recovery. Uses disposable Iroh peers."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

if not __debug__:
    raise RuntimeError("Iroh checks require Python assertions. Disable -O and PYTHONOPTIMIZE.")


class Device:
    def __init__(self, root, name):
        self.name = name
        self.profile = root / name
        self.downloads = root / (name + "-downloads")
        self.start()
        status = self.call("poll")["status"]
        self.id = status["iroh_id"]
        self.peer = status["user_id"] + ":" + status["device_id"]

    def start(self):
        self.proc = subprocess.Popen(
            [sys.argv[1], "--iroh-engine", self.profile, self.downloads],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf8")

    def call(self, action, **args):
        self.proc.stdin.write(json.dumps(dict(action=action, **args)) + "\n")
        self.proc.stdin.flush()
        result = json.loads(self.proc.stdout.readline())
        assert result["ok"], result.get("error")
        return result

    def stop(self):
        if self.proc.poll() is None:
            self.proc.stdin.close()
            self.proc.wait(12)
        self.proc.stdout.close()

    def wait(self, transfer, status):
        end = time.monotonic() + 75
        while time.monotonic() < end:
            for item in self.call("poll")["transfers"]:
                if item["transfer_id"] == transfer and item["status"] == status:
                    return item
            time.sleep(0.4)
        raise TimeoutError(f"{self.name} did not reach {status}")


def check_damaged_record(device, transfer, healthy=None):
    # The device is stopped. Leave any stored payload in place while its record
    # is unreadable, then restore the exact bytes before resuming delivery.
    record = device.profile / transfer.replace("-", "") / "record"
    original = record.read_bytes()
    payload = record.with_name("0")
    contents = payload.read_bytes() if payload.exists() else None
    record.write_bytes(b"{")
    device.start()
    try:
        snapshot = device.call("poll")
        assert snapshot["status"]["iroh_id"] == device.id
        assert snapshot["recovery_count"] == 1
        assert snapshot["holding"] == 0
        jobs = {item["transfer_id"]: item["status"] for item in snapshot["transfers"]}
        assert transfer not in jobs
        if healthy:
            assert jobs[healthy[0]] == healthy[1]
    finally:
        device.stop()
    assert record.read_bytes() == b"{"
    if contents is not None:
        assert payload.read_bytes() == contents
    record.write_bytes(original)


def run(root):
    a, b, relay = devices = [Device(root, name) for name in ("sender", "recipient", "relay")]
    try:
        primary = None
        if "--failover" in sys.argv[2:]:
            primary = Device(root, "primary")
            devices.append(primary)
            primary.call("host", enabled=True)
        for device in devices:
            for other in devices:
                if device != other:
                    device.call("pair", name=other.name, id=other.id)
        file = root / "sample.url"
        file.write_text("[InternetShortcut]\nURL=https://example.org/")
        cancelled = a.call("send", peer=b.peer, paths=[str(file)])["transfer_id"]
        b.wait(cancelled, "Invited")
        a.call("cancel", id=cancelled)
        b.wait(cancelled, "Cancelled")
        assert not b.downloads.exists()
        print("Invitation withdrawn without publishing files", flush=True)

        if primary:
            for end in (a, b):
                end.call("relay", id=primary.id, enabled=True)
            primary.stop()
        for end in (a, b):
            end.call("relay", id=relay.id, enabled=True)
        relay.call("host", enabled=True)
        b.stop()
        started = time.monotonic()
        transfer = a.call("send", peer=b.peer, paths=[str(file)])["transfer_id"]
        file.unlink()
        stored = a.wait(transfer, "Paused")
        assert stored["via"] == relay.peer
        elapsed = time.monotonic() - started
        print(f"Relay confirmed storage in {elapsed:.3f}s", flush=True)
        if "--budget" in sys.argv[2:]:
            limit = float(sys.argv[sys.argv.index("--budget") + 1])
            assert elapsed <= limit, f"Relay storage took {elapsed:.3f}s, budget {limit}s"
        assert relay.call("poll")["holding"] == 1
        payload = relay.profile / transfer.replace("-", "") / "0"
        assert payload.is_file()
        a.stop()
        relay.stop()
        if "--recovery" in sys.argv[2:]:
            check_damaged_record(relay, transfer)
        relay.start()
        b.start()
        invitation = b.wait(transfer, "Invited")
        assert invitation["peer"] == a.peer and invitation["link_only"]
        assert not b.downloads.exists()
        assert payload.is_file()
        assert b.wait(cancelled, "Cancelled")["dismissed"]
        b.downloads.mkdir()
        existing = b.downloads / file.name
        existing.write_text("unrelated")
        b.call("accept", id=transfer)
        item = b.wait(transfer, "Completed")
        assert len(item["link_files"]) == 1
        assert Path(item["link_files"][0]).read_text().endswith("https://example.org/")
        a.start()
        a.wait(transfer, "Completed")
        assert relay.call("poll")["holding"] == 0
        for device in devices:
            assert not (device.profile / transfer.replace("-", "") / "0").exists()
        assert existing.read_text() == "unrelated"
        assert len(list(b.downloads.iterdir())) == 2
        if "--recovery" in sys.argv[2:]:
            b.stop()
            check_damaged_record(b, transfer, (cancelled, "Cancelled"))
            check_damaged_record(b, cancelled, (transfer, "Completed"))
            b.start()
            assert b.call("poll")["recovery_count"] == 0
            assert b.wait(cancelled, "Cancelled")["dismissed"]
            b.wait(transfer, "Completed")
            assert len(list(b.downloads.iterdir())) == 2
            print("Stored, completed and cancelled records recovered without replay")
        print("Offline handoff, restart, approval, delivery receipt and cleanup passed")
    finally:
        for device in devices:
            device.stop()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder:
        run(Path(folder))
