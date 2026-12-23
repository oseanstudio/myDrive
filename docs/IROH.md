# Iroh transfers

Use myDrive on both ends. Each installation creates its own public device ID on first use. There is no registration, password, email lookup, or shared account. Keep the private app profile on the original device. Losing it means pairing a new ID.

## Pair and send

1. On a computer, open the Blip tab and select **Use Iroh without an account**. On a phone, open **Devices** and select **Send and receive with Iroh**.
2. Open **Iroh devices** or **Pair a device**. Exchange IDs over a channel you trust. Verify the full IDs, add a local name for the other device, and save on both devices.
3. Choose the actual destination. Send files, a folder on desktop, or a pasted link or text. A disconnected destination stays in the queue. Keep myDrive active on the phone until the transfer completes or shows **Stored on relay**.
4. Select **Receive** on the destination. Desktop sender permissions let you enable automatic receipt, clipboard copy, or automatic opening of web links for individual devices. Phones can automatically receive and open approved web links while the Iroh view is active. Unapproved file transfers need a manual decision.

Switching back to Blip pauses the desktop Iroh service and keeps the saved pairings. A computer in Blip mode cannot act as an Iroh relay. Official Blip clients and unrelated Iroh applications do not speak myDrive's transfer protocol.

## Offline delivery

Pair the sender, destination, and relay with each other. Enable **Store offline transfers for paired devices** on the relay. On both the sender and destination, trust that computer as a relay. Enable additional relays in priority order, saving each choice. Select the destination for every send, including while it is offline. A transfer to the relay's own device card is addressed to the relay itself.

Only choose computers you control. A trusted storage relay **can read the files**. It accepts storage requests between its paired devices. The recipient must also pair the original sender and trust the relay. The transfer retains the original sender's signature, so normal sender approvals still apply.

A sender first attempts the destination, then tries configured relays in order. Discovery and connection timeouts can take several seconds. Without an available relay, leave the sender running or reopen it later. An offline handoff is shown as paused in some desktop views. See Activity for relay details. Once stored, delivery can finish with the sender offline. The relay removes its staged files after a signed delivery receipt. The sender removes its staged files when it retrieves that receipt. The original files and transfer history remain. Cancellation is available before handoff.

## Implementation and checks

The shared engine uses the Iroh N0 preset for endpoint discovery and encrypted connections, including network relays when a direct connection is unavailable. These services may see endpoint and connection metadata. Offline storage is a separate myDrive feature. The native desktop clients start a private child process over standard input and output. iOS and Android use the same engine in process. No HTTP control port is opened.

The receiver validates paths and declared lengths, rejects symlinks and special files during staging, and verifies SHA-256 digests before publication. It reserves unique download names and keeps receipts to handle duplicate offers. Both sides need space for staging. The current limits are 256 top-level items per batch, 50,000 entries, a 16 MiB offer, and 128 pending transfers per profile.

Run the core tests with `cargo test --locked --manifest-path Core/Cargo.toml`. Run bridge tests with `cargo test --locked --manifest-path Mobile/Iroh/Cargo.toml`. For a live test with three disposable device identities, run `python tests/iroh-handoff.py /path/to/mydrive-core`. It contacts Iroh discovery, exercises cancellation, restarts the relay, and checks receipt and cleanup.
