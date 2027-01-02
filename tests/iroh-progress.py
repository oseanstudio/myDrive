"""Check progress and mid-stream cancellation with two disposable Iroh devices."""
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
from time import monotonic, sleep

Device = runpy.run_path(str(Path(__file__).with_name("iroh-handoff.py")))["Device"]


def moving(device, transfer, size):
    deadline = monotonic() + 30
    while monotonic() < deadline:
        item = next(t for t in device.call("poll")["transfers"] if t["transfer_id"] == transfer)
        assert item["total_bytes"] == size and item["status"] not in ("Failed", "Completed"), item["status"]
        if item["status"] == "Active" and 0 < item["progress"] < size:
            return item["progress"]
        sleep(.005)
    raise TimeoutError(device.name)


with TemporaryDirectory() as directory:
    root = Path(directory)
    src = root / "large.bin"
    size = 64 * 1024 * 1024
    with src.open("wb") as stream:
        stream.truncate(size)
    a, b = Device(root, "sender"), Device(root, "recipient")
    try:
        a.call("pair", id=b.id, name=b.name)
        b.call("pair", id=a.id, name=a.name)
        for side in (a, b):
            transfer = a.call("send", paths=[str(src)], peer=b.peer)["transfer_id"]
            b.wait(transfer, "Invited")
            b.call("accept", id=transfer)
            sent = moving(a, transfer, size)
            received = moving(b, transfer, size)
            side.call("cancel", id=transfer)
            for device in (a, b):
                assert device.wait(transfer, "Cancelled")["dismissed"]
            assert not (b.downloads / src.name).exists()
            print(f"{side.name} cancelled, sent={sent}, received={received}", flush=True)
        src.write_bytes(b"after cancellation")
        transfer = a.call("send", paths=[str(src)], peer=b.peer)["transfer_id"]
        b.wait(transfer, "Invited")
        b.call("accept", id=transfer)
        for device in (a, b):
            item = device.wait(transfer, "Completed")
            assert item["progress"] == item["total_bytes"] == src.stat().st_size
        assert (b.downloads / src.name).read_bytes() == src.read_bytes()
        print("Next transfer completed on both devices", flush=True)
    finally:
        a.stop()
        b.stop()
