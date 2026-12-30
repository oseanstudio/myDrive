"""Exercise pairing requests between disposable Iroh profiles."""

from pathlib import Path
import runpy
import sys
from tempfile import TemporaryDirectory
from time import monotonic, sleep

Device = runpy.run_path(str(Path(__file__).with_name("iroh-handoff.py")))["Device"]


def wait_for(device, test, label):
    end = monotonic() + 35
    while monotonic() < end:
        result = test(device.call("poll"))
        if result:
            return result
        sleep(.1)
    raise TimeoutError(label)


def incoming(device, peer):
    return wait_for(device, lambda state: next(
        (row for row in state["pair_requests"] if row["peer"] == peer and row["direction"] == "Incoming"), None),
        "incoming pairing request")


def not_paired(device, other):
    assert not any(row["peer"] == other.peer for row in device.call("poll")["devices"])


def reject(device, action, expected, **fields):
    try:
        device.call(action, **fields)
    except AssertionError as error:
        assert expected in str(error), error
    else:
        raise AssertionError(f"{action} unexpectedly succeeded")


def run(root):
    devices = []
    try:
        for name in ("sender", "recipient", "decliner", "cancelled"):
            devices.append(Device(root, name))
        sender, recipient, decliner, cancelled = devices
        payload = root / "sample.url"
        payload.write_bytes(b"[InternetShortcut]\nURL=https://example.org/\n")

        sender.call("pair.request", id=recipient.id, name=recipient.name)
        request = incoming(recipient, sender.peer)
        not_paired(sender, recipient)
        not_paired(recipient, sender)
        reject(sender, "send", "Pair the destination first", peer=recipient.peer, paths=[str(payload)])
        reject(recipient, "pair.accept", "expired", peer=sender.peer, id=decliner.id[:32])
        assert sender.call("pair.request", id=recipient.id, name=recipient.name)["pair_requests"][0]["id"] == request["id"]

        sender.stop()
        recipient.stop()
        recipient.start()
        assert incoming(recipient, sender.peer)["id"] == request["id"]
        accepted = recipient.call("pair.accept", peer=sender.peer, id=request["id"])
        assert accepted["device"]["peer"] == sender.peer
        sender.start()
        wait_for(sender, lambda state: any(d["peer"] == recipient.peer for d in state["devices"]), "accepted pairing")
        assert not sender.call("poll")["pair_requests"]
        for source, destination in ((sender, recipient), (recipient, sender)):
            transfer = source.call("send", peer=destination.peer, paths=[str(payload)])["transfer_id"]
            destination.wait(transfer, "Invited")
            destination.call("accept", id=transfer)
            delivered = destination.wait(transfer, "Completed")
            source.wait(transfer, "Completed")
            assert Path(delivered["link_files"][0]).read_bytes() == payload.read_bytes()

        sender.call("pair.request", id=decliner.id, name=decliner.name)
        request = incoming(decliner, sender.peer)
        decliner.call("pair.decline", peer=sender.peer, id=request["id"])
        wait_for(sender, lambda state: any(r["peer"] == decliner.peer and r["status"] == "Declined"
                                           for r in state["pair_requests"]), "declined pairing")
        not_paired(decliner, sender)
        not_paired(sender, decliner)

        sender.call("pair.request", id=cancelled.id, name=cancelled.name)
        request = incoming(cancelled, sender.peer)
        sender.call("pair.cancel", peer=cancelled.peer, id=request["id"])
        wait_for(cancelled, lambda state: not state["pair_requests"], "withdrawn pairing")
        reject(cancelled, "pair.accept", "expired", peer=sender.peer, id=request["id"])
        not_paired(cancelled, sender)
        not_paired(sender, cancelled)
        wait_for(sender, lambda state: not any(r["peer"] == cancelled.peer for r in state["pair_requests"]),
                 "withdrawal acknowledged")
        sender.call("pair.request", id=cancelled.id, name=cancelled.name)
        assert incoming(cancelled, sender.peer)["id"] != request["id"]
        print("Pairing approval, restart, refusal, withdrawal, retry and direct file transfer passed.")
    finally:
        for device in devices:
            device.stop()


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python tests/iroh-pairing.py /path/to/mydrive-core")
    with TemporaryDirectory() as directory:
        run(Path(directory))
