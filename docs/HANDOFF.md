# Automatic handoff

Use a separate Blip account for the computer you want to reach while it is offline. In the official iPhone app, send to that **person**. Selecting an individual device limits delivery to that device.

## Set up a relay

1. Connect your usual account in myDrive on the computer that will hold transfers. Enable background receiving. In Settings under Blip, open Sender permissions and enable **Receive files** for the exact sending phone. Check its device suffix before approving it.
2. On that same computer choose **Set up handoff**. Enter the destination account email and its verification code. The relay has an isolated sign-in and keeps the main account connected.
3. Choose the destination computer, select your approved phone, and choose **Save and enable**. Keep the suggested name or use a short label such as “Studio via Office”. Only the relay device name changes.
4. On the destination, open **Sender permissions** and allow **Receive files** from the phone and the newly registered relay. Compare the device suffix shown on the relay with the destination list. Approve **Open links** only if you want browser opening. No clipboard access is required.
5. To add a backup, repeat setup on another computer. In **Try first**, choose the first relay. Keep the first relay set to itself. Avoid making two relays wait for each other. To swap priorities, update both computers.

## Check a route

**Manage handoff** shows the local route, the last reported device presence and recent activity. **Check connection** checks the local sessions, route, phone approvals and writable storage. Presence can lag after Wi-Fi disconnects. A local check cannot prove that the destination will accept a transfer.

For a delivery test, take the destination offline, send a harmless link to the person and wait for Blip to finish sending. Check for a stored transfer before reconnecting. Confirm delivery and local cleanup in Recent handoffs. To exercise the backup, stop the first relay before the next send.

## What is kept

The relay holds its own copy until Blip confirms completion on the selected destination. Pausing preserves queued data. A confirmed temporary network failure can retry three times. Declines, manual cancellations and uncertain results require review. Removing a route leaves the separate sign-in in place. Finish queued transfers first.

Each computer can hold one local standby route, with an optional preferred relay. Setup and priority are per computer. The official iPhone app controls its own device list and may show both relay devices. Keep using the person entry for automatic delivery.

Windows needs a compatible verified Blip engine. If it is missing, choose Add Blip engine in Settings and select the supported DLL. On Mac use Set up Blip. Updates preserve existing account profiles and routes.
