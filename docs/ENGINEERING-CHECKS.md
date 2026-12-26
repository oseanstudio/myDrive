# Reproducing transfer and release checks

Use a clean archive of the revision under test. Keep profiles and build outputs outside the tree. The [transfer checks](REGRESSION-CHECKS.md) list the manual platform-specific commands. The GitHub workflow **Verify transfers without publishing** can also be run manually to include the full Windows two-daemon sync suite. The release workflow checks the packaged engines separately.

## Repeatable development tasks

[The task set](../tests/evals/tasks.json) records the problem, starting revision and acceptance test for each case. To evaluate a change to agent instructions or tools, give the agent the task text, the starting tree and its instructions in an isolated workspace. Record the model, tool versions, changed instructions, elapsed time and retries. Keep the scoring tests separate from the starting tree. Re-run the same tasks after changing a single input. The score measures tested behavior only. Check that fixes preserve data, permissions and compatibility separately.

Use a full Git history for the baseline. Build the old desktop core at the revision in the Iroh tasks and the candidate in separate Cargo target directories. Reusing the same output across timestamp-preserving archives can silently test the same executable twice. The baseline expects each specific recorded failure. An unrelated assertion, missing engine or setup error fails the run. Use `--linux-only` for an explicitly partial score.

```sh
python3 -B tests/evals/score.py --baseline --core /path/to/previous-core
python3 -B tests/evals/score.py --core /path/to/candidate-core
python3 -B tests/iroh-approval.py /path/to/candidate-core --older /path/to/previous-core --budget-ms 750
python3 -B tests/iroh-handoff.py /path/to/candidate-core --failover --budget 9 --recovery
```

The direct test times approval to file delivery with a warm median over eight sends and varying approval delays. It checks confirmation separately. The failover budget covers confirmed storage with the destination and preferred relay offline. Both use local disposable peers and contact Iroh discovery. Keep the original failed samples if discovery is slow. Neither test measures official Blip on a phone.

## Resource and cost checks

On Windows run `pwsh -File tools/measure-windows.ps1 -Repeat 10`. The script archives committed Windows sources and tests, builds each selected test executable once, and runs it with fresh state each round. Compare wall time, sampled process CPU time and sampled peak working set in the output CSV. Samples exclude child processes and may miss short peaks. The release summary reports Windows startup to the diagnostic entry point, synchronous popup layout and a short idle sample using fixture data. Use an installed-app trace for conclusions about daily tray latency, battery or background memory.

In GitHub Actions compare runner queue time, native build, packaging and cache hits separately. Use comparable commits, compiler versions and machine sizes. The first run fills the cache. Measure a warm run before projecting savings. The username directory tests budget one SELECT for a lookup and no writes on a rejected replay. For production volume use the [Workers metrics API](https://developers.cloudflare.com/analytics/graphql-api/tutorials/querying-workers-metrics/) filtered to the directory script. Use project-specific invoice data before quoting money saved. Never include tokens, device IDs or transfer contents in reports.

## Desktop release fallback

The normal main push still triggers GitHub Actions. For a monitored release, start this command from the pushed revision on a trusted development machine with Python 3.10+, GitHub CLI, SSH and SCP on PATH. Copy the desktop workflow **run ID** from the URL. The Apple Silicon Mac needs Xcode, Node, Homebrew OpenSSL 3 and an existing SSH connection. The fallback downloads hash-checked toolchains into its temporary directory if needed. Keep the SSH key and host configuration outside the repository.

```sh
python3 tools/release-desktop.py RUN_ID --mac SSH_ALIAS --wait 120 --publish
```

Omit `--publish` for verification only. The command checks for lack of Mac runner capacity, clones the exact main commit over HTTPS on the Mac, runs package tests and offscreen layout checks, verifies the DMG and exercises update rollback. The interactive menu bar and sign-in window tests run only on GitHub. A real Mac compilation or test failure stops fallback publication. The command requires successful Windows and Linux jobs, checks all six files against the draft, then rechecks the branch and current release before publishing. A new main commit or release may require restarting. The command only monitors while running. It does not register the Mac as a public repository runner or install a service.

## Transfer recovery

A damaged Iroh job stays in its profile and its ID is reserved. Restore the affected record and matching staged files from a trusted backup of the same profile while the engine is stopped. Preserve the existing device identity and permissions. Restart and verify the transfer state. Never delete a stored relay copy to clear a warning. If the identity or peer configuration is unreadable the engine fails closed.
