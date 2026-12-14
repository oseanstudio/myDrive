# Blip transfers in myDrive (experimental)

## Destination accounts in official Blip

An enrolled destination has one Blip account with a primary receiver and one or two standby receivers on other computers. In the official phone app, select the destination **person** by its verified email address. A specific device selection only reaches that device. The email can appear instead of a display name. No URL editing or shortcuts are needed.

With **Automatic handoff** on, an enrolled Windows standby checks for invitations about every 120 ms while running. The managed Mac destination checks about every 180 ms. These are polling intervals. Network latency and processing add time. The phone must be enrolled and **Receive files** must still be enabled for that exact phone.

An explicitly offline destination adds no wait. For a link-only invitation, a listed destination with online or unknown presence gets a 600 ms head start. This lets a standby take over when Wi-Fi loss has not yet changed Blip presence. Other files require explicit offline status. The standby rechecks that the invitation is still pending before it accepts. Keep the phone connected until the first transfer completes. The relay then handles delivery independently. The copy stays in a private per-transfer folder until the primary accepts delivery and Blip confirms completion. The standby never opens the incoming link. The primary needs to approve the phone and each standby device for automatic receiving. Its normal **Open links** setting applies.

Leave myDrive running on at least one of the computers. There is no always-on server. Turning off **Automatic handoff** stops the standby receiver and pauses its queue. Disabling **Receive files** for the source phone also pauses forwarding. If Windows previously forwarded every phone link to the Mac, disable **Forward phone links** to restore independent destinations.

Enrollment is separate from the toggle. Each secondary sign-in uses an isolated local Blip profile and a verified email code. The local standby profile stores a private route configuration containing the primary identity on this computer, the standby identity, its exact remote destination on the same account, and the approved source device IDs. Sign-ins, IDs and transfer records stay outside the repository. The current implementation supports one standby destination per host on Windows and macOS. For two standbys, leave the first route unchanged. On the second, set `preferred` to the exact peer ID of the first standby on the destination account. The backup skips the first standby immediately if Blip reports it offline. Otherwise it allows the first standby an additional 600 ms before attempting any still-pending invitation. Each receiver times from its own first observation, so differences in network delivery can affect the order. Blip must still offer the backup the invitation. Once another device claims it, the backup cannot take over a stalled transfer. Priority affects new invitations only. A receiver that already holds a transfer still forwards it when the destination returns.

### Managed Windows enrollment

The relay can run entirely in myDrive on Windows. The phone can keep using official Blip. Quit myDrive before setup. The installer reuses a matching myDrive account or requests a code for the phone account first. If another account is already signed in, setup leaves that profile in place and uses an alternate folder. The second code goes to the destination mailbox. Verify the reported standby device on the destination before granting receive and open permissions.

For a private installation, place `Windows/packaging/Setup-ManagedRelay.ps1` beside the published `app` folder, a supported `blip-jni.dll` and a local `target.json`. The settings include the Windows host name (`computer`), local account peer (`primary`) and email (`primaryEmail`), destination peer (`destination`) and email (`email`), another receiver to exclude (`preferred`) and the exact approved phone peer in `sources`. Setup checks the local account and binds the route to the actual managed device ID. Keep the personalized installer private.

## Offline delivery between devices on one account

On each computer that should hold transfers, turn on **Automatic handoff** in **Sender permissions**. It starts off. Enable **Receive files** for both the sending device and destination on that computer. On the sending computer, enable **Receive files** for the destination and each relay you trust. All three devices must use the same Blip account. Keep myDrive running on the relay.

Send from myDrive as usual. When a computer is offline, myDrive checks approved online computers and uses the first one that confirms support. If none responds, it sends directly. A relay keeps its waiting copy until Blip confirms delivery, then deletes that copy. Turning off handoff or revoking either approval pauses queued forwarding. Re-enable it to resume. Transfers already in progress can finish.

### Optional unconditional forwarding of iPhone links through Windows

In Windows **Sender permissions**, enable **Receive files** for the phone and destination computer. Expand **Phone link handoff**, select the two exact devices, enable **Forward phone links** and save. This route works across Blip accounts. On the Mac, approve the Windows computer for receiving files and, if desired, opening links.

Share a web link through the official iPhone Blip app and select the **Windows computer**. Leave myDrive running there. Windows queues new link-only transfers from the chosen phone and sends them when Blip reports that the selected computer is online. It removes its private shortcut copy after confirmation. The normal Blip download remains available. Files, mixed transfers and other devices keep their usual behavior. Disabling this route pauses its queue. Selecting a specific Mac device in Blip bypasses the Windows phone-link rule.

Waiting jobs survive reboot and resume when myDrive runs again. Send multiple files at once or queue separate sends over time. Folders keep their nested structure. Paste one web address per line to send up to 16 links together.

Open the **Blip** tab, or choose **＋ → Send with Blip…**. The same controls are available in the full window.

1. myDrive can reuse the existing Blip device on the computer when its saved profile is available. The native helper keeps it available while myDrive runs. If the engine is missing on macOS or Linux, choose **Set up Blip…**. Windows can copy a compatible installed engine or use **Blip options → Add Blip engine…**.
2. On a fresh profile, sign in from myDrive using your existing Blip email and the sign-in code. On Windows, select **Connect… → Start separately** to set up that profile. This creates a device in your Blip account.
3. In separate mode, wait for receiving settings to verify. Choose **Send…**, add the files or folder, and click the recipient device to send. Desktop mode uses the same account/device shown in Blip.
4. Incoming invitations have **Receive**. On Mac, direct transfers accepted by myDrive land in the selected download folder, **Downloads → myDrive** by default. Blip handles name conflicts and preserves received folder structure. The official app uses its own receiving rules and download location for transfers it accepts.
5. **Refresh** reads real native state. A requested transfer is not a delivery confirmation. myDrive shows Completed only when both native completion fields agree and there is no reported error.

The popup can close while transfers run. **Disconnect** stops myDrive's managed helper and opts out of automatic background receiving. A separately open Blip app can continue through the native host election. Quitting myDrive stops its Blip helper. Automatic background receiving defaults on and remembers explicit opt-outs. Re-enable it from **Send** → gear → **Keep Blip available in the background**.

If you move a synced folder, open the sync errors and select **Choose new location…**. Select the moved folder including its hidden Syncthing marker. myDrive updates the existing folder path, keeping the folder ID, peers, pause state and settings.

Windows live testing confirmed a received file and automatic link opening from an approved device while the Blip app was closed. Native test profiles exercise startup and local status separately from signed-in transfers.

After login, Blip manages its own account tokens and local logs in its separate profile directory, outside Windows Credential Manager. Keep that directory private; it is not included in source or runtime copies.

## Sender permissions and live receiving

In **Blip**, type a name, email address, or device name in **Find people & devices**. Contacts and devices appear as you type. Press Enter to search immediately. Click a device to choose files for that destination. To archive a recipient, open its gear menu and choose **Remove**. Use **Restore** in Archived to bring it back.

In **Blip**, choose **Senders…** on Windows or expand **Sender permissions** on Mac. Each device has one row. The name combines the Blip contact and the device name or saved nickname. An unnamed device shows a short identifier until a name is available. Use the pencil to give it a local name. Choose **Ask** or the enabled action count to manage file, link and clipboard permissions. Approvals remain tied to the exact device and account.

An outgoing transfer has a **Cancel** button in Send. You can also cancel locally queued relay transfers before myDrive starts sending the payload. Transfers already held by another device remain with that device.

Devices are grouped under one sender heading. Auto-receive files and Auto-open links appear next to each device name. New devices need their own approval. The device label can be edited locally when Blip does not share a registered name. Exact IDs remain available in tooltips. Each sender has two independent approvals. **Auto-accept files** receives incoming file/folder invitations in Invited state. Native Pending means acceptance has already started; it does not execute/open files or grant browser opening. **Auto-open web links** permits new completed HTTP/HTTPS shortcuts to open, and also allows link-only incoming transfers to be accepted while the master browser switch is on. Both lists start empty; existing link approvals retain their previous link-only behavior. The master browser switch does not disable separately approved file receiving.

Incoming transfers appear inside myDrive when its window is open. When it is hidden, a native notice can show the transfer. A receive shows the exact bytes processed and the bytes remaining when Blip reports a total. **Show in Blip** opens the affected transfer when a receive needs attention. A small transfer first seen completed after connection still gets a notice. Initial completed history does not replay. Use **Settings → Blip → Download folder** to change where myDrive saves new receipts. Desktop Blip keeps its own receiving rules.

Sender names/IDs are cached only in the account-scoped local sender catalog, outside synchronized source. Tokens, file history and URLs are not written to that catalog. These controls and notification lifecycle require a fresh user-device test in addition to isolated fixtures; build/render tests alone do not prove a real automatic acceptance.

## Received links

### Cross-platform default

Automatic opening of received Blip web links defaults to **enabled** on Windows, macOS and Linux. A missing preference means enabled, including when upgrading. An explicit saved `false` stays off.

All ports must open new completed incoming root shortcut links from explicitly approved senders once in the system default browser, continue processing while their popup is hidden, and keep outgoing/pending/failed transfers, unsupported schemes and completed history from launching. Use the same opt-out and persistence behavior described below. Headless deployments can explicitly disable opening when no desktop browser is available.

| Platform | Current state |
| --- | --- |
| Windows | Implemented; `Preferences.BlipAutoOpenLinks` defaults to `true`, including when the field is missing from saved JSON. |
| macOS | The source preference `Preferences.blipAutoOpenLinks` defaults to `true`; `blip_auto_open_links` is optional in saved JSON so existing sync settings survive upgrades. Native desktop-session polling, manual receive, exact-sender approval and browser opening are implemented. CI exercises isolated native fixtures; a live Mac transfer is still required. |
| Linux | The GTK receiver uses the native backend and keeps the `blip_open` preference enabled by default. |

**Send → gear → Open received links automatically** is enabled by default. While myDrive is connected to Blip, new completed incoming `.url` (InternetShortcut) and `.webloc` files shared as top-level transfer items open their HTTP/HTTPS address in the system's default browser. This works while the popup is hidden or another view is selected; polling runs every two seconds. In Send, approve exact sender devices using Sender permissions. The approval list starts empty and is scoped to the current account. myDrive accepts pending link-only requests from approved senders; other requests require Receive in its own popup. Desktop Blip receiving rules remain independently in effect.

Existing completed history is skipped on connection/reconnection. Each transfer/address is claimed once before browser launch; hashed local claims prevent replay on refresh or restart without storing URLs in the ledger. Turning the option off suppresses opening, and enabling it starts from current history. Outgoing, pending, failed, dismissed and inconsistent completion states are excluded. A missing shortcut may be checked again after it becomes readable. Browser-launch failures are shown when Transfers is refreshed and are not retried automatically.

The shortcut file itself is never executed. Only the InternetShortcut URL field or plist URL string is read, with a 64 KiB limit. Executable/custom schemes, local-file targets, network shortcut paths and filesystem links/junctions are excluded. Folder contents are not scanned. Normal files keep their existing receiving behavior. A desktop session with a default browser is required for opening; unattended servers can disable the option.

The parser, typed saved-transfer metadata mapping, sender policy, completion handling and duplicate prevention are covered by local fixtures. The user confirmed real Windows automatic acceptance and default-browser opening, including with desktop Blip fully closed. Actual Mac interoperability still requires a fresh approved-sender test on a Mac.

## Background engine setup

The desktop app, CLI and MCP use the same Rust client on Windows, macOS and Linux for sign-in, device discovery and transfers. Each platform keeps its native engine and its existing profile. On macOS, a Swift host still loads BlipKit, while one Rust process polls it in the background. myDrive verifies the engine before using its cached copy.

- Windows uses the verified x64 `blip-jni.dll` from Blip 1.2.8.0. myDrive can copy it from a compatible installed package, an existing prepared runtime or a DLL you select. Microsoft Store package downloads can require Microsoft Entra ID authentication, so a clean Windows setup needs the compatible file.
- macOS retains the verified native framework in myDrive's data folder. **Set up Blip** can fetch it directly from Blip when needed.
- Linux extracts only the native shared library from the verified Blip archive. It reuses the same state and transfer code as the Windows helper.

Status refreshes reuse the managed helper. myDrive preserves existing desktop account data, transfer state and sender permissions in place. Blip account, discovery and relay services still depend on Blip's infrastructure and plans.

## Checks

The C# service check in `tests/BlipServiceChecks/` uses a local fake CLI. `myDrive.exe --diagnose-blip OUTPUT_DIRECTORY` renders isolated UI fixtures.

`cargo test --manifest-path Core/Cargo.toml private_host_starts_without_java -- --ignored` exercises the native host using a temporary unsigned-in profile and a loopback address. Set `MYDRIVE_BLIP_DLL` on Windows or `MYDRIVE_BLIP_LIBRARY` on Linux to the verified engine before running it.

To test real transfers later, use a second device on cellular or a different network with Tailscale disconnected, start with a generated harmless file, and compare its SHA-256 at both ends after native completion. Then test a folder and interruption/resume. Local fixture tests do not establish internet transfer performance or unattended receiver readiness.


## Clipboard shortcut (Windows and macOS)

**Send with Blip…** opens a scrollable recipient list. On Windows, add files or a folder and click a device to send. On macOS and Linux, clicking a device opens the system file picker when you still need to choose the content. Accepting the picker sends to that device.

Copy content before choosing **Paste and send…** or clicking the clipboard button. myDrive reads the clipboard and shows the recipient list. Click a device to send the clipboard contents or other ready items. Cancelling deletes only generated payload files and preserves copied originals.

Receive preserves the exact native transfer ID, including uppercase Apple UUIDs. It confirms native acknowledgement instead of reporting success when the request was merely dispatched. A failed request remains retryable in the receive popup without opening the main menu or disconnecting the desktop session. Machine-only last-receive status stays in local app data and is excluded from source.

## Received files on Windows and macOS

The native receive notice includes a local preview, Open and Copy controls, and a file picker for multiple received root items. The Open dropdown also provides Open With, Copy Path, Open Folder, and Show in Folder or Finder. macOS additionally offers Quick Look. Open With availability depends on the file type and platform.

Previews use received local files only: bounded plain text, safe web-shortcut text and supported system/image/PDF thumbnails, with a file/folder icon fallback. No web preview is fetched. Actions revalidate native incoming completion, the metadata's actual path, file existence and absence of symlink/reparse ancestors. Incomplete, errored, missing or remote paths are unavailable. Completed transfer rows reopen the notice; this does not replay automatic link handling or alter sender approvals.
