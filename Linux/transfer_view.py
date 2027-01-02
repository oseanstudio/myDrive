"""Blip recipient selection, receive actions and durable relay for GTK."""

import hashlib
import os
import re
import tempfile
from collections import Counter, defaultdict
from pathlib import Path
from time import monotonic
from urllib.parse import unquote, urlsplit
from uuid import UUID

from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Gtk, Pango

from services import DATA, core, exact_peer, link_url, person_destination, read_settings, save_settings
from ui_widgets import button, clear, label, menu, row

TEXT_EXTENSIONS = frozenset((
    ".txt", ".md", ".csv", ".json", ".xml", ".log", ".yaml", ".yml", ".ini",
    ".css", ".html", ".htm", ".svg", ".js", ".ts", ".cs", ".swift", ".py", ".rs",
))


def is_received_text(item, path):
    return not item.get("is_directory") and (path.suffix.lower() in TEXT_EXTENSIONS
            or Path(item.get("name") or "").suffix.lower() in TEXT_EXTENSIONS)


def clipboard_text(path):
    limit = 16 * 1024 * 1024
    if path.stat().st_size > limit:
        return None
    with path.open("rb") as stream:
        data = stream.read(limit + 1)
    if len(data) > limit:
        return None
    return decode_text(data)


def decode_text(data, errors="strict"):
    encoding = "utf-8-sig"
    if data.startswith((b"\xff\xfe\x00\x00", b"\x00\x00\xfe\xff")):
        encoding = "utf-32"
    elif data.startswith((b"\xff\xfe", b"\xfe\xff")):
        encoding = "utf-16"
    has_zero = encoding == "utf-8-sig" and b"\0" in data
    if has_zero and len(data) % 2 == 0:
        even_zero = b"\0" in data[::2]
        odd_zero = b"\0" in data[1::2]
        if even_zero != odd_zero:
            encoding = "utf-16-be" if even_zero else "utf-16-le"
    try:
        text = data.decode(encoding, errors=errors)
    except UnicodeDecodeError:
        if encoding != "utf-8-sig" or has_zero or data.startswith(b"\xef\xbb\xbf"):
            return None
        try:
            text = data.decode("cp1252", errors=errors)
        except UnicodeDecodeError:
            return None
    return text if all(c in "\r\n\t\f" or ord(c) >= 32 and not 127 <= ord(c) <= 159 for c in text) else None


def completed(transfer):
    return transfer.get("direction") == "Incoming" and transfer.get("completed") and not transfer.get("has_error")


def packet(transfer):
    names = transfer.get("item_names", [])
    return len(names) == 1 and names[0].startswith("mydrive-relay-v1.")


def received_path(item):
    location = item.get("path", "")
    try:
        uri = urlsplit(location)
        if uri.scheme and (uri.scheme != "file" or uri.netloc not in ("", "localhost")):
            return None
        path = Path(unquote(uri.path) if uri.scheme else location)
        if not path.is_absolute() or any(p.is_symlink() for p in (path, *path.parents)):
            return None
        return path if (path.is_dir() if item.get("is_directory") else path.is_file()) else None
    except (OSError, ValueError):
        return None


def received_shortcut(transfer, location, inbox, relay=False):
    """Capture the received file before handing its URL to the browser."""
    item = next((i for i in transfer.get("received_items", []) if i.get("path") == location), None)
    if not item or item.get("is_directory") or not item.get("name", "").lower().endswith(".url"):
        return None
    path = received_path(item)
    if not path or path.suffix.lower() != ".url" or ".." in path.parts:
        return None
    try:
        stat = path.stat()
        if not relay and (inbox is None or path.parent not in (Path(inbox), Path(inbox) / transfer["transfer_id"])
                          or stat.st_size != item.get("size")):
            return None
        if 0 < stat.st_size <= 65536:
            return path, stat
    except OSError:
        return None


def discard_opened_shortcut(snapshot):
    if snapshot:
        path, before = snapshot
        try:
            if any(p.is_symlink() for p in path.parents):
                return
            after = path.lstat()
            if (os.path.samestat(before, after) and before.st_size == after.st_size
                    and before.st_ctime_ns == after.st_ctime_ns):
                path.unlink()
        except OSError:
            pass  # A moved or locked shortcut must never trigger a second launch.


class TransferView:
    LIVE = {"Created", "InviteRequested", "Invited", "Pending", "Active", "Paused", "ResumeRequested"}

    @property
    def is_iroh(self):
        return getattr(self.blip, "iroh", False)

    @property
    def tab(self):
        return "Iroh" if self.is_iroh else "Send"

    @property
    def lane(self):
        return "iroh" if self.is_iroh else "blip"

    def __init__(self, app, page, blip):
        self.app, self.page, self.blip = app, page, blip
        self.incoming_slot, self.incoming_content = app.incoming_slots[self.tab]
        self.snapshot = {}
        self.identity = ""
        self.permission_row = None
        self.history = set()
        self.notice_states = {}
        self.clipboard_pending = set()
        self.relay_states = ()
        self.relay_waiting = 0
        self.relay_queued = []
        self.next_relay_discovery = 0
        self.next_poll = 0
        self.delivery = None
        self.needs_render = False
        self.receive_window = None
        self.current_incoming = None
        self.inline_preview_id = None
        self.incoming_details = False
        self.dismissed_incoming = set()
        self.receive_errors = {}
        self.receive_style = None
        self.error = ""
        self.connecting_to_send = False
        self.cancelling_sends = set()
        self.preparing_sends = Counter()
        self.next_name_publish = 0
        self.recipient_owner = ""
        self.recent_recipients = []
        self.archives_expanded = False
        self.directory_recipients = []
        self.searched_query = ""
        self.search_status = ""
        self.search_lookup = None
        self.active_search = None
        self.search_timer = 0
        self.recipient_entry = Gtk.Entry(placeholder_text="Find people & devices", max_length=254, hexpand=True)
        self.recipient_entry.set_tooltip_text("Search by name, email address, or device name")
        self.recipient_entry.connect("changed", lambda *_: self.search_recipients())
        self.recipient_entry.connect("activate", lambda *_: self.search_recipients(immediate=True))
        self.recipient_rows = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self.downloads = GLib.get_user_special_dir(GLib.UserDirectory.DIRECTORY_DOWNLOAD) or str(Path.home() / "Downloads")
        self.render()

    @staticmethod
    def owner(snapshot):
        status = snapshot.get("status", {})
        peer = f"{status.get('user_id', '')}:{status.get('device_id', '')}"
        return peer.lower() if status.get("authenticated") and exact_peer(peer) else ""

    @staticmethod
    def fallback_name(peer, kind="Device"):
        if kind not in {"Desktop", "Laptop", "Phone", "Tablet"}:
            kind = "Device"
        return kind if exact_peer(peer) else "Previous device"

    def device_name(self, device, catalog):
        peer = device["peer"].lower()
        recent = {}
        if self.recipient_owner == self.owner(self.snapshot):
            recent = next((r for r in self.recent_recipients if r["peer"] == peer), {})
        kind = device.get("kind")
        kind = kind if kind in {"Desktop", "Laptop", "Phone", "Tablet"} else "Device"
        saved = recent.get("device")
        suffix = " " + peer[-6:].upper()
        if saved and saved.endswith(suffix):
            saved = saved.removesuffix(suffix)
        return (recent.get("nickname") or catalog.get(peer, {}).get("name")
                or (device.get("name") if device.get("name_known") else None)
                or saved or kind)

    def device_availability(self, peer):
        known = next((item for item in self.snapshot.get("devices", []) + self.directory_recipients
                      if str(item.get("peer", "")).lower() == peer.lower()), {})
        if known.get("history"):
            return "Previously seen"
        return {True: "Online", False: "Offline"}.get(known.get("online"), "Status unknown")

    def destination_label(self, name, peer, email=""):
        details = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=1)
        details.append(label(name))
        status = self.device_availability(peer)
        details.append(label(f"{email} · {status}" if email else status, "dim-label"))
        return details

    def person_name(self, device):
        prefix = device["peer"].lower().partition(":")[0] + ":"
        saved = [entry for entry in self.recent_recipients if entry["peer"].startswith(prefix)]
        known = [other for other in self.snapshot.get("people", []) + self.snapshot.get("devices", []) + self.directory_recipients
                 if str(other.get("peer", "")).lower().startswith(prefix)]
        candidates = ([entry.get("person_nickname") for entry in saved] + [device.get("user_name")]
                      + [other.get("user_name") for other in known] + [entry.get("person") for entry in saved]
                      + [device.get("contact")] + [other.get("contact") for other in known])
        return next((name for name in candidates if name), "")

    def recipient_name(self, device, catalog, show_device=False):
        peer = device["peer"].lower()
        device_name = self.device_name(device, catalog)
        owner = self.owner(self.snapshot).partition(":")[0]
        prefix = peer.partition(":")[0] + ":"
        if owner and prefix == owner + ":":
            return device_name
        person = self.person_name(device)
        if person_destination(peer):
            return person or "Blip user"
        if not person:
            return device_name
        nickname = catalog.get(peer, {}).get("name") or next(
            (entry.get("nickname") for entry in self.recent_recipients if entry["peer"] == peer), None)
        other_device = any(other["peer"].lower() != peer and other["peer"].lower().startswith(prefix)
                           and not other.get("history") and not self.is_archived(other["peer"].lower())
                           for other in self.snapshot.get("devices", []) + self.directory_recipients
                           if exact_peer(other.get("peer")))
        return (person + " · " + device_name
                if (show_device or nickname or other_device) and person.casefold() != device_name.casefold() else person)

    def names(self, devices, catalog, show_device=False):
        names = {}
        for device in devices:
            peer = device.get("peer")
            if not (exact_peer(peer) or person_destination(peer)):
                continue
            peer = peer.lower()
            names[peer] = self.recipient_name(device, catalog, show_device)
        return dict(sorted(names.items(), key=lambda item: (item[1].casefold(), item[0])))

    def peer_captions(self):
        owner = self.owner(self.snapshot)
        recents = [{"peer": item["peer"], "user_name": item.get("person")}
                   for item in self.recent_recipients] if owner == self.recipient_owner else []
        return self.names(recents + self.directory_recipients + self.snapshot.get("devices", []), self.catalog(owner))

    def catalog(self, identity):
        return read_settings("blip-permissions.json", {}).get(identity.partition(":")[0], {})

    def open_received_links(self, urls):
        opened = Counter()
        for transfer, uri, shortcuts in urls:
            if not self.app.preferences.get("blip_open", True) or not self.app.open_uri(uri):
                continue
            for shortcut in shortcuts:
                discard_opened_shortcut(shortcut)
            identifier = transfer["transfer_id"]
            opened[identifier] += len(shortcuts)
            if transfer.get("link_only") and opened[identifier] == len(transfer.get("link_files", [])):
                self.dismiss_incoming(identifier)

    def refresh(self, quiet=True):
        if quiet and monotonic() < self.next_poll:
            return
        preferences = self.app.preferences.copy()
        def poll():
            snapshot = self.blip.monitor(preferences.get("blip_background", True))
            identity = self.owner(snapshot)
            if not identity:
                self.identity = ""
                return snapshot, [], [], []
            incoming = [t for t in snapshot.get("transfers", []) if t.get("direction") == "Incoming"]
            baseline = self.identity != identity
            if baseline:
                self.identity = identity
                self.next_name_publish = 0
                self.history = {str(UUID(t["transfer_id"])) for t in incoming if completed(t)}
                self.notice_states = {}
                self.clipboard_pending.clear()
                self.relay_states = ()
                self.relay_waiting = 0
                self.relay_queued = []
                self.next_relay_discovery = 0
            named = snapshot.get("status", {}).get("current_device_named")
            if not self.app.fixture and named is not True and monotonic() >= self.next_name_publish:
                self.next_name_publish = monotonic() + 300
                try:
                    self.blip.request("publish-name", identity)
                    if named is None:
                        self.next_name_publish = float("inf")
                except (OSError, RuntimeError):
                    pass
            permissions = self.catalog(identity)
            status = snapshot["status"]
            auto_receive_ready = status.get("desktop_session") or status.get("native_auto_accept_disabled")
            receipt_file = "iroh-receipts.json" if self.is_iroh else "blip-receipts.json"
            receipts = set(read_settings(receipt_file, []))
            urls, notices, copies = [], [], []
            account = identity.partition(":")[0]
            transfers = snapshot.get("transfers", [])
            transports = [t for t in transfers if packet(t) and (t.get("peer") or "").lower().startswith(account + ":")]
            states = tuple(sorted((
                t["transfer_id"], t.get("status", ""), bool(t.get("completed")), bool(t.get("has_error"))
            ) for t in transports))
            relay = {}
            if snapshot["status"].get("iroh_id"):
                self.relay_waiting = snapshot.get("holding", 0)
                self.relay_queued = []
            elif (self.relay_waiting or monotonic() >= self.next_relay_discovery or states != self.relay_states
                    or any(t.get("status") in self.LIVE and not t.get("dismissed") and not t.get("completed")
                           for t in transports)):
                command = core("relay.tick", payload={
                    "self": identity, "inbox": str(self.blip.inbox),
                    "relay_enabled": bool(permissions.get("_relay", {}).get("enabled")),
                    "approved": [p for p, rule in permissions.items() if exact_peer(p) and rule.get("files")], "downloads": self.downloads,
                    "previous_inboxes": getattr(self.blip, "previous_inboxes", []),
                    "devices": snapshot.get("devices", []), "transfers": transfers,
                })
                self.relay_states = states
                self.next_relay_discovery = monotonic() + 30
                self.relay_waiting = command.get("waiting", 0)
                self.relay_queued = command.get("queued", [])
                relay = command.get("command") or {}
            # Iroh's ordered relay IDs are used by the device settings dialog.
            if not snapshot["status"].get("iroh_id"):
                snapshot["relays"] = self.relay_waiting
            snapshot["queued"] = self.relay_queued
            if relay.get("action") == "send":
                self.blip.send(relay["peer"], relay["paths"], relay["id"])
            elif relay.get("action") == "accept":
                self.blip.request("accept", relay["id"])

            def receipt(operation, transfer_id, value=""):
                return hashlib.sha256(f"{identity}:{operation}:{transfer_id}:{value}".encode()).hexdigest()

            for transfer in incoming:
                if not exact_peer(transfer.get("peer")) or transfer.get("dismissed"):
                    continue
                transfer_id = str(UUID(transfer["transfer_id"]))
                peer = transfer["peer"].lower()
                permission = permissions.get(peer, {})
                links = preferences.get("blip_open", True) and permission.get("links")
                state = transfer.get("status")
                locations = transfer.get("link_files", [])
                delivered = packet(transfer) and not snapshot["status"].get("iroh_id")
                if delivered:
                    if relay.get("action") != "deliver" or relay.get("id") != transfer_id:
                        continue
                    locations = relay["paths"]
                    transfer = {**transfer, "received_items": [
                        {"path": filename, "name": Path(filename).name, "is_directory": Path(filename).is_dir()}
                        for filename in locations]}
                stamp = (state, bool(transfer.get("has_error")))
                if self.notice_states.get(transfer_id) != stamp and (
                    state in self.LIVE or not baseline and (stamp[1] or state == "Cancelled")
                    or completed(transfer) and transfer_id not in self.history
                ):
                    notices.append(transfer)
                self.notice_states[transfer_id] = stamp
                if auto_receive_ready and state == "Invited" and not transfer.get("has_error") and (
                    permission.get("files") or links and transfer.get("link_only")
                ) and receipt("accept", transfer_id) not in receipts:
                    result = self.blip.request("accept", transfer["transfer_id"])
                    # A transient error must leave the next fresh invitation eligible.
                    if result.get("phase") in {"receiving_confirmed", "already_receiving"}:
                        receipts.add(receipt("accept", transfer_id))
                        save_settings(receipt_file, sorted(receipts))
                    if result.get("phase") == "receiving_confirmed" and permission.get("clipboard"):
                        self.clipboard_pending.add((transfer_id, peer))
                key = (transfer_id, peer)
                if key in self.clipboard_pending:
                    if transfer.get("has_error") or state == "Cancelled" or not permission.get("clipboard"):
                        self.clipboard_pending.discard(key)
                    elif state == "Completed" and completed(transfer) and transfer.get("received_items"):
                        self.clipboard_pending.discard(key)
                        copies.append(transfer)
                if state == "Completed" and completed(transfer) and transfer_id not in self.history and links:
                    before = len(receipts)
                    pending = {}
                    for path in locations[:256]:
                        # A later download may reuse this path. Only retry unreadable shortcuts.
                        location = receipt("link-file", transfer_id, path)
                        if location in receipts:
                            continue
                        shortcut = received_shortcut(transfer, path, getattr(self.blip, "inbox", None), delivered)
                        if not (url := link_url(path)):
                            continue
                        receipts.add(location)
                        # Keep existing URL receipts for relocated files and duplicate destinations.
                        destination = receipt("open", transfer_id, url)
                        if destination not in receipts:
                            receipts.add(destination)
                            pending[url] = []
                        if url in pending:
                            pending[url].append(shortcut)
                    urls.extend((transfer, uri, items) for uri, items in pending.items())
                    if len(receipts) != before:
                        save_settings(receipt_file, sorted(receipts))
            return snapshot, urls, notices, copies

        def arrived(result):
            snapshot, urls, notices, copies = result
            self.next_poll = 0 if self.owner(snapshot) else monotonic() + 10
            if self.owner(snapshot) == self.owner(self.snapshot):
                known = {(item.get("transfer_id"), item.get("peer")): item
                         for item in self.snapshot.get("transfers", []) if item.get("direction") == "Incoming"}
                for transfer in snapshot.get("transfers", []):
                    if transfer.get("direction") == "Incoming" and transfer.get("has_error"):
                        previous = known.get((transfer.get("transfer_id"), transfer.get("peer")), {})
                        if not transfer.get("total_bytes"):
                            transfer["total_bytes"] = previous.get("total_bytes", 0)
                        if not transfer.get("item_names"):
                            transfer["item_names"] = previous.get("item_names", [])
            elif self.current_incoming:
                self.dismiss_incoming(self.current_incoming["transfer_id"])
            if self.is_iroh and not self.app.fixture:
                self.notify_pairing_requests(snapshot)
            if snapshot != self.snapshot or self.error:
                self.snapshot, self.error = snapshot, ""
                self.needs_render = True
            self.open_received_links(urls)
            for transfer in notices:
                if completed(transfer):
                    self.delivery = transfer
                    self.needs_render = True
                self.present_incoming(transfer, announce=True)
            if self.current_incoming:
                current_id = self.current_incoming["transfer_id"]
                current = next((item for item in snapshot.get("transfers", []) if item.get("transfer_id") == current_id), None)
                if self.is_iroh and current and current.get("status") == "Cancelled":
                    self.dismiss_incoming(current_id)
                elif current and not completed(self.current_incoming):
                    self.present_incoming(current)
            for transfer in copies:
                self.copy_automatically(transfer, self.owner(snapshot))
            self.render_if_visible()

        def failed(message):
            self.next_poll = monotonic() + 10
            if self.error != message:
                self.error = message
                self.needs_render = True
                self.render_if_visible()
        self.app.work(self.lane, "Refresh Iroh" if self.is_iroh else "Refresh Blip", poll, arrived, quiet=quiet, on_error=failed)

    def render_if_visible(self):
        if (self.needs_render and self.app.main_window_visible()
                and self.app.stack.get_visible_child_name() == self.tab):
            self.render()

    def iroh_usernames(self, managing=False):
        owner = self.owner(self.snapshot)
        handle = Gtk.Entry(placeholder_text="@username", max_length=25)
        published = self.snapshot.get("username") or ""
        if published:
            handle.set_text("@" + published)
        name = Gtk.Entry(placeholder_text="Device name", max_length=70)
        name.set_text(self.snapshot.get("username_name") or os.uname().nodename)
        status = Gtk.Label(label=f"Published as @{published}" if published else "", xalign=0, wrap=True, max_width_chars=42)
        results = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        devices = self.snapshot.get("devices", [])

        def change(action, device=None):
            if not group.get_sensitive():
                return
            group.set_sensitive(False)
            query = published if action in ("hide", "allow", "revoke") else handle.get_text()
            verb = "pair.request" if action == "pair" else "username." + action
            device_name = device["name"] if device else name.get_text()
            fields = {"owner": owner, "handle": query, "name": device_name,
                      "id": device["iroh_id"] if device else ""}
            status.set_text("Working...")

            def finished(reply):
                nonlocal published
                group.set_sensitive(True)
                if action == "lookup":
                    clear(results)
                    if query != handle.get_text():
                        return
                    for hit in reply["devices"]:
                        title = f"Pair {hit['name']} ? {hit['iroh_id'][-6:]}"
                        results.append(button(title, lambda hit=hit: change("pair", hit)))
                    empty = "Only this device is published." if reply.get("published_here") else "No devices found."
                    status.set_text("" if reply["devices"] else empty)
                elif action == "pair":
                    status.set_text("Already paired." if reply.get("paired") else "Pairing request queued.")
                elif action == "publish":
                    published = reply["handle"]
                    handle.set_text("@" + published)
                    name.set_text(reply["name"])
                    hide.set_sensitive(True)
                    status.set_text("Published as @" + published)
                elif action == "hide":
                    published = ""
                    hide.set_sensitive(False)
                    status.set_text("Hidden.")
                elif action == "allow":
                    status.set_text("Allowed. Publish from that device.")
                else:
                    status.set_text("Removed from this username.")
                if action != "lookup":
                    self.refresh(False)

            def failed(error):
                group.set_sensitive(True)
                status.set_text(error)

            self.app.work(self.lane, "", lambda: self.blip.iroh_request(verb, **fields),
                          finished, queue=True, on_error=failed)

        def input_changed(_):
            clear(results)
            status.set_text("")

        handle.connect("changed", input_changed)
        publishing = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        publishing.append(name)
        actions = Gtk.Box(spacing=6)
        publish = button("Publish this device", lambda: change("publish"))
        publish.set_tooltip_text("People who know this username can see the published device name.")
        actions.append(publish)
        hide = button("Hide", lambda: change("hide"))
        hide.set_sensitive(bool(published))
        actions.append(hide)
        publishing.append(actions)
        if managing:
            for device in devices:
                publishing.append(row(device["name"], "",
                                      button("Allow", lambda d=device: change("allow", d)),
                                      button("Remove", lambda d=device: change("revoke", d))))
        group = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        handle.connect("activate", lambda *_: change("lookup"))
        for widget in (handle, button("Find devices", lambda: change("lookup")),
                       status, results, publishing):
            group.append(widget)
        dialog = Gtk.Dialog(title="Manage username" if managing else "Add device", transient_for=self.app.window, modal=True)
        dialog.set_default_size(344, -1)
        dialog.add_button("Done", Gtk.ResponseType.CLOSE)
        dialog.get_content_area().append(self.app.scrolled_list(group, height=300))
        dialog.connect("response", lambda *_: dialog.close())
        self.app.present_dialog(dialog)

    def notify_pairing_requests(self, snapshot):
        incoming = {r["id"] for r in snapshot.get("pair_requests", []) if r["direction"] == "Incoming"}
        previous = {r["id"] for r in self.snapshot.get("pair_requests", []) if r["direction"] == "Incoming"}
        if not incoming:
            if previous:
                self.app.withdraw_notification("iroh-pairing")
        elif incoming - previous and (not self.app.main_window_visible() or self.app.stack.get_visible_child_name() != self.tab):
            note = Gio.Notification.new("Iroh pairing request")
            note.set_body("Review the request in myDrive.")
            note.set_default_action("app.iroh-pairing")
            self.app.send_notification("iroh-pairing", note)

    def render_pairing_requests(self, owner):
        requests = self.snapshot.get("pair_requests", [])
        if not requests:
            return
        self.page.append(label("Pairing requests", "heading"))
        for request in requests:
            incoming = request["direction"] == "Incoming"
            if incoming:
                detail = "Verify Iroh ID ending in " + request["peer"][-6:]
                actions = [("Decline", "decline"), ("Accept", "accept")]
            else:
                state = request["status"]
                detail = {"Pending": "Waiting for approval", "Declined": "Request declined",
                          "Cancelling": "Cancelling request"}.get(state, "Sending when device is reachable")
                actions = [] if state == "Cancelling" else [("Dismiss" if state == "Declined" else "Cancel", "cancel")]
            item = row(request["name"], detail)
            item.set_tooltip_text(request["peer"].replace(":", "").replace("-", ""))

            def respond(action, request=request, item=item):
                item.set_sensitive(False)

                def failed(error):
                    item.set_sensitive(True)
                    self.app.announce(error)

                self.app.work(self.lane, "Pairing request",
                              lambda: self.blip.iroh_request("pair." + action, owner=owner,
                                                            id=request["id"], peer=request["peer"]),
                              lambda _: self.refresh(False), queue=True, on_error=failed)

            for caption, action in actions:
                item.append(button(caption, lambda action=action, respond=respond: respond(action)))
            self.page.append(item)

    def render_nearby(self, owner):
        queued = {r["peer"].replace(":", "").replace("-", "") for r in self.snapshot.get("pair_requests", [])
                  if r["direction"] == "Outgoing"}
        nearby = [d for d in self.snapshot.get("nearby", []) if d["id"] not in queued]
        if not nearby:
            return
        self.page.append(label("Nearby", "heading"))
        for device in nearby:
            def pair(device=device):
                self.app.confirm(
                    "Pair with " + device["name"],
                    "Verify ID ending in " + device["id"][-6:] + " on the other device.",
                    "Send request",
                    lambda: self.app.work(self.lane, "Pairing request",
                                          lambda: self.blip.iroh_request("pair.request", owner=owner, id=device["id"], name=device["name"]),
                                          lambda _: self.refresh(False), queue=True))
            self.page.append(row(device["name"], device["network"], button("Pair", pair)))

    def iroh_devices(self):
        snapshot = self.snapshot
        owner = self.owner(snapshot)
        code = Gtk.Entry(text=snapshot["status"]["iroh_id"], editable=False)
        name = Gtk.Entry(placeholder_text="Device name")
        key = Gtk.Entry(placeholder_text="Other device ID")
        host = Gtk.CheckButton(label="Store offline transfers for paired devices", active=snapshot["host"])
        group = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        choices = []
        if snapshot.get("recovery_count", 0):
            group.append(Gtk.Label(label="Some Iroh records could not be read. Restore them from backup and restart myDrive.", wrap=True, max_width_chars=40))
        for device in snapshot["devices"]:
            peer = device["peer"]
            rank = snapshot["relays"].index(peer) + 1 if peer in snapshot["relays"] else 0
            relay = Gtk.CheckButton(label=f"Relay {rank}" if rank else "Relay", active=bool(rank))
            forget = Gtk.CheckButton(label="Forget")
            group.append(row(device["name"], device["iroh_id"][:10], relay, forget))
            choices.append((device, relay, forget))
        def apply():
            commands = []
            if key.get_text() or name.get_text():
                commands.append(("pair", dict(id=key.get_text(), name=name.get_text())))
            if host.get_active() != snapshot["host"]:
                commands.append(("host", dict(enabled=host.get_active())))
            for device, relay, forget in choices:
                if forget.get_active():
                    commands.append(("forget", dict(id=device["iroh_id"])))
                elif relay.get_active() != (device["peer"] in snapshot["relays"]):
                    commands.append(("relay", dict(id=device["iroh_id"], enabled=relay.get_active())))
            def update():
                for action, args in commands:
                    self.blip.iroh_request(action, owner=owner, **args)
                    if action == "forget":
                        rules = read_settings("blip-permissions.json", {})
                        peer = next(d["peer"] for d in snapshot["devices"] if d["iroh_id"] == args["id"])
                        rules.get(owner.partition(":")[0], {}).pop(peer, None)
                        save_settings("blip-permissions.json", rules)
            self.app.work(self.lane, "Update Iroh devices", update, lambda _: self.refresh(False), queue=True)
        self.app.dialog("Iroh devices", "Save", [
            label("For manual pairing, verify IDs on both devices."), code, name, key, host,
            Gtk.Label(label="Trusted relays can read stored files. Pair all three devices and trust the same relay at both ends. Relays are tried in the order enabled.", wrap=True, max_width_chars=40),
            self.app.scrolled_list(group, height=170)], apply)

    def render(self):
        self.needs_render = False
        focused = self.recipient_entry.is_focus()
        if self.recipient_entry.get_parent() is not None:
            self.recipient_entry.get_parent().remove(self.recipient_entry)
        if self.recipient_rows.get_parent() is self.page:
            self.page.remove(self.recipient_rows)
        clear(self.page)
        identity = self.owner(self.snapshot)
        if self.error:
            self.page.append(Gtk.Label(label=self.error, xalign=0, wrap=True, max_width_chars=38))
        if self.error and not getattr(self.blip, "iroh", False) and getattr(self.blip, "arguments", None) is None:
            self.page.append(button("Set up Blip…", self.set_up_blip))
        status = self.snapshot.get("status", {})
        if not self.is_iroh and status and not identity and not status.get("desktop_session"):
            verifying = status.get("registration") == "CODE_SENT"
            self.page.append(button("Enter code…" if verifying else "Sign in to Blip…",
                                    lambda: self.sign_in(verifying)))
        actions = Gtk.Box(spacing=6)
        actions.append(button("Send…", self.choose_files))
        actions.append(button("Paste and send", self.paste))
        extra = [("Send folder…", lambda: self.choose_files(folder=True)),
                 ("Received files", lambda: self.app.open_path(self.blip.inbox))]
        if self.is_iroh and identity:
            add = menu([("Find by username", self.iroh_usernames), ("Pair by ID", self.iroh_devices)])
            add.set_label("Add device")
            actions.append(add)
            extra.extend([("Devices and relays", self.iroh_devices), ("Manage username", lambda: self.iroh_usernames(managing=True))])
        actions.append(menu(extra))
        self.page.append(actions)
        names = self.names(self.snapshot.get("devices", []), self.catalog(identity))
        if self.recipient_owner != identity:
            self.recipient_owner = identity
            self.archives_expanded = False
            self.recent_recipients = []
            self.directory_recipients = []
            self.searched_query = self.search_status = ""
            self.search_lookup = None
            if self.search_timer:
                GLib.source_remove(self.search_timer)
                self.search_timer = 0
            self.recipient_entry.set_text("")
            if identity and not self.app.fixture:
                self.update_recents("list", identity)
        search = Gtk.Box(spacing=4)
        search.append(self.recipient_entry)
        find = Gtk.Button(icon_name="system-search-symbolic", tooltip_text="Search Blip by name or email")
        find.connect("clicked", lambda *_: self.search_recipients(immediate=True))
        search.append(find)
        search.set_sensitive(bool(identity))
        if not self.is_iroh:
            self.page.append(search)
        elif len(self.snapshot.get("devices", [])) > 5 or self.recipient_entry.get_text():
            self.recipient_entry.set_placeholder_text("Find paired devices")
            search.remove(find)
            self.page.append(search)
        else:
            search.remove(self.recipient_entry)
            focused = False
        if self.is_iroh:
            for transfer in self.snapshot.get("transfers", []):
                if (transfer.get("direction") == "Outgoing" and not transfer.get("dismissed")
                        and transfer.get("status") in self.LIVE):
                    self.page.append(self.receive_status_card(transfer, details=True))
        self.page.append(self.recipient_rows)
        self.render_recipient_rows()
        if focused and identity:
            self.recipient_entry.grab_focus()
        if self.is_iroh and identity:
            self.render_pairing_requests(identity)
            self.render_nearby(identity)
        incoming = [transfer for transfer in self.snapshot.get("transfers", [])
                    if transfer.get("direction") == "Incoming" and not transfer.get("dismissed") and not packet(transfer)]
        live = [transfer for transfer in incoming if transfer.get("status") in self.LIVE]
        failed = sorted((transfer for transfer in incoming if transfer.get("has_error") and transfer not in live),
                        key=lambda transfer: transfer.get("updated_at", 0), reverse=True)
        for transfer in live + failed[:3]:
            if (self.current_incoming or {}).get("transfer_id") != transfer.get("transfer_id"):
                self.page.append(self.receive_status_card(transfer, details=True))
        if self.delivery:
            name = names.get(self.delivery.get("peer", "").lower(), "Previous device")
            self.page.append(row(name, "Received", button("View files", lambda: self.show_received(self.delivery))))

    def update_recents(self, action, identity, peer=None, title=None, target=None, name=None):
        if not identity or self.app.fixture:
            return
        names = self.recipients()
        transfers = sorted(self.snapshot.get("transfers", []), key=lambda t: t.get("updated_at", 0), reverse=True)
        prior = dict.fromkeys(t["peer"].lower() for t in transfers
                              if t.get("direction") == "Outgoing" and t.get("completed") and not t.get("has_error")
                              and not packet(t) and str(t.get("peer", "")).lower() in names)
        details = self.recent_details(identity)
        def saved(key, display):
            person, device = details.get(key, ("", ""))
            return {"peer": key, "label": display, "person": person, "device": device}
        seed = [saved(key, names[key]) for key in list(prior)[:24]]
        payload = {"owner": identity, "seed": seed, "recipient": saved(peer, title), "target": target, "name": name}
        def loaded(result):
            if identity == self.recipient_owner:
                self.recent_recipients = result
                self.render_recipient_rows()
        self.app.work("blip-recipients", "", lambda: core("blip.recents." + action, payload=payload),
                      loaded, quiet=True, queue=True, on_error=self.app.announce)

    def search_recipients(self, immediate=False):
        term = self.recipient_entry.get_text().strip()
        owner = self.owner(self.snapshot)
        if term.casefold() == self.searched_query.casefold() and (
                not immediate or self.active_search is not None and self.search_lookup is self.active_search):
            return
        if self.search_timer:
            GLib.source_remove(self.search_timer)
            self.search_timer = 0
        self.search_lookup = None
        self.searched_query = term
        self.directory_recipients = []
        self.search_status = ""
        if term and owner and not getattr(self.blip, "iroh", False):
            self.search_status = "Searching Blip…"
            self.search_lookup = (owner, term)
            if immediate:
                self.start_recipient_search(self.search_lookup)
            else:
                self.search_timer = GLib.timeout_add(350, self.start_recipient_search, self.search_lookup)
        self.render_recipient_rows()

    def start_recipient_search(self, lookup):
        self.search_timer = 0
        owner, term = lookup
        if self.active_search is not None or self.search_lookup is not lookup or owner != self.recipient_owner:
            return GLib.SOURCE_REMOVE
        self.active_search = lookup

        def finish(devices, status):
            self.active_search = None
            if self.search_lookup is lookup and owner == self.recipient_owner:
                self.search_lookup = None
                self.directory_recipients = devices
                self.search_status = status
                self.render_recipient_rows()
            elif self.search_lookup is not None and not self.search_timer:
                self.start_recipient_search(self.search_lookup)

        self.app.work("blip-recipients", "", lambda: self.blip.request("search", term),
                      lambda result: finish(result.get("people", []) + result.get("devices", []), ""), quiet=True, queue=True,
                      on_error=lambda error: finish([], error))
        return GLib.SOURCE_REMOVE

    def render_recipient_rows(self):
        clear(self.recipient_rows)
        self.unplaced_sends = self.active_recipient_sends()
        owner = self.recipient_owner
        if not owner:
            return
        known = self.visible_recipients()
        query = self.recipient_entry.get_text().strip()
        if query:
            term = query.casefold()
            matched = {peer: name for peer, name in known.items() if term in name.casefold()}
            emails = {}
            for device in self.snapshot.get("devices", []):
                peer = str(device.get("peer", "")).lower()
                emails[peer] = device.get("contact") or ""
                if peer in known and any(term in str(device.get(field) or "").casefold()
                                         for field in ("contact", "user_name", "name")):
                    matched[peer] = known[peer]
            searched = term == self.searched_query.casefold()
            if searched:
                emails.update((device["peer"].lower(), device.get("contact") or "")
                              for device in self.directory_recipients if device.get("peer"))
                for peer, name in self.names(self.directory_recipients, self.catalog(owner)).items():
                    if peer != owner and not self.is_archived(peer):
                        matched[peer] = name
            people = {peer.partition(":")[0] for peer in matched if person_destination(peer)}
            matched = {peer: name for peer, name in matched.items()
                       if person_destination(peer) or peer.partition(":")[0] not in people}
            if matched:
                self.recipient_rows.append(label("Suggestions", "heading"))
            for peer, name in sorted(matched.items(),
                                     key=lambda item: (emails.get(item[0], "").casefold() != term, item[1].casefold()))[:30]:
                email = emails.get(peer, "")
                self.add_recipient_row(owner, name, peer, email=email if "@" in email and email != name else "")
            if searched and self.search_status:
                self.recipient_rows.append(label(self.search_status))
            elif not matched:
                self.recipient_rows.append(label("No matching people or devices."))
            self.show_unlisted_sends()
            return
        details = self.recent_details(owner)
        catalog = self.catalog(owner)
        account_prefix = owner.partition(":")[0] + ":"
        my_devices = {peer for peer in known if getattr(self.blip, "iroh", False) or peer.startswith(account_prefix)}
        aliases = {entry["peer"]: entry.get("nickname") for entry in self.recent_recipients}
        recents = [entry for entry in self.recent_recipients
                   if not getattr(self.blip, "iroh", False) and not entry.get("archived") and entry["peer"] not in my_devices]
        if recents:
            self.recipient_rows.append(label("Recent recipients", "heading"))
        groups = defaultdict(list)
        for entry in recents:
            groups[entry["peer"].partition(":")[0]].append(entry)
        for account, entries in groups.items():
            first = entries[0]
            grouped = len(entries) > 1
            own = owner.startswith(account + ":")
            live_person = next((details[entry["peer"]][0] for entry in entries
                                if details.get(entry["peer"], ("", ""))[0]), "")
            alias = first.get("person_nickname")
            person = alias or ("Your devices" if own else live_person) or first.get("person") or self.recent_fallback(first)
            if grouped:
                self.add_recipient_row(owner, person, remove=account, nickname=alias, person=True)
            for entry in entries:
                peer = entry["peer"]
                device_name = details.get(peer, ("", ""))[1] or self.device_name({"peer": peer}, catalog)
                name = device_name if grouped else known.get(peer) or self.recipient_name({"peer": peer}, catalog)
                self.add_recipient_row(owner, name, peer if peer in known else None, peer,
                                       nickname=entry.get("nickname"), nested=grouped)
        if my_devices:
            self.recipient_rows.append(label("My devices", "heading"))
            for peer, name in known.items():
                if peer in my_devices:
                    nickname = aliases.get(peer)
                    self.add_recipient_row(owner, name, peer, nickname=nickname, device_shortcut=True)
        listed = my_devices | {entry["peer"] for entry in recents}
        others = [(peer, name) for peer, name in known.items() if peer not in listed]
        if others:
            self.recipient_rows.append(label("Other devices", "heading"))
        for peer, name in others:
            self.add_recipient_row(owner, name, peer, remove=peer)
        archived = [entry for entry in self.recent_recipients if entry.get("archived")]
        if archived:
            entries = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
            captions = self.peer_captions()
            for entry in archived:
                peer = entry["peer"]
                name = captions.get(peer, entry["label"])
                actions = Gtk.Box(spacing=4)
                name_label = label(name)
                name_label.set_hexpand(True)
                actions.append(name_label)
                restore = button("Restore", lambda peer=peer: self.update_recents("restore", owner, target=peer))
                restore.set_tooltip_text("Restore " + name)
                actions.append(restore)
                entries.append(actions)
            section = Gtk.Expander(label="Archived", expanded=self.archives_expanded, child=entries)
            section.connect("notify::expanded", lambda current, _: setattr(self, "archives_expanded", current.get_expanded()))
            self.recipient_rows.append(section)

        self.show_unlisted_sends()

    def active_recipient_sends(self):
        active = defaultdict(list)
        seen = set()
        for item in self.snapshot.get("transfers", []):
            if (item.get("direction") == "Outgoing" and not item.get("dismissed")
                    and not item.get("completed") and not packet(item) and item.get("status") in self.LIVE):
                identifier = item["transfer_id"]
                seen.add(identifier)
                name = next(iter(item.get("item_names") or []), "transfer")
                active[item.get("peer", "").lower()].append((identifier, name, item, False))
        for item in self.snapshot.get("queued", []):
            if item["id"] not in seen:
                active[item["peer"].lower()].append((item["id"], item["label"], item, True))
        for peer in self.preparing_sends:
            active[peer].append((None, "", None, False))
        return active

    def sending_cancellations(self, items):
        return [("Cancel " + name, lambda t=transfer, r=relay: self.cancel_send(t, relay=r))
                for identifier, name, transfer, relay in items if identifier and identifier not in self.cancelling_sends]

    def send_cancel_control(self, items, name):
        if self.is_iroh:
            return None
        actions = self.sending_cancellations(items)
        if not actions:
            return None
        if len(actions) == 1:
            cancel = Gtk.Button(icon_name="window-close-symbolic", tooltip_text="Cancel sending to " + name)
            cancel.update_property([Gtk.AccessibleProperty.LABEL], ["Cancel sending to " + name])
            cancel.connect("clicked", lambda *_: actions[0][1]())
            return cancel
        return menu(actions, "window-close-symbolic", "Cancel sends to " + name)

    def show_unlisted_sends(self):
        for peer, items in reversed(list(self.unplaced_sends.items())):
            name = self.fallback_name(peer)
            controls = [label("Sending", "dim-label")]
            if cancel := self.send_cancel_control(items, name):
                controls.append(cancel)
            self.recipient_rows.prepend(row(name, "", *controls))

    def recent_details(self, owner):
        catalog = self.catalog(owner)
        rows = self.snapshot.get("devices", []) + self.directory_recipients
        result = {}
        for device in rows:
            peer = str(device.get("peer", "")).lower()
            if not exact_peer(peer):
                continue
            person = device.get("user_name") or device.get("contact") or ""
            result[peer] = person, self.device_name(device, catalog)
        return result

    @staticmethod
    def recent_fallback(entry):
        def is_type(value):
            kind, _, suffix = value.partition(" ")
            return kind in {"Desktop", "Laptop", "Tablet", "Phone"} and (not suffix or suffix.isdecimal())
        name, separator, kind = entry["label"].partition(" · ")
        if separator and is_type(kind):
            return name
        return "Device" if is_type(entry["label"]) else entry["label"]

    def rename_recent(self, owner, target, displayed, nickname, person):
        if self.owner(self.snapshot) != owner:
            return
        if not person:
            self.rename_device(owner, target, displayed, None, lambda _: None)
            return
        name = Gtk.Entry(text=nickname or "", placeholder_text=displayed, max_length=80, activates_default=True)
        self.app.dialog("Person name" if person else "Device name", "Save", [name],
                        lambda: self.update_recents("rename", owner, target=target, name=name.get_text()))

    def add_recipient_row(self, owner, name, peer=None, remove=None, nickname=None, person=False, nested=False,
                          device_shortcut=False, email=""):
        controls = Gtk.Box(spacing=4, margin_start=12 if nested else 0)
        peer_key = peer or remove or ""
        editing = self.permission_row == (owner, peer_key)
        items = self.unplaced_sends.pop(peer_key, [])
        if person_destination(peer_key):
            for target in list(self.unplaced_sends):
                if target.startswith(peer_key):
                    items.extend(self.unplaced_sends.pop(target))
        actions = []
        if editing:
            controls.append(self.inline_permissions(owner, peer_key, name))
        elif peer:
            select = button(name, lambda: self.choose_files(peer=peer, owner=owner))
            select.set_child(self.destination_label(name, peer, email))
            select.set_tooltip_text("Send files to " + name + " · " + self.device_availability(peer))
            select.set_hexpand(True)
            controls.append(select)
            drop = Gtk.DropTarget.new(Gdk.FileList.__gtype__, Gdk.DragAction.COPY)
            drop.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
            drop.connect("drop", lambda _, value, x, y: self.drop_on_recipient(owner, peer, value))
            controls.add_controller(drop)
        else:
            name_label = label(name, "heading" if person else None)
            name_label.set_hexpand(True)
            controls.append(name_label)
        if peer:
            actions.append(("Send folder…", lambda: self.choose_files(folder=True, peer=peer, owner=owner)))
        if items:
            controls.append(label("Sending", "dim-label"))
            if cancel := self.send_cancel_control(items, name):
                controls.append(cancel)
        if peer and not editing:
            paste = Gtk.Button(label="Paste", width_request=55, tooltip_text="Paste and send to " + name)
            paste.connect("clicked", lambda *_: self.paste(peer, owner))
            controls.append(paste)
        if device_shortcut:
            def rename():
                if nickname:
                    self.rename_recent(owner, peer, name, nickname, False)
                else:
                    self.rename_device(owner, peer, name, None, lambda _: None)
            actions.append(("Edit name…", rename))
        if remove:
            actions.append(("Edit name…", lambda: self.rename_recent(owner, remove, name, nickname, person)))
            actions.append(("Remove", lambda: self.update_recents("archive", owner, peer=peer, title=name, target=remove)))
        if actions and editing:
            controls.append(menu(actions, title="Options for " + name))
        if peer_key:
            gear = Gtk.Button(icon_name="emblem-system-symbolic", tooltip_text="Sender permissions for " + name)
            gear.update_property([Gtk.AccessibleProperty.LABEL], ["Sender permissions for " + name])

            def toggle(*_):
                if self.recipient_owner == owner:
                    self.permission_row = None if editing else (owner, peer_key)
                    self.render_recipient_rows()

            gear.connect("clicked", toggle)
            controls.append(gear)
        self.recipient_rows.append(controls)

    def inline_permissions(self, owner, sender, name):
        group = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3, hexpand=True)
        group.append(label(name, "heading"))
        saved = self.catalog(owner)
        devices = self.snapshot.get("devices", []) + self.directory_recipients + [{"peer": sender}]
        account = sender.partition(":")[0]
        individual = exact_peer(sender)
        names = {}
        for device in devices:
            peer = device.get("peer", "").lower()
            if exact_peer(peer) and peer != owner and (peer == sender if individual else peer.partition(":")[0] == account):
                names.setdefault(peer, self.device_name(device, saved))
        if not names:
            group.append(label("No known devices yet", "dim-label"))
        for index, (peer, caption) in enumerate(names.items()):
            if not individual:
                group.append(label(caption))
            line = Gtk.Box(spacing=2)
            if index == 0:
                line.append(label("Auto:"))
            for title, key, detail in (("Receive", "files", "Receive files automatically"),
                                       ("Copy", "clipboard", "Copy automatically accepted items"),
                                       ("Open", "links", "Open web links automatically")):
                toggle = Gtk.ToggleButton(label=title, active=bool(saved.get(peer, {}).get(key)),
                                          tooltip_text=detail + " from " + caption)
                toggle.update_property([Gtk.AccessibleProperty.LABEL], [title + " from " + caption])
                toggle.connect("toggled", lambda item, target=peer, flag=key:
                               self.set_inline_permission(owner, target, flag, item.get_active()))
                line.append(toggle)
            group.append(line)
        return group

    def set_inline_permission(self, owner, peer, key, enabled):
        if self.app.fixture or self.owner(self.snapshot) != owner or not exact_peer(peer):
            return
        try:
            stored = read_settings("blip-permissions.json", {})
            permissions = stored.setdefault(owner.partition(":")[0], {}).setdefault(peer, {})
            permissions[key] = enabled
            save_settings("blip-permissions.json", stored)
        except (OSError, RuntimeError) as error:
            self.app.announce(str(error))
            self.render_recipient_rows()

    def drop_on_recipient(self, owner, peer, value):
        if self.owner(self.snapshot) != owner or (peer not in self.visible_recipients()
                and peer not in self.names(self.directory_recipients, self.catalog(owner))):
            return False
        paths = self.app.dropped_paths(value)
        if not paths:
            return False
        self.send(peer, paths, expected_owner=owner)
        return True

    def accept(self, transfer):
        identifier = transfer["transfer_id"]
        self.receive_errors.pop(identifier, None)
        def failed(message):
            self.receive_errors[identifier] = message
            self.present_incoming(transfer, announce=True)
        self.app.work(self.lane, "Receive transfer", lambda: self.blip.request("accept-manual", identifier),
                      lambda _: self.refresh(), on_error=failed)

    def cancel_send(self, transfer, relay=False):
        owner = self.owner(self.snapshot)
        identifier = transfer["id" if relay else "transfer_id"]
        if not owner or identifier in self.cancelling_sends:
            return
        self.cancelling_sends.add(identifier)
        self.render()
        def refresh():
            self.cancelling_sends.discard(identifier)
            self.render()
            self.refresh(quiet=False)
        def cancel():
            if relay:
                result = core("relay.cancel", payload={"self": owner, "id": identifier})
                self.next_relay_discovery = 0
                return result
            return self.blip.request("cancel", owner, identifier)
        self.app.work(self.lane, "Cancel send", cancel,
                      lambda _: refresh(), on_error=lambda _: refresh())

    def receive_status_card(self, transfer, details=False, dismiss=False):
        panel = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4, margin_top=4, margin_bottom=4)
        identifier = transfer["transfer_id"]
        peer = str(transfer.get("peer", "")).lower()
        names = self.peer_captions()
        status = transfer.get("status", "")
        problem = self.receive_errors.get(identifier)
        has_error = bool(transfer.get("has_error"))
        active = status in ("Pending", "Active", "Paused", "ResumeRequested") and not has_error
        caption = "Needs attention" if has_error or problem else {
            "Invited": "Waiting for you", "Pending": "Connecting", "Active": "Receiving",
            "ResumeRequested": "Resuming", "Cancelled": "Cancelled", "Paused": "Paused",
        }.get(status, status)
        controls = []
        outgoing = transfer.get("direction") == "Outgoing"
        if outgoing:
            caption = {"Invited": "Waiting for acceptance", "Active": "Sending",
                       "Paused": "Stored on relay"}.get(status, caption)
        if self.is_iroh and status in ("Invited", "Pending", "Active"):
            controls.append(button("Cancel", lambda: self.cancel_send(transfer)))
        if dismiss:
            close = Gtk.Button(icon_name="window-close-symbolic", tooltip_text="Dismiss incoming transfer")
            close.connect("clicked", lambda *_: self.dismiss_incoming(identifier))
            controls.append(close)
        panel.append(row(names.get(peer) or self.fallback_name(peer), caption, *controls))
        if item_names := transfer.get("item_names"):
            panel.append(label(", ".join(item_names)))
        if has_error:
            code = transfer.get("error_code")
            native = transfer.get("error_message")
            problem = (native + (f" (Blip code {code})" if code else "") if native
                       else f"Blip reported error code {code} without a description." if code
                       else "Blip stopped the transfer without reporting a reason.")
        if problem:
            panel.append(Gtk.Label(label=problem, wrap=True, xalign=0, max_width_chars=40, selectable=True))
        done = max(0, transfer.get("progress") or 0)
        total = max(0, transfer.get("total_bytes") or 0)
        if active or outgoing and status == "Invited" or has_error or status == "Cancelled" and (done or total):
            if total or active and status != "Paused":
                progress = Gtk.ProgressBar()
                progress.update_property([Gtk.AccessibleProperty.LABEL], ["Outgoing transfer progress" if outgoing else "Incoming transfer progress"])
                if total:
                    progress.set_fraction(min(1, done / total))
                else:
                    progress.pulse()
                panel.append(progress)
            caption = (f"{done:,} / {total:,} bytes received · {max(0, total - done):,} remaining"
                       if total else f"{done:,} bytes received · total unavailable")
            if self.is_iroh:
                caption = f"{min(100, done * 100 // total)}%" if total else ""
            if caption:
                panel.append(Gtk.Label(label=caption, wrap=True, xalign=0, max_width_chars=38))
        if not outgoing and status == "Invited" and not has_error:
            panel.append(button("Receive", lambda: self.accept(transfer)))
        if not details and (has_error or problem):
            panel.append(button("Show in Iroh" if self.is_iroh else "Show in Blip", lambda: self.open_incoming_details(transfer)))
        return panel

    def open_incoming_details(self, transfer):
        self.current_incoming = transfer
        self.incoming_details = True
        self.app.activate()
        self.app.stack.set_visible_child_name(self.tab)
        self.present_incoming(transfer)

    def dismiss_incoming(self, identifier):
        self.dismissed_incoming.add(identifier)
        if (self.current_incoming or {}).get("transfer_id") == identifier:
            self.current_incoming = None
            self.incoming_details = False
            self.inline_preview_id = None
            self.incoming_slot.set_visible(False)
            self.incoming_content.set_child(None)
        if self.receive_window and self.receive_window[0] == identifier:
            self.receive_window[1].close()

    def move_incoming_inline(self):
        if self.app.main_window_visible() and self.current_incoming:
            self.present_incoming(self.current_incoming)

    def present_incoming(self, transfer, announce=False):
        identifier = transfer["transfer_id"]
        if identifier in self.dismissed_incoming:
            return
        if (self.current_incoming or {}).get("transfer_id") != identifier:
            self.incoming_details = False
        self.current_incoming = transfer
        if self.app.main_window_visible():
            if self.receive_window:
                self.receive_window[1].close()
            if completed(transfer):
                if self.inline_preview_id != identifier:
                    self.inline_preview_id = identifier
                    self.show_received(transfer, inline=True)
            else:
                self.inline_preview_id = None
                self.incoming_content.set_child(self.receive_status_card(transfer,
                    details=self.incoming_details, dismiss=True))
                self.incoming_slot.set_visible(True)
            return
        if not announce and not self.receive_window:
            return
        if completed(transfer):
            if self.receive_window and not isinstance(self.receive_window[1].get_child(), Gtk.Overlay):
                self.receive_window[1].close()
            self.show_received(transfer, inline=False)
            return
        if self.receive_window and self.receive_window[0] != identifier:
            self.receive_window[1].close()
        if self.receive_window:
            notice = self.receive_window[1]
        else:
            notice = Gtk.Window(application=self.app, title="myDrive · Incoming transfer", resizable=False)
            notice.set_default_size(332, -1)
            self.receive_window = (identifier, notice)
            def closed(window):
                if self.receive_window and self.receive_window[1] is window:
                    self.receive_window = None
                return False
            notice.connect("close-request", closed)
        container = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER, max_content_height=265,
                                      propagate_natural_height=True, margin_start=8, margin_end=8)
        container.set_child(self.receive_status_card(transfer, dismiss=True))
        notice.set_child(container)
        if not notice.get_visible():
            notice.present()

    def show_received(self, transfer, *, inline=None):
        if not completed(transfer):
            return
        identifier = transfer.get("transfer_id")
        if inline is None and not self.app.fixture and self.app.main_window_visible():
            self.dismissed_incoming.discard(identifier)
            self.present_incoming(transfer, announce=True)
            return
        if not inline and self.receive_window:
            active, previous = self.receive_window
            if active == identifier:
                previous.present()
                return previous
            previous.close()

        notice = None if inline else Gtk.Window(application=self.app, title="myDrive · Incoming transfer", resizable=False)
        if notice:
            self.receive_window = (identifier, notice)

        def closed(_):
            if self.receive_window and self.receive_window[1] == notice:
                self.receive_window = None
            return False

        if notice:
            notice.connect("close-request", closed)
        if self.receive_style is None:
            self.receive_style = Gtk.CssProvider()
            self.receive_style.load_from_data(b"""
                .mydrive-receive-stage { background-color: rgba(128, 128, 128, 0.12); border-radius: 8px; }
                .mydrive-receive-overlay { background-color: rgba(0, 0, 0, 0.67); color: white;
                                           border-radius: 7px; padding: 4px 7px; }
                .mydrive-receive-action { color: white; background: rgba(255,255,255,0.13); }
                .mydrive-receive-action:hover { background: rgba(255,255,255,0.27); }
                .mydrive-receive-text { font-family: monospace; }
            """)
            Gtk.StyleContext.add_provider_for_display(self.app.window.get_display(), self.receive_style,
                                                      Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

        stage = Gtk.Overlay(margin_top=6, margin_bottom=6, margin_start=6, margin_end=6)
        stage.add_css_class("mydrive-receive-stage")
        def size_preview(height):
            stage.set_size_request(-1 if inline else 324, height)
            if notice:
                notice.set_default_size(336, height + 12)

        size_preview(254)
        if notice:
            notice.set_child(stage)
        else:
            self.incoming_content.set_child(stage)
            self.incoming_slot.set_visible(True)

        def visible():
            return notice.get_visible() if notice else self.incoming_content.get_child() is stage

        def dismiss():
            if notice:
                notice.close()
            else:
                self.dismiss_incoming(identifier)

        picture = Gtk.Picture(can_shrink=True)
        picture.set_alternative_text("Received file preview")
        stage.set_child(picture)

        placeholder = label("Loading preview…")
        placeholder.set_halign(Gtk.Align.CENTER)
        placeholder.set_valign(Gtk.Align.CENTER)
        stage.add_overlay(placeholder)

        preview = Gtk.Label(xalign=0, yalign=0, wrap=True, lines=9, selectable=True,
                            ellipsize=Pango.EllipsizeMode.END, wrap_mode=Pango.WrapMode.WORD_CHAR,
                            margin_start=13, margin_end=13, margin_top=43, margin_bottom=77,
                            visible=False)
        preview.add_css_class("mydrive-receive-text")
        stage.add_overlay(preview)

        header = Gtk.Box(spacing=8, valign=Gtk.Align.START, margin_start=6, margin_end=6, margin_top=6)
        header.add_css_class("mydrive-receive-overlay")
        peer = transfer.get("peer", "").lower()
        names = self.names(self.snapshot.get("devices", []), self.catalog(self.owner(self.snapshot)))
        sender = label(names.get(peer, self.fallback_name(peer)), "heading")
        sender.set_hexpand(True)
        header.append(sender)
        header.append(label("Received"))
        if inline:
            close = Gtk.Button(icon_name="window-close-symbolic", tooltip_text="Dismiss incoming transfer")
            close.add_css_class("mydrive-receive-action")
            close.connect("clicked", lambda *_: dismiss())
            header.append(close)
        stage.add_overlay(header)

        controls = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=3, valign=Gtk.Align.END,
                           margin_start=6, margin_end=6, margin_bottom=6)
        controls.add_css_class("mydrive-receive-overlay")
        stage.add_overlay(controls)

        items = transfer.get("received_items", [])[:256]
        file_names = [item.get("name") or "File" for item in items]
        title = label(file_names[0] if file_names else "Received file")
        if len(items) > 1:
            picker = Gtk.DropDown.new_from_strings(file_names)
            factory = Gtk.SignalListItemFactory()
            factory.connect("setup", lambda _, cell: cell.set_child(label("")))
            factory.connect("bind", lambda _, cell: cell.get_child().set_text(cell.get_item().get_string()))
            picker.set_factory(factory)
            picker.set_list_factory(factory)
            picker.update_property([Gtk.AccessibleProperty.LABEL], ["Choose received file"])
            controls.append(picker)
        else:
            controls.append(title)

        actions = Gtk.Box(spacing=5)
        controls.append(actions)
        feedback = Gtk.Label(xalign=0, ellipsize=Pango.EllipsizeMode.END, visible=False)
        controls.append(feedback)
        generation = 0

        def update(index):
            nonlocal generation
            generation += 1
            serial = generation
            clear(actions)
            size_preview(254)
            preview.set_visible(False)
            picture.set_paintable(None)
            placeholder.set_visible(True)
            feedback.set_visible(False)
            if index >= len(items):
                placeholder.set_text("File unavailable")
                return
            item = items[index]
            placeholder.set_text("Loading preview…")

            def preview_data():
                path = received_path(item)
                if path is None:
                    return False, None, None
                suffix = path.suffix.lower()
                if path.is_file():
                    if suffix in {".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".tiff", ".tif"}:
                        if path.stat().st_size <= 32 * 1024 * 1024:
                            _, width, height = GdkPixbuf.Pixbuf.get_file_info(str(path))
                            if 0 < width * height <= 100_000_000:
                                pixbuf = GdkPixbuf.Pixbuf.new_from_file_at_scale(str(path), 720, 540, True)
                                return True, pixbuf.apply_embedded_orientation(), None
                    elif is_received_text(item, path):
                        with path.open("rb") as stream:
                            text = decode_text(stream.read(8192), errors="ignore")
                        return True, None, "\n".join(text.splitlines()[:12]) if text else None
                    elif suffix in {".url", ".webloc"}:
                        return True, None, link_url(str(path))
                return True, None, None

            def failed(message):
                if serial == generation and visible():
                    feedback.set_label(message)
                    feedback.set_tooltip_text(message)
                    feedback.set_visible(True)

            def launch(parent=False):
                path = received_path(item)
                if path is None:
                    failed("This received item is unavailable or has moved.")
                    return
                target = path.parent if parent and not path.is_dir() else path
                uri = link_url(str(target)) if not parent and target.suffix.lower() in {".url", ".webloc"} else None
                try:
                    Gio.AppInfo.launch_default_for_uri(uri or Gio.File.new_for_path(str(target)).get_uri(), None)
                    dismiss()
                except GLib.Error as error:
                    failed(error.message)

            def ready(data):
                if serial != generation or not visible():
                    return
                available, image, text = data
                if image is not None:
                    picture.set_paintable(Gdk.Texture.new_for_pixbuf(image))
                    size_preview(min(254, max(178, 324 * image.get_height() // image.get_width())))
                    placeholder.set_visible(False)
                elif text:
                    preview.set_text(text)
                    lines = sum(max(1, (len(line) + 37) // 38) for line in text.splitlines())
                    size_preview(min(254, max(150, 114 + 16 * lines)))
                    preview.set_visible(True)
                    placeholder.set_visible(False)
                else:
                    placeholder.set_text(("Folder" if item.get("is_directory") else "Preview unavailable")
                                         if available else "File unavailable")
                if not available:
                    return
                copy = lambda mode="text": self.copy_received(item, dismiss, feedback, mode=mode)
                text_item = is_received_text(item, Path(item.get("path") or ""))
                for caption, command in (("Open", launch), ("Copy text" if text_item else "Copy", copy)):
                    control = button(caption, command)
                    control.add_css_class("mydrive-receive-action")
                    actions.append(control)
                options = [("Copy path", lambda: copy("path")), ("Open folder", lambda: launch(parent=True))]
                if text_item and not item.get("is_directory"):
                    options.insert(0, ("Copy file", lambda: copy("file")))
                actions.append(menu(options, "pan-down-symbolic", "Received file actions"))

            def preview_failed(error):
                ready((received_path(item) is not None, None, None))
                failed(error)

            self.app.work("blip-recipients", "", preview_data, ready, quiet=True, queue=True, on_error=preview_failed)

        if len(items) > 1:
            picker.connect("notify::selected", lambda child, _: update(child.get_selected()))
        if notice:
            notice.present()
        update(0)
        return notice

    @staticmethod
    def prepare_copy(items, mode="text"):
        selected = items[:256]
        paths = [received_path(item) for item in selected]
        if not paths or any(path is None for path in paths):
            raise OSError("This received item is unavailable or has moved.")
        if mode == "path":
            return str(paths[0]), []
        text = None
        if mode == "text" and all(is_received_text(item, path) for item, path in zip(selected, paths)):
            parts, count = [], 0
            for path in paths:
                part = clipboard_text(path)
                if part is None or count + len(part) > 16 * 1024 * 1024:
                    raise ValueError("This text could not be copied. Use Copy file to keep it as an attachment.")
                parts.append(part)
                count += len(part) + 2
            return "\n\n".join(parts), []
        if mode == "text" and len(paths) == 1 and paths[0].suffix.lower() in {".url", ".webloc"}:
            text = link_url(str(paths[0]))
        return text, paths

    @staticmethod
    def write_copy(clipboard, data):
        text, paths = data
        if text is not None:
            provider = Gdk.ContentProvider.new_for_value(text)
        else:
            uris = "".join(Gio.File.new_for_path(str(path)).get_uri() + "\r\n" for path in paths)
            provider = Gdk.ContentProvider.new_for_bytes("text/uri-list", GLib.Bytes.new(uris.encode()))
        if not clipboard.set_content(provider):
            raise RuntimeError("The received item could not be copied.")

    def copy_automatically(self, transfer, owner):
        peer = transfer["peer"].lower()
        clipboard = self.app.window.get_clipboard()
        changed = False

        def mark_changed(_):
            nonlocal changed
            changed = True

        watch = clipboard.connect("changed", mark_changed)

        def finish(data=None):
            clipboard.disconnect(watch)
            if data and not changed and self.owner(self.snapshot) == owner and self.catalog(owner).get(peer, {}).get("clipboard"):
                try:
                    self.write_copy(clipboard, data)
                except (RuntimeError, GLib.Error) as error:
                    self.app.announce(str(error))

        def failed(message):
            finish()
            if self.owner(self.snapshot) == owner:
                self.app.announce(message)

        self.app.work("blip-recipients", "", lambda: self.prepare_copy(transfer["received_items"]),
                      finish, quiet=True, queue=True, on_error=failed)

    def copy_received(self, item, dismiss, feedback, mode="text"):
        def copy(data):
            self.write_copy(self.app.window.get_clipboard(), data)
            dismiss()

        def failed(message):
            feedback.set_label(message)
            feedback.set_visible(True)

        self.app.work("blip-recipients", "", lambda: self.prepare_copy([item], mode), copy,
                      quiet=True, queue=True, on_error=failed)

    def choose_recipient(self, devices, selected, cancelled=lambda: None):
        box = Gtk.ListBox()
        box.set_selection_mode(Gtk.SelectionMode.NONE)
        entries = list(devices.items())
        if not entries:
            self.app.announce("Choose Add device to pair another computer." if self.is_iroh else "No Blip recipient devices are available.")
            cancelled()
            return
        dialog = Gtk.Dialog(title="Send with Iroh" if self.is_iroh else "Send with Blip", transient_for=self.app.window, modal=True)
        dialog.set_default_size(344, -1)
        dialog.add_button("Cancel", Gtk.ResponseType.CANCEL)
        content = dialog.get_content_area()
        content.set_spacing(4)
        content.append(self.app.scrolled_list(box, height=min(len(entries), 6) * 36 + 2))
        finished = False

        def activate(peer, paste=False):
            nonlocal finished
            if finished:
                return
            finished = True
            dialog.close()
            if paste:
                cancelled()
                self.paste(peer, owner)
            else:
                selected(peer)

        def close(_):
            nonlocal finished
            if not finished:
                finished = True
                cancelled()
            return False

        owner = self.owner(self.snapshot)
        for peer, name in entries:
            controls = Gtk.Box(spacing=4, margin_top=1, margin_bottom=1)
            send = button(name, lambda peer=peer: activate(peer))
            send.set_child(self.destination_label(name, peer))
            send.set_tooltip_text(name + " · " + self.device_availability(peer))
            send.set_hexpand(True)
            paste = Gtk.Button(label="Paste", width_request=55, tooltip_text="Paste and send to " + name)
            paste.connect("clicked", lambda _, peer=peer: activate(peer, paste=True))
            def update_name(updated, send=send, paste=paste, peer=peer):
                send.set_child(self.destination_label(updated, peer))
                paste.set_tooltip_text("Paste and send to " + updated)
            edit = self.rename_button(name, lambda peer=peer, name=name, updated=update_name: self.rename_device(
                owner, peer, name, dialog, updated))
            controls.append(send)
            controls.append(paste)
            controls.append(edit)
            item = Gtk.ListBoxRow(activatable=False, selectable=False, child=controls)
            box.append(item)
        dialog.connect("close-request", close)
        dialog.connect("response", lambda dialog, _: dialog.close())
        self.app.present_dialog(dialog)
        return box

    @staticmethod
    def rename_button(name, action):
        pencil = Gtk.Button(icon_name="document-edit-symbolic", tooltip_text="Rename " + name)
        pencil.connect("clicked", lambda *_: action())
        return pencil

    def rename_device(self, owner, peer, label_text, parent, updated):
        if not owner or self.owner(self.snapshot) != owner or not exact_peer(peer):
            return
        account = owner.partition(":")[0]
        previous = self.catalog(owner).get(peer, {})
        recent = next((r for r in self.recent_recipients if r["peer"] == peer), None)
        name = Gtk.Entry(text=(recent or {}).get("nickname") or previous.get("name", ""),
                         placeholder_text=label_text, max_length=80)
        def save():
            if self.owner(self.snapshot) != owner:
                return
            all_rules = read_settings("blip-permissions.json", {})
            device_rules = all_rules.setdefault(account, {}).setdefault(peer, {})
            nickname = "".join(c for c in name.get_text().strip() if c.isprintable())[:80]
            device_rules["name"] = nickname
            save_settings("blip-permissions.json", all_rules)
            self.update_recent_nickname(owner, peer, nickname)
            names = self.names(self.snapshot.get("devices", []), all_rules[account])
            updated(names.get(peer, nickname or label_text))
            self.render()
        self.app.dialog("Device name", "Save", [name], save, parent=parent)

    def update_recent_nickname(self, owner, peer, nickname):
        recent = next((r for r in self.recent_recipients if r["peer"] == peer), None)
        if recent is not None:
            recent["nickname"] = nickname
            self.update_recents("rename", owner, target=peer, name=nickname)

    def recipients(self):
        identity = self.owner(self.snapshot)
        if not identity or self.error:
            return {}
        devices = [d for d in self.snapshot.get("devices", [])
                   if not d.get("history") and str(d.get("peer", "")).lower() != identity]
        remembered = {row["peer"] for row in self.recent_recipients if not row.get("archived")}
        people = [p for p in self.snapshot.get("people", [])
                  if p.get("recent") or str(p.get("peer", "")).lower() in remembered]
        return self.names(devices + people, self.catalog(identity))

    def is_archived(self, peer):
        return any(entry.get("archived") and entry["peer"] == peer for entry in self.recent_recipients)

    def visible_recipients(self):
        return {peer: name for peer, name in self.recipients().items() if not self.is_archived(peer)}

    def set_up_blip(self):
        def setup():
            return self.blip.monitor(setup=True)

        def done(snapshot):
            self.snapshot, self.error = snapshot, ""
            self.next_poll = 0
            self.render()

        self.app.work(self.lane, "Set up Blip", setup, done)

    def sign_in(self, verifying):
        entry = Gtk.Entry(placeholder_text="Sign-in code" if verifying else "Email address",
                          visibility=not verifying, activates_default=True)

        def accepted():
            value = entry.get_text().strip()
            def register():
                self.blip.sign_in(value, verifying)
                return self.blip.request("poll")

            def done(snapshot):
                self.snapshot, self.error = snapshot, ""
                self.next_poll = 0
                self.render()

            self.app.work(self.lane, "Sign in to Blip" if verifying else "Send Blip sign-in code", register, done)

        dialog = self.app.dialog("Sign in to Blip", "Sign in" if verifying else "Send code", [entry], accepted)
        dialog.set_default_response(Gtk.ResponseType.OK)
        entry.grab_focus()

    def with_send_connection(self, ready, cancelled=lambda: None):
        if self.owner(self.snapshot) and not self.error:
            ready()
            return
        if self.connecting_to_send:
            cancelled()
            return
        self.connecting_to_send = True

        def connected(snapshot):
            self.connecting_to_send = False
            self.snapshot, self.error = snapshot, ""
            self.render()
            if self.owner(snapshot):
                def ready_after_status():
                    ready()
                    return GLib.SOURCE_REMOVE
                GLib.idle_add(ready_after_status)
            else:
                cancelled()
                GLib.idle_add(self.app.announce, "Sign in to Blip once to send files.")

        def failed(_message):
            self.connecting_to_send = False
            cancelled()

        background = self.app.preferences.get("blip_background", True)
        self.app.work(self.lane, "Start Iroh" if self.is_iroh else "Connect to Blip", lambda: self.blip.monitor(background), connected, on_error=failed)

    def choose_files(self, folder=False, peer=None, owner=None):
        action = Gtk.FileChooserAction.SELECT_FOLDER if folder else Gtk.FileChooserAction.OPEN
        def picked(peer):
            expected_owner = owner or self.owner(self.snapshot)
            self.app.files("Choose a folder" if folder else "Choose files", action,
                           lambda paths: self.send(peer, paths, expected_owner), multiple=not folder)
        if peer is not None:
            if owner == self.owner(self.snapshot):
                picked(peer)
        else:
            self.with_send_connection(lambda: self.choose_recipient(self.visible_recipients(), picked))

    def send_dropped(self, paths, cancelled=lambda: None):
        self.with_send_connection(
            lambda: self.choose_recipient(
                self.visible_recipients(), lambda peer: self.send(peer, paths), cancelled
            ),
            cancelled,
        )

    def send(self, peer, paths, expected_owner=None, cancelled=lambda: None):
        sender = self.owner(self.snapshot)
        current = {**self.names(self.directory_recipients, self.catalog(sender)), **self.recipients()}
        if not sender or (expected_owner is not None and sender != expected_owner) or peer not in current:
            cancelled()
            self.app.announce("Wait for the device list to update, then choose the device again.")
            return
        def dispatch():
            fresh = self.blip.request("poll")
            identity = self.owner(fresh)
            own = identity.partition(":")[0]
            devices = [d for d in fresh.get("devices", []) if not d.get("history")]
            destinations = fresh.get("people", []) if person_destination(peer) else devices
            target = next((d for d in destinations if d.get("peer", "").lower() == peer), None)
            if identity != sender or not target:
                raise RuntimeError("The selected recipient is unavailable.")
            approved = {p for p, rule in self.catalog(identity).items() if exact_peer(p) and rule.get("files")}
            if peer in approved and target.get("online") is False and target.get("can_relay") and peer.startswith(own + ":"):
                relays = [d["peer"] for d in devices if d.get("can_relay") and d.get("online") is True
                          and d["peer"] in approved and d["peer"].startswith(own + ":") and d["peer"] not in {identity, peer}]
                if relays:
                    result = core("relay.stage", payload={"self": identity, "target": peer, "relay": relays[0],
                                                         "alternatives": relays[1:], "paths": paths})
                    self.next_relay_discovery = 0
                    return result
            return self.blip.send(peer, paths)
        def finished(error=None):
            self.preparing_sends[peer] -= 1
            if not self.preparing_sends[peer]:
                del self.preparing_sends[peer]
            self.render_recipient_rows()
            if error:
                self.app.announce(error)
            else:
                self.update_recents("remember", sender, peer=peer, title=current[peer])
                self.refresh()
            self.app.record("Send with Iroh" if self.is_iroh else "Send with Blip", not error)

        self.preparing_sends[peer] += 1
        self.render_recipient_rows()
        self.app.work(self.lane, "Send with Iroh" if self.is_iroh else "Send with Blip", dispatch, lambda _: finished(), quiet=True, queue=True, on_error=finished)

    def paste(self, peer=None, owner=None):
        def got_text(clipboard, result):
            try:
                text = clipboard.read_text_finish(result)
            except GLib.Error:
                text = None
            if not text:
                self.app.announce("Copy text or a web link, then try Paste and send again.")
                return
            if len(text.encode()) > 1024 * 1024:
                self.app.announce("Copy a smaller text selection or send it as a file.")
                return
            staging = DATA / "Blip" / "outbox"
            staging.mkdir(parents=True, mode=0o700, exist_ok=True)
            folder = Path(tempfile.mkdtemp(prefix="clipboard-", dir=staging))
            lines = [line.strip() for line in text.splitlines() if line.strip()]
            paths = []
            if 0 < len(lines) <= 16 and all(urlsplit(line).scheme in ("https", "http") and
                                           not any(c.isspace() or ord(c) < 32 for c in line) for line in lines):
                for index, line in enumerate(lines, 1):
                    path = folder / f"Clipboard link {index}.url"
                    path.write_text(f"[InternetShortcut]\nURL={line}\n", encoding="utf-8")
                    paths.append(str(path))
            else:
                path = folder / "Clipboard text.txt"
                path.write_text(text, encoding="utf-8")
                paths.append(str(path))
            def cleanup():
                for path in paths:
                    Path(path).unlink(missing_ok=True)
                folder.rmdir()
            if peer:
                self.send(peer, paths, owner, cleanup)
            else:
                self.send_dropped(paths, cleanup)
        self.app.window.get_clipboard().read_text_async(None, got_text)

    def permissions(self, sender=None, title=None, owner=None):
        identity = self.owner(self.snapshot)
        if owner and identity != owner:
            return
        if not identity:
            self.app.announce("Wait for Iroh to start." if self.is_iroh else "Connect Blip before choosing sender permissions.")
            return
        saved = self.catalog(identity)
        devices = self.snapshot.get("devices", [])
        if sender:
            devices = devices + self.directory_recipients
        names = self.names(devices, saved, show_device=True)
        if exact_peer(sender) and sender not in names:
            names[sender] = title or self.fallback_name(sender)
        group = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        handoff = Gtk.CheckButton(label="Automatic handoff", active=bool(saved.get("_relay", {}).get("enabled")))
        if not sender and not getattr(self.blip, "iroh", False):
            handoff.set_tooltip_text("Relay myDrive sends between your devices with Receive files enabled")
            group.append(handoff)
        by_peer = {d["peer"].lower(): d for d in devices if exact_peer(d.get("peer"))}
        fields = {}
        for peer, device_title in names.items():
            if peer == identity or not exact_peer(peer):
                continue
            if sender and (peer != sender if exact_peer(sender) else peer.partition(":")[0] != sender.rstrip(":")):
                continue
            previous = saved.get(peer, {})
            device = by_peer.get(peer)
            if device:
                name = self.device_name(device, saved)
                if name in ("Desktop", "Laptop", "Phone", "Tablet", "Device", "Previous device", ""):
                    name = "Unnamed " + peer[-6:]
                person = self.person_name(device)
                device_title = person + " \u00b7 " + name if person and person != name else name
            recent = next((r for r in self.recent_recipients if r["peer"] == peer), None)
            existing = (recent or {}).get("nickname") or previous.get("name", "")
            name = Gtk.Entry(text=existing, placeholder_text=device_title, visible=False, max_length=80)
            name.set_tooltip_text("Local label for " + device_title)
            files = Gtk.CheckButton(label="Receive files", active=bool(previous.get("files")))
            links = Gtk.CheckButton(label="Open links", active=bool(previous.get("links")))
            clipboard = Gtk.CheckButton(label="Copy to clipboard", active=bool(previous.get("clipboard")))
            clipboard.set_tooltip_text("Copy transfers myDrive accepts automatically from this device")
            checks = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
            checks.append(files)
            checks.append(links)
            checks.append(clipboard)
            heading = Gtk.Box(spacing=4)
            caption = label(device_title, "heading")
            caption.set_hexpand(True)
            heading.append(caption)
            def edit_name(field=name):
                field.set_visible(True)
                field.grab_focus()
            heading.append(self.rename_button(device_title, edit_name))
            popover = Gtk.Popover(child=checks)
            actions = Gtk.MenuButton(popover=popover, tooltip_text="Permissions for " + device_title)
            def summarize(_=None, items=(files, links, clipboard), button=actions):
                count = sum(item.get_active() for item in items)
                button.set_label(f"{count} on" if count else "Ask")
            for item in (files, links, clipboard):
                item.connect("toggled", summarize)
            summarize()
            heading.append(actions)
            group.append(heading)
            group.append(name)
            fields[peer] = (name, files, links, clipboard, existing)
        if not fields:
            group.append(label("No known devices for this sender yet." if sender else "No senders available yet."))
        def save():
            if self.owner(self.snapshot) != identity:
                return
            all_rules = read_settings("blip-permissions.json", {})
            account = identity.partition(":")[0]
            rules = all_rules.setdefault(account, {})
            if not sender:
                rules["_relay"] = {"enabled": handoff.get_active()}
                self.next_relay_discovery = 0
            changed = []
            for peer, (name, files, links, clipboard, existing) in fields.items():
                text = "".join(c for c in name.get_text().strip() if c.isprintable())[:80]
                rules[peer] = {"name": text, "files": files.get_active(), "links": links.get_active(),
                               "clipboard": clipboard.get_active()}
                if text != existing:
                    changed.append((peer, text))
            save_settings("blip-permissions.json", all_rules)
            for peer, name in changed:
                self.update_recent_nickname(identity, peer, name)
            self.render()
        self.app.dialog(title or "Sender permissions", "Save", [self.app.scrolled_list(group, height=260)], save)
