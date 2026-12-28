"""Headless Linux receiver checks. Run with python3 tests/linux-link-receipts.py."""
import hashlib
import tempfile
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Linux"))
with patch.dict(sys.modules, {"gi": MagicMock(), "gi.repository": MagicMock()}):
    import transfer_view as receiver


class LinkReceipts(unittest.TestCase):
    def setUp(self):
        self.peer = f"{uuid4()}:{uuid4()}"
        self.status = dict(authenticated=True, iroh_id="fixture", user_id=str(uuid4()), device_id=str(uuid4()))
        self.rows = []
        self.files = {"one.url": "https://example.org/", "two.url": "https://example.org/"}
        self.read = Mock(side_effect=self.files.get)
        self.ledger = {}
        self.write = Mock(side_effect=self.ledger.__setitem__)
        mocks = patch.multiple(receiver, read_settings=self.ledger.get, save_settings=self.write, link_url=self.read)
        mocks.start()
        self.addCleanup(mocks.stop)
        # Run the real poll worker without starting GTK, opening links or connecting to a service.
        view = self.view = receiver.TransferView.__new__(receiver.TransferView)
        view.identity = ""
        view.clipboard_pending = set()
        view.catalog = lambda _: {self.peer: {"links": True}}
        view.blip = SimpleNamespace(monitor=lambda _: {"status": self.status, "transfers": self.rows})
        view.app = SimpleNamespace(preferences={}, fixture=True, work=self.work)
        self.poll()

    def work(self, lane, title, operation, callback, **kwargs):
        self.snapshot, self.urls, *_ = operation()

    def test_iroh_relay_order_survives_poll_with_held_files(self):
        self.view.blip.monitor = lambda _: dict(status=self.status, transfers=[], holding=3,
                                               relays=[self.peer, "backup"])
        self.poll()
        self.assertEqual(self.snapshot["relays"], [self.peer, "backup"])
        self.assertEqual(self.view.relay_waiting, 3)

    def poll(self):
        self.view.refresh(quiet=False)
        return [uri for _, uri, _ in self.urls]

    def receive(self, *paths):
        row = dict(transfer_id=str(uuid4()), direction="Incoming", peer=self.peer, status="Completed",
                   completed=True, link_files=list(paths), link_only=True)
        self.rows.append(row)
        return row

    def test_transient_accept_failure_only_retries_a_still_approved_invitation(self):
        self.status["native_auto_accept_disabled"] = True
        row = self.receive()
        row.update(status="Invited", completed=False)
        accept = self.view.blip.request = Mock(side_effect=[
            OSError("Disconnected"), {"phase": "receiving_confirmed"}])
        with self.assertRaises(OSError):
            self.poll()
        self.view.app.preferences["blip_open"] = False
        self.poll()
        self.assertEqual(accept.call_count, 1)
        self.view.app.preferences["blip_open"] = True
        self.poll()
        self.poll()
        self.assertEqual(accept.call_count, 2)

    def test_only_opened_downloads_are_consumed(self):
        with tempfile.TemporaryDirectory() as temp:
            temp = Path(temp).resolve()
            inbox = self.view.blip.inbox = temp / "inbox"
            inbox.mkdir()
            self.view.dismiss_incoming = Mock()
            if sys.platform == "win32":
                # The Linux parser correctly rejects drive-letter URI schemes.
                local = patch.object(receiver, "received_path", lambda item: Path(item["path"]))
                local.start()
                self.addCleanup(local.stop)
            for i, case in enumerate(("opened", "failed", "outside", "changed")):
                path = (temp if case == "outside" else inbox) / f"{i}.URL"
                path.write_bytes(b"shortcut")
                self.files[str(path)] = "https://example.org/"
                row = self.receive(str(path))
                row["received_items"] = [dict(path=str(path), name="Link.url", size=8)]
                self.poll()
                if case == "changed":
                    path.write_bytes(b"replacement")
                self.view.app.open_uri = Mock(return_value=case != "failed")
                self.view.open_received_links(self.urls)
                self.assertEqual(path.exists(), case != "opened")
                if case == "failed":
                    self.view.dismiss_incoming.assert_not_called()
                self.view.dismiss_incoming.reset_mock()

    def test_reused_path_and_partial_delivery(self):
        self.receive("one.url", "two.url", "later.url")
        self.assertEqual(self.poll(), ["https://example.org/"])
        self.assertEqual(self.write.call_count, 1)
        self.files.update({"one.url": "https://example.net/", "later.url": "https://example.com/"})
        self.read.reset_mock()
        self.assertEqual(self.poll(), ["https://example.com/"])
        self.read.assert_called_once_with("later.url")
        self.read.reset_mock()
        for _ in range(10):
            self.assertEqual(self.poll(), [])
        self.read.assert_not_called()
        self.receive("one.url")
        self.assertEqual(self.poll(), ["https://example.net/"])

    def test_legacy_claim_and_relocated_duplicate(self):
        row = self.receive("one.url")
        token = f"{self.view.identity}:open:{row['transfer_id']}:https://example.org/"
        old = hashlib.sha256(token.encode()).hexdigest()
        self.ledger["blip-receipts.json"] = [old]
        self.assertEqual(self.poll(), [])
        row["link_files"] = ["two.url"]
        self.assertEqual(self.poll(), [])
        self.read.reset_mock()
        self.assertEqual(self.poll(), [])
        self.read.assert_not_called()
        self.assertIn(old, self.ledger["blip-receipts.json"])

    def test_history_permissions_and_failed_save(self):
        self.receive("one.url")
        self.view.identity = ""
        self.assertEqual(self.poll(), [])
        row = self.receive("two.url")
        row["peer"] = f"{uuid4()}:{uuid4()}"
        self.assertEqual(self.poll(), [])
        row["peer"] = self.peer
        self.view.app.preferences["blip_open"] = False
        self.assertEqual(self.poll(), [])
        self.read.assert_not_called()
        self.view.app.preferences["blip_open"] = True
        with patch.object(receiver, "save_settings", side_effect=OSError):
            with self.assertRaises(OSError):
                self.poll()
        self.assertEqual(self.poll(), ["https://example.org/"])


if __name__ == "__main__":
    unittest.main()
