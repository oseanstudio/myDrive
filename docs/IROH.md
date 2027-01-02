# Iroh transfers

Use myDrive on both ends. Each installation creates its own public device ID on first use. An Iroh account or password is unnecessary. Keep the private app profile on the original device. Losing it means pairing a new ID.

## Transfer progress

During a transfer, open **Iroh** on either device to see the progress bar and percentage. Choose **Cancel** on either end to stop the transfer. The sender may show more bytes while data is in transit. A full bar means the bytes have moved. Delivery is confirmed separately. Once a relay has stored the transfer, the sender can no longer recall it.

## Pair and send

1. On a computer, myDrive opens on **Iroh**, the first tab to the left of **Blip**. On a phone, open **Devices** and select **Send and receive with Iroh**.
2. On desktop, find the computer in **Nearby**, or use **Add device** to find its username. Choose **Pair** to send a request. The other computer reviews it in **Iroh** and chooses **Accept**. Verify the Iroh IDs on both devices before you accept. Both computers need a version that supports pairing requests. For older versions or phones, use **Devices and relays** or **Pair a device** to enter each other's IDs manually.
3. Choose the actual destination. Send files, a folder on desktop, or a pasted link or text. A disconnected destination stays in the queue. Keep myDrive active on the phone until the transfer completes or shows **Stored on relay**.
4. Select **Receive** on the destination. Desktop sender permissions let you enable automatic receipt, clipboard copy, or automatic opening of web links for individual devices. Phones can automatically receive and open approved web links while the Iroh view is active. Unapproved file transfers need a manual decision.

On desktop, myDrive removes a received `.url` shortcut after the system accepts its web link for opening. If the link cannot be opened automatically, the download stays available for manual use. This applies to new transfers and leaves existing shortcuts alone.

Switching tabs leaves both desktop receivers running. Existing transfers and configured relays continue in the background. Send to Iroh devices from **Iroh** and to Blip contacts from **Blip**. Official Blip clients and unrelated Iroh applications do not speak myDrive's transfer protocol.


## Usernames

Open **Manage username** from the Iroh desktop options menu, or **Iroh usernames** on a phone. Enter a username and device name, then select **Publish this device**. A username starts with a letter, uses 3 to 24 letters, digits or underscores, and ignores capitalization.

To pair, enter the person's exact username, choose **Find**, then send a request to a device you recognize. Previously paired devices keep their original IDs if the directory entry changes. Username lookup grants no automatic receive, clipboard or relay permissions.

To share one username across devices, pair the second device with the device that claimed the username. On the owner, open **Manage username** and allow the second device. Then publish from the second device under the same username. The owner's **Remove** button revokes its permission to publish. **Hide** removes the current device from lookup while keeping the username reserved. Keep the Iroh profile of the device that claimed the username to manage its permissions.

The directory has no browse list or partial-name search. People who know or guess a username can see the names and IDs of devices currently published under it. Files and transfers still go through Iroh. You can also pair by ID if the directory is unavailable.

## Nearby devices

The desktop Iroh tab automatically shows nearby computers running a compatible version of myDrive. LAN discovery uses Bonjour over IPv4. Tailscale discovery uses the locally installed Tailscale client and UDP port 37592 between connected tailnet peers. Pairing requests show an ID suffix to verify. An unanswered request expires after 15 minutes. The sending app retries while it is running, and the recipient's app must be reachable to receive the request and confirm the response. Pairing does not enable automatic receipt or relay access.

Nearby discovery advertises the computer name and its public Iroh ID to peers on that network. It does not publish a username or change automatic receive and relay permissions. If local network access is requested on macOS, allow it to discover devices on the LAN.

## Offline delivery

Pair the sender, destination, and relay with each other. Enable **Store offline transfers for paired devices** on the relay. On both the sender and destination, trust that computer as a relay. Enable additional relays in priority order, saving each choice. Select the destination for every send, including while it is offline. A transfer to the relay's own device card is addressed to the relay itself.

Only choose computers you control. A trusted storage relay **can read the files**. It accepts storage requests between its paired devices. The recipient must also pair the original sender and trust the relay. The transfer retains the original sender's signature, so normal sender approvals still apply.

A sender first attempts the destination, then tries configured relays in order. Discovery and connection timeouts can take several seconds. Without an available relay, leave the sender running or reopen it later. An offline handoff is shown as paused in some desktop views. See Activity for relay details. Once stored, delivery can finish with the sender offline. The relay removes its staged files after a signed delivery receipt. The sender removes its staged files when it retrieves that receipt. The original files and transfer history remain. Cancellation is available before handoff.

## Implementation and checks

The shared engine uses the Iroh N0 preset for endpoint discovery and encrypted connections, including network relays when a direct connection is unavailable. These services may see endpoint and connection metadata. Offline storage is a separate myDrive feature. The native desktop clients start a private child process over standard input and output. iOS and Android use the same engine in process. No HTTP control port is opened.

The receiver validates paths and declared lengths, rejects symlinks and special files during staging, and verifies SHA-256 digests before publication. It reserves unique download names and keeps receipts to handle duplicate offers. Both sides need space for staging. The current limits are 256 top-level items per batch, 50,000 entries, a 16 MiB offer, and 128 pending transfers per profile.

Run `python tests/iroh-progress.py /path/to/mydrive-core` to check live progress, cancellation from either side and successful delivery afterwards. Run the core tests with `cargo test --locked --manifest-path Core/Cargo.toml`. Run bridge tests with `cargo test --locked --manifest-path Mobile/Iroh/Cargo.toml`. For a live test with three disposable device identities, run `python tests/iroh-handoff.py /path/to/mydrive-core`. It contacts Iroh discovery, exercises cancellation, restarts the relay, and checks receipt and cleanup.
