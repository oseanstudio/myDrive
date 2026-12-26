# Transfer and sync regression checks

Use a clean checkout or an archive of the exact revision under test. Keep output and test identities outside synced folders. Record the platform, revision, first failing assertion, result after the fix, and any skips. For a flaky result, keep the failed run and repeat the same fixture ten times.

| Change | Check | Failure that must be detected |
| --- | --- | --- |
| Iroh dispatch | `cargo test --locked --manifest-path Core/Cargo.toml send_schedules_only` | A new job waits for the next timer tick or causes unrelated jobs to retry. |
| Offline delivery | `python tests/iroh-handoff.py /path/to/mydrive-core --failover` | An offline primary strands a send, a cancelled invitation returns after restart, a relay deletes its copy before approval, or an existing download is overwritten. |
| Username directory | `node --test Directory/test/worker.test.mjs` and `cargo test --locked --manifest-path Mobile/Iroh/Cargo.toml` | A replay changes a listing, an unpublished device appears, or a session silently replaces its device ID. |
| Linux links | `python tests/linux-link-receipts.py` | Reusing a shortcut path opens a different URL for a completed transfer. |
| Windows links | `dotnet run --project tests/BlipLinkChecks -- <empty-temp-directory>` | Old history opens, a previously skipped ID escapes its account, or the link check rehashes unchanged history. |
| Syncthing shares | `pwsh -File tests/syncthing-integration.ps1 -Syncthing <test-binary> -Core <core-binary>` | Project defaults replace existing exclusions, a repeated share resets custom rules, or unrelated files change. |

The Iroh handoff test contacts discovery using temporary identities. Omit `--failover` for one relay. A successful handoff means the sender obtained a signed receipt after the receiver approved the transfer. Check each hop independently. Do not infer iPhone or browser timing from the local engine test.

For directory tests use a debug core with `MYDRIVE_USERNAME_DIRECTORY` pointing at a disposable server. Release clients always use the production directory. After lookup, confirm that the peer list is unchanged and an unpaired send fails. Also try a dropped response.

Run both the normal debug suite and the release suite when changing the shared engine. Release workflows reuse the package build profile. A push to main can publish a desktop update, so use local tests for unpublished changes.
