"""Offline guards for the Mac release fallback. No credentials, SSH session or uploads."""
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch

release = runpy.run_path(str(Path(__file__).resolve().parents[1] / "tools/release-desktop.py"))


class Fallback(unittest.TestCase):
    def test_capacity_never_hides_compilation_failure(self):
        capacity = release["capacity_only"]
        self.assertTrue(capacity({"runner_name": "", "status": "queued", "steps": []}))
        self.assertFalse(capacity({"runner_name": "mac", "status": "completed",
                                   "steps": [{"name": "Typecheck", "conclusion": "failure"}]}))
        with patch.dict(capacity.__globals__, {"api": lambda _: [{"message": "User cancelled"}]}):
            self.assertFalse(capacity({"id": 1, "status": "completed", "steps": []}))
        with patch.dict(capacity.__globals__, {"api": lambda _: [{"message": "capacity constraints"}]}):
            self.assertTrue(capacity({"id": 1, "status": "completed", "steps": []}))

    def test_tampered_download_never_passes(self):
        import hashlib
        with tempfile.TemporaryDirectory() as d:
            dest = Path(d)
            data = b"test package"
            checksum = hashlib.sha256(data).hexdigest()
            for name in release["PACKAGES"]:
                (dest / name).write_bytes(data)
                (dest / (name + ".sha256")).write_text(checksum + "  " + name)
            files = release["files_at"](dest)
            self.assertEqual(len(files), 6)
            (dest / release["MAC"]).write_bytes(b"changed")
            with self.assertRaisesRegex(RuntimeError, "Checksum"):
                release["files_at"](dest)

    def test_release_commit_and_file_set_must_match(self):
        files = {"installer": "sha256:stub"}
        asset = {"name": "installer", "digest": files["installer"], "state": "uploaded"}
        draft = {"target_commitish": "correct", "assets": [asset]}
        verify = release["verify"]
        verify(draft, "correct", files)
        with self.assertRaises(RuntimeError):
            verify(draft, "wrong", files)
        for values in ([], [asset, asset], [dict(asset, digest="different")], [dict(asset, state="new")]):
            with self.assertRaises(RuntimeError):
                verify(dict(draft, assets=values), "correct", files)


if __name__ == "__main__":
    unittest.main()
