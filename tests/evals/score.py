"""Score the current tests against pre-fix sources or the current checkout without changing branches."""
import argparse
import json
from pathlib import Path
import shutil
import statistics
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

ROOT = Path(__file__).resolve().parents[2]
CASES = json.loads(Path(__file__).with_name("tasks.json").read_text())


def reproduced(case, stderr):
    # A setup failure, timeout or unrelated assertion is never a baseline hit.
    if not any(line.startswith(case["failure"]) for line in stderr.splitlines()):
        return False
    if case["suite"] == "linux":
        return ("FAIL: " + case["case"] + " " in stderr and
                stderr.rstrip().endswith("FAILED (failures=1)"))
    if case["suite"] == "iroh-recovery":
        return ("check_damaged_record(relay, transfer)" in stderr and
                "JSONDecodeError: Expecting value" in stderr)
    return case["suite"] == "iroh"


def evaluate(case, baseline, core, work):
    tests = ROOT / "tests"
    if case["suite"] == "linux":
        # Use the same oracle in both runs. Only the implementation under test changes.
        test = tests / "linux-link-receipts.py"
        if baseline:
            (work / "tests").mkdir()
            (work / "Linux").mkdir()
            shutil.copyfile(test, work / "tests" / test.name)
            test = work / "tests" / test.name
            for path in (ROOT / "Linux").glob("*.py"):
                shutil.copyfile(path, work / "Linux" / path.name)
            old = subprocess.check_output(["git", "show", case["start"] + ":Linux/transfer_view.py"], cwd=ROOT)
            (work / "Linux" / "transfer_view.py").write_bytes(old)
        command = [sys.executable, "-B", str(test), "LinkReceipts." + case["case"]]
    elif case["suite"] == "iroh":
        command = [sys.executable, "-B", str(tests / "iroh-approval.py"), str(core),
                   "--budget-ms", str(case["budget_ms"])]
    elif case["suite"] == "iroh-recovery":
        command = [sys.executable, "-B", str(tests / "iroh-handoff.py"), str(core),
                   "--failover", "--recovery"]
    else:
        raise ValueError("Unknown evaluation suite " + case["suite"])
    start = time.perf_counter()
    result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=150)
    elapsed = time.perf_counter() - start
    if result.returncode and not (baseline and reproduced(case, result.stderr)):
        raise RuntimeError(f"{case['id']} failed unexpectedly\n{result.stderr[-1500:]}")
    return result.returncode == 0, elapsed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", action="store_true")
    parser.add_argument("--core", type=Path, help="Engine built at de70d24 for baseline, otherwise candidate")
    parser.add_argument("--repeat", type=int, default=1)
    parser.add_argument("--linux-only", action="store_true", help="Explicitly skip real peer tests")
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be positive")
    if args.linux_only == bool(args.core):
        parser.error("provide --core PATH for the full score or choose --linux-only")
    passed = total = 0
    for case in CASES:
        if case["suite"] != "linux" and args.linux_only:
            print("SKIP", case["id"], "(supply --core)")
            continue
        timings = []
        hits = 0
        for _ in range(args.repeat):
            with TemporaryDirectory() as tmp:
                ok, elapsed = evaluate(case, args.baseline, args.core.resolve() if args.core else None, Path(tmp))
            hits += int(ok)
            timings.append(elapsed)
        passed += hits
        total += args.repeat
        print(case["id"], f"{hits}/{args.repeat}", f"median {statistics.median(timings):.3f}s")
    print("Linux-only score" if args.linux_only else "Score", passed, "/", total)
    return int(passed != (0 if args.baseline else total))


if __name__ == "__main__":
    sys.exit(main())
