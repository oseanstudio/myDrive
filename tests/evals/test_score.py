"""Ensure the baseline cannot earn credit from unrelated failures."""
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

import score


class Scoring(unittest.TestCase):
    def test_wrong_assertion_is_an_error_even_in_baseline_mode(self):
        case = next(c for c in score.CASES if c["id"] == "approval-latency")
        result = subprocess.CompletedProcess([], 1, stderr="AssertionError: incorrect file contents")
        with patch.object(score.subprocess, "run", return_value=result):
            with self.assertRaisesRegex(RuntimeError, "incorrect file contents"):
                score.evaluate(case, True, Path("unused"), None)

    def test_another_case_or_teardown_error_is_not_reproduction(self):
        case = next(c for c in score.CASES if c["id"] == "retry-approved-invitation")
        report = "FAIL: {} (LinkReceipts)\nAssertionError: 1 != 2\nFAILED (failures=1)"
        self.assertTrue(score.reproduced(case, report.format(case["case"])))
        self.assertFalse(score.reproduced(case, report.format("test_something_else")))
        self.assertFalse(score.reproduced(case, report.format(case["case"]) + "\nERROR"))

    def test_full_score_requires_peer_tests(self):
        with patch.object(score.sys, "argv", ["score.py"]), patch.object(score.sys, "stderr"):
            with self.assertRaises(SystemExit) as stopped:
                score.main()
        self.assertEqual(stopped.exception.code, 2)


if __name__ == "__main__":
    unittest.main()
