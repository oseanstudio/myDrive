"""Measure real direct handoffs. Run with a core binary and optionally a second (older) core."""
import argparse
import json
from math import ceil
from pathlib import Path
import runpy
from statistics import median
import sys
from tempfile import TemporaryDirectory
from time import perf_counter, sleep

Device = runpy.run_path(str(Path(__file__).with_name("iroh-handoff.py")))["Device"]


def wait(device, transfer, state):
    deadline = perf_counter() + 30
    while perf_counter() < deadline:
        for item in device.call("poll")["transfers"]:
            if item["transfer_id"] == transfer and item["status"] == state:
                return item
        sleep(.01)
    raise TimeoutError(state)


def check(root, sender, recipient, budget, rounds):
    devices = []
    try:
        for binary, name in [(sender, "sender"), (recipient, "recipient")]:
            sys.argv[1] = binary
            devices.append(Device(root, name))
        a, b = devices
        a.call("pair", id=b.id, name=b.name)
        b.call("pair", id=a.id, name=a.name)
        src = root / "sample.url"
        src.write_bytes(b"[InternetShortcut]\nURL=https://example.org/\n")
        samples = []
        receipts = []
        for delay in [0] + [0, .5, 1, 1.5] * rounds:
            transfer = a.call("send", paths=[str(src)], peer=b.peer)["transfer_id"]
            wait(b, transfer, "Invited")
            sleep(delay)
            b.call("accept", id=transfer)
            start = perf_counter()
            delivered = wait(b, transfer, "Completed")
            samples.append(round(1000 * (perf_counter() - start), 2))
            wait(a, transfer, "Completed")
            receipts.append(round(1000 * (perf_counter() - start), 2))
            assert Path(delivered["link_files"][0]).read_bytes() == src.read_bytes()
        typical = median(samples[1:])
        rank = ceil(.95 * (len(samples) - 1)) - 1
        print(json.dumps(dict(cold_ms=samples[0], warm_ms=samples[1:], median_ms=typical,
                              p95_ms=sorted(samples[1:])[rank], receipt_median_ms=median(receipts[1:]),
                              receipt_p95_ms=sorted(receipts[1:])[rank])), flush=True)
        if budget is not None and typical > budget:
            raise AssertionError(f"Approval took {typical} ms (budget {budget} ms)")
        if rounds > 1:
            # A pending folder should stay quiet until approval or cancellation.
            folder = root / "project"
            folder.mkdir()
            for i in range(2500):
                (folder / f"image_{i:05d}.bin").write_bytes(i.to_bytes(4, "little"))
            transfer = a.call("send", paths=[str(folder)], peer=b.peer)["transfer_id"]
            wait(b, transfer, "Invited")
            samples = []
            for _ in range(100):
                start = perf_counter()
                snapshot = b.call("poll")
                samples.append(1000 * (perf_counter() - start))
            assert any(t["transfer_id"] == transfer and t["status"] == "Invited"
                       for t in snapshot["transfers"])
            print(json.dumps(dict(folder_poll_ms=median(samples), count=len(snapshot["transfers"]))), flush=True)
            a.call("cancel", id=transfer)
            wait(b, transfer, "Cancelled")
            assert not (b.downloads / folder.name).exists()
    finally:
        for device in devices:
            device.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("core")
    parser.add_argument("--older")
    parser.add_argument("--budget-ms", type=float)
    args = parser.parse_args()
    with TemporaryDirectory() as temp:
        check(Path(temp), args.core, args.core, args.budget_ms, 2)
    if args.older:
        for pair in ((args.core, args.older), (args.older, args.core)):
            with TemporaryDirectory() as temp:
                check(Path(temp), *pair, None, 1)
