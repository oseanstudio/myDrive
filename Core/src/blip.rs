pub(crate) mod activity;
#[cfg(not(target_os = "macos"))]
pub(crate) mod downloads;
#[cfg(windows)]
#[path = "blip/host_windows.rs"]
mod host;
#[cfg(target_os = "linux")]
#[path = "blip/host_linux.rs"]
mod host;
#[cfg(target_os = "macos")]
pub(crate) mod mac;
mod rpc;
mod state;
mod standby;
pub(crate) use state::account_destination;

use crate::automation::uuid;
use rpc::{field, number, string, Result};
use serde_json::{json, Value};
use state::Snapshot;
#[cfg(not(target_os = "macos"))]
use std::collections::{BTreeSet, HashSet};
use std::ffi::OsString;
use std::fs;
#[cfg(not(target_os = "macos"))]
use std::fs::OpenOptions;
#[cfg(not(target_os = "macos"))]
use std::io::BufRead;
use std::io::{self, Read, Write};
#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, MetadataExt};
#[cfg(windows)]
use std::os::windows::fs::MetadataExt;
#[cfg(windows)]
use std::os::windows::io::{AsRawHandle, FromRawHandle};
use std::path::{Path, PathBuf};
#[cfg(not(target_os = "macos"))]
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};
#[cfg(windows)]
use windows_sys::Win32::Foundation::{DuplicateHandle, DUPLICATE_SAME_ACCESS};
#[cfg(windows)]
use windows_sys::Win32::System::Console::{
    GetStdHandle, SetStdHandle, STD_ERROR_HANDLE, STD_OUTPUT_HANDLE,
};
#[cfg(windows)]
use windows_sys::Win32::System::Threading::GetCurrentProcess;

#[cfg(not(target_os = "macos"))]
const SERVER: &str = "https://prod.blip.net";
#[cfg(not(target_os = "macos"))]
const PLATFORM: &str = if cfg!(windows) { "Windows" } else { "Linux" };
#[cfg(not(target_os = "macos"))]
const PROFILE_MARKER: &str = "mydrive-profile.json";
const RECIPIENT_SEARCH: &str = "6971d326-6e6d-4915-aed7-581eafa9b26d";

struct Arguments {
    command: String,
    profile: PathBuf,
    desktop: bool,
    peer: Option<String>,
    id: Option<String>,
    name: Option<String>,
    files: Vec<PathBuf>,
    execute: bool,
}

impl Arguments {
    fn parse(mut args: impl Iterator<Item = OsString>) -> Result<Self> {
        let command = args
            .next()
            .and_then(|arg| arg.into_string().ok())
            .ok_or("invalid_command")?;
        let mut result = Self {
            command,
            profile: PathBuf::new(),
            desktop: false,
            peer: None,
            id: None,
            name: None,
            files: Vec::new(),
            execute: false,
        };
        while let Some(option) = args.next() {
            match option.to_str() {
                Some("--") => {
                    result.files = args.map(PathBuf::from).take(257).collect();
                    break;
                }
                Some("--profile") if result.profile.as_os_str().is_empty() => {
                    result.profile = args.next().map(PathBuf::from).ok_or("invalid_command")?;
                }
                Some("--desktop") if !result.desktop => result.desktop = true,
                Some("--execute") if !result.execute => result.execute = true,
                Some("--peer") if result.peer.is_none() => result.peer = Some(text_arg(&mut args)?),
                Some("--id") if result.id.is_none() => result.id = Some(text_arg(&mut args)?),
                Some("--name") if result.name.is_none() => result.name = Some(text_arg(&mut args)?),
                _ => return Err("invalid_command"),
            }
        }
        if (!cfg!(target_os = "macos") && !result.profile.is_absolute()) || result.files.len() > 256
        {
            return Err("invalid_command");
        }
        Ok(result)
    }
}

fn text_arg(args: &mut impl Iterator<Item = OsString>) -> Result<String> {
    args.next()
        .and_then(|value| value.into_string().ok())
        .ok_or("invalid_command")
}

struct Session {
    profile: PathBuf,
    #[cfg(not(target_os = "macos"))]
    cache: PathBuf,
    #[cfg(not(target_os = "macos"))]
    state: PathBuf,
    #[cfg(not(target_os = "macos"))]
    lock: PathBuf,
    socket: PathBuf,
    inbox: PathBuf,
    #[cfg(not(target_os = "macos"))]
    download_settings_root: Option<PathBuf>,
    #[cfg(target_os = "macos")]
    custom_inbox: bool,
    desktop: bool,
}

impl Session {
    #[cfg(not(target_os = "macos"))]
    fn new(local: &Path, profile: PathBuf, desktop: bool) -> Self {
        #[cfg(windows)]
        let (cache, state, lock) = if desktop {
            (
                local.join("Temp/net.blip.desktop"),
                local.join("net.blip.desktop"),
                "desktop-host.lock",
            )
        } else {
            (profile.join("cache"), profile.join("state"), "host.lock")
        };
        #[cfg(target_os = "linux")]
        let (cache, state, lock) = if desktop {
            (
                state::xdg_path("XDG_CACHE_HOME", ".cache").join("net.blip.desktop"),
                local.join("net.blip.desktop"),
                "desktop-host.lock",
            )
        } else {
            (
                state::runtime_dir().join("standalone"),
                profile.join("state"),
                "host.lock",
            )
        };
        #[cfg(windows)]
        let inbox = profile.join("downloads");
        #[cfg(target_os = "linux")]
        let inbox = local.join("myDrive/Blip/downloads");
        let root = local.join("myDrive");
        #[cfg(windows)]
        let download_settings_root = (profile == root.join("Blip")
            || profile.to_string_lossy().eq_ignore_ascii_case(&root.join("Blip").to_string_lossy()))
            .then_some(root);
        #[cfg(target_os = "linux")]
        let download_settings_root = Some(root);
        Self {
            inbox,
            download_settings_root,
            socket: cache.join("sock"),
            lock: profile.join(lock),
            profile,
            cache,
            state,
            desktop,
        }
    }

    fn snapshot(&self) -> Result<Snapshot> {
        Snapshot::read(&self.socket, self.desktop, &self.receive_inbox()?)
    }

    fn receive_inbox(&self) -> Result<PathBuf> {
        #[cfg(not(target_os = "macos"))]
        if let Some(root) = &self.download_settings_root {
            return downloads::inbox(root);
        }
        Ok(self.inbox.clone())
    }

    fn dispatch(&self, event: &str, payload: Vec<u8>) -> Result<()> {
        let name = format!("type.googleapis.com/event.{event}");
        let any = [string(1, &name), field(2, &payload)].concat();
        rpc::call(&self.socket, "/rpc.Service/Dispatch", &field(1, &any)).map(|_| ())
    }

    fn search(&self, owner: &Value, input: Option<&str>) -> Result<Value> {
        let query = input_value(input, 1024, "invalid_search")?;
        let query = query.trim();
        if !state::safe_text(query, 254) || query.len() > 1024 {
            return Err("invalid_search");
        }
        self.dispatch("AbandonSearch", string(1, RECIPIENT_SEARCH))?;
        self.dispatch(
            "Search",
            [string(1, RECIPIENT_SEARCH), string(2, query)].concat(),
        )?;
        let deadline = Instant::now() + Duration::from_secs(7);
        while Instant::now() < deadline {
            let payload = rpc::call(&self.socket, "/rpc.Service/GetState", &[])?;
            if let Some((status, peers)) = state::search_result(&payload, RECIPIENT_SEARCH, query)?
            {
                if status == 2 {
                    return Err("search_unavailable");
                }
                // Empty/offline results are valid. Retain the native selection so
                // an exact result is still available when the file picker closes.
                if status == 3 {
                    let snapshot = Snapshot::decode(&payload, self.desktop, &self.receive_inbox()?)?;
                    if snapshot.status["user_id"] != owner["user_id"]
                        || snapshot.status["device_id"] != owner["device_id"]
                    {
                        return Err("sign_in_required");
                    }
                    return Ok(snapshot.directory(&peers));
                }
            }
            thread::sleep(Duration::from_millis(300));
        }
        Err("search_unavailable")
    }

    #[cfg(not(target_os = "macos"))]
    fn start(&self, library: &Path) -> Result<Option<host::Host>> {
        let host = match host::Host::start(library, &self.cache, &self.state, SERVER, &self.lock) {
            Ok(host) => Some(host),
            Err("host_already_running") => None,
            Err(error) => return Err(error),
        };
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            if self.snapshot().is_ok() {
                return Ok(host);
            }
            thread::sleep(Duration::from_millis(150));
        }
        Err("native_connection_unavailable")
    }

    #[cfg(not(target_os = "macos"))]
    fn serve(&self, library: &Path, output: &mut impl Write) -> Result<()> {
        let mut host = self.start(library)?;
        let mut policy = SeparatePolicy::default();
        if !self.desktop && host.is_some() {
            let inbox = self.receive_inbox()?;
            fs::create_dir_all(inbox.parent().ok_or("profile_unavailable")?)
                .map_err(|_| "profile_unavailable")?;
            create_plain_directory(&inbox)?;
            self.dispatch("TransferSetAutoAccept", number(1, 0))?;
            self.dispatch(
                "TransferSetCustomDefaultSavePath",
                string(1, path_text(&inbox)?),
            )?;
        }
        self.configure(host.is_some(), &mut policy)?;
        emit(
            output,
            &json!({
                "ok": true, "event": "host_ready", "desktop_session": self.desktop,
                "background": true, "poll_pipe": true,
            }),
        )?;
        let (commands, control) = mpsc::sync_channel::<String>(4);
        // A CLI parent closes stdin to stop; the tray sends STOP explicitly.
        thread::spawn(move || {
            let mut input = io::stdin().lock();
            loop {
                let mut line = String::new();
                match input.by_ref().take(128).read_line(&mut line) {
                    Ok(1..) if line.ends_with('\n') && commands.send(line).is_ok() => {}
                    _ => break,
                }
            }
        });
        let maintenance_interval = Duration::from_secs(2);
        let mut next_maintenance = Instant::now() + maintenance_interval;
        #[cfg(windows)]
        let mut next_invite = (!self.desktop && self.profile.ends_with("standby"))
            .then(Instant::now);
        #[cfg(windows)]
        let mut watched = HashSet::new();
        loop {
            let message = if self.desktop && host.is_some() {
                control
                    .recv()
                    .map_err(|_| mpsc::RecvTimeoutError::Disconnected)
            } else {
                let wake = next_maintenance;
                #[cfg(windows)]
                let wake = next_invite.map_or(wake, |at| at.min(wake));
                control.recv_timeout(wake.saturating_duration_since(Instant::now()))
            };
            match message {
                Ok(line) if line.trim_end() == "STOP" => break,
                Ok(line) => {
                    let Some(id) = line.trim_end().strip_prefix("POLL ").filter(|id| {
                        id.len() == 32 && id.bytes().all(|byte| byte.is_ascii_hexdigit())
                    }) else {
                        continue;
                    };
                    let mut result = match self.snapshot() {
                        Ok(snapshot) => snapshot.poll(),
                        Err(error) => json!({"ok": false, "error": error}),
                    };
                    result["event"] = json!("poll_result");
                    result["request_id"] = json!(id);
                    emit(output, &result)?;
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
            #[cfg(windows)]
            if next_invite.is_some_and(|at| Instant::now() >= at) {
                // Errors fall back to the normal tray tick and its error reporting.
                if host.is_some() {
                    let _ = standby::check_invites(self, &mut watched);
                }
                next_invite = Some(Instant::now() + Duration::from_millis(120));
            }
            if Instant::now() >= next_maintenance {
                next_maintenance = Instant::now() + maintenance_interval;
                if !self.desktop && host.is_some() {
                    if let Err(error) = self.configure(true, &mut policy) {
                        if error == "receive_policy_unconfirmed" {
                            emit(output, &json!({"ok": false, "event": error}))?;
                        }
                        return Err(error);
                    }
                } else if host.is_none() && rpc::connect(&self.socket).is_err() {
                    host = self.start(library)?;
                    self.configure(host.is_some(), &mut policy)?;
                }
            }
        }
        Ok(())
    }

    #[cfg(not(target_os = "macos"))]
    fn configure(&self, owner: bool, policy: &mut SeparatePolicy) -> Result<()> {
        if !owner {
            return Ok(());
        }
        let snapshot = self.snapshot()?;
        if snapshot.app_id_missing {
            let agent = [
                string(101, PLATFORM),
                number(102, 5),
                string(200, PLATFORM),
                string(
                    300,
                    if self.desktop {
                        "net.blip.desktop"
                    } else {
                        "mydrive.blip.poc"
                    },
                ),
                string(301, if self.desktop { "Blip" } else { "myDrive" }),
                string(302, "1.2.8"),
                string(304, "1"),
            ]
            .concat();
            self.dispatch("SetUserAgent", field(1, &agent))?;
        }
        if self.desktop {
            return Ok(());
        }
        let verified = snapshot.status["native_auto_accept_disabled"] == true;
        if snapshot.status["authenticated"] != true || verified {
            policy.verification_deadline = None;
        }
        if snapshot.status["authenticated"] == true && !verified {
            if let Some(deadline) = policy.verification_deadline {
                if Instant::now() >= deadline {
                    return Err("receive_policy_unconfirmed");
                }
                return Ok(());
            }
            self.dispatch("TransferSetAutoAccept", number(1, 0))?;
            self.dispatch(
                "TransferSetCustomDefaultSavePath",
                string(1, path_text(&self.receive_inbox()?)?),
            )?;
            policy.verification_deadline = Some(Instant::now() + Duration::from_secs(5));
        }
        if verified {
            let trusted = trusted_peers(&self.profile)?;
            policy
                .accepted
                .retain(|id| snapshot.transfer(id).is_some_and(waiting));
            for transfer in snapshot.transfers.iter().filter(|item| waiting(item)) {
                let peer = transfer["peer"].as_str().unwrap_or_default();
                let id = transfer["transfer_id"].as_str().unwrap_or_default();
                if trusted.contains(peer) && !policy.accepted.contains(id) {
                    self.request_acceptance(id, self.isolate_incoming(&activity::owner(&snapshot), transfer))?;
                    policy.accepted.insert(id.into());
                }
            }
        }
        Ok(())
    }

    fn isolate_incoming(&self, owner: &str, transfer: &Value) -> bool {
        // Standby cleanup and relay custody checks require a dedicated directory.
        // Ordinary desktop transfers use Blip's native filename conflict handling.
        #[cfg(windows)]
        if self.download_settings_root.is_none() {
            return true;
        }
        cfg!(target_os = "linux") || self.profile.ends_with("standby")
            || crate::relay::is_transfer_packet(owner, transfer)
    }

    fn request_acceptance(&self, id: &str, isolate: bool) -> Result<()> {
        if !uuid(id) {
            return Err("invalid_transfer_id");
        }
        #[cfg(target_os = "macos")]
        mac::prepare_receive_root(self)?;
        let inbox = self.receive_inbox()?;
        #[cfg(not(target_os = "macos"))]
        {
            if inbox == self.inbox {
                fs::create_dir_all(inbox.parent().ok_or("receive_downloads_unavailable")?)
                    .map_err(|_| "receive_downloads_unavailable")?;
            }
            create_plain_directory(&inbox).map_err(|_| "receive_downloads_unavailable")?;
        }
        let destination = if isolate {
            let directory = inbox.join(id);
            #[cfg(target_os = "macos")]
            mac::prepare_inbox(&directory)?;
            #[cfg(not(target_os = "macos"))]
            create_plain_directory(&directory).map_err(|_| "receive_downloads_unavailable")?;
            directory
        } else {
            inbox
        };
        self.dispatch(
            "TransferAcceptanceRequested",
            [string(1, id), string(2, path_text(&destination)?)].concat(),
        )
    }

    fn accept(&self, args: &Arguments, initial: Snapshot) -> Result<Value> {
        let id = args
            .id
            .as_deref()
            .filter(|id| uuid(id) && args.execute)
            .ok_or("invalid_transfer_id")?;
        let mut last = "Missing".to_owned();
        if let Some(item) = initial.transfer(id) {
            last = item["status"]
                .as_str()
                .unwrap_or("UnknownStatus")
                .to_owned();
            if receiving(item) {
                return Ok(
                    json!({"ok": true, "phase": "already_receiving", "native_status": last, "completed": last == "Completed"}),
                );
            }
            if waiting(item) {
                // A manual Receive confirms this invitation. It uses its own
                // checked directory and does not depend on automatic setup.
                if args.command == "accept"
                    && !self.desktop
                    && initial.status["native_auto_accept_disabled"] != true
                {
                    return Err("receive_policy_unconfirmed");
                }
                let isolate = self.isolate_incoming(&activity::owner(&initial), item);
                self.request_acceptance(id, isolate)?;
                let deadline = Instant::now() + Duration::from_secs(5);
                while Instant::now() < deadline {
                    let latest = self.snapshot()?;
                    if let Some(item) = latest.transfer(id) {
                        last = item["status"]
                            .as_str()
                            .unwrap_or("UnknownStatus")
                            .to_owned();
                        if receiving(item) {
                            return Ok(
                                json!({"ok": true, "phase": "receiving_confirmed", "native_status": last, "completed": last == "Completed"}),
                            );
                        }
                        if item["has_error"] == true || last == "Cancelled" {
                            break;
                        }
                    }
                    thread::sleep(Duration::from_millis(125));
                }
                return Ok(
                    json!({"ok": false, "phase": "acceptance_unconfirmed", "error": "acceptance_unconfirmed", "native_status": last}),
                );
            }
        }
        Ok(json!({"ok": false, "error": "accept_not_waiting", "native_status": last}))
    }

    fn cancel_send(&self, args: &Arguments, initial: &Snapshot) -> Result<Value> {
        let id = args
            .id
            .as_deref()
            .filter(|id| uuid(id) && args.execute)
            .ok_or("invalid_transfer_id")?;
        let transfer = initial
            .transfer(id)
            .filter(|transfer| transfer["direction"] == "Outgoing")
            .ok_or("cancel_not_active")?;
        if transfer["status"] == "Cancelled" {
            return Ok(json!({"ok": true, "native_status": "Cancelled"}));
        }
        if transfer["completed"] == true
            || transfer["dismissed"] == true
            || !matches!(
                transfer["status"].as_str(),
                Some(
                    "Created"
                        | "InviteRequested"
                        | "Invited"
                        | "Pending"
                        | "Active"
                        | "Paused"
                        | "ResumeRequested"
                )
            )
        {
            return Err("cancel_not_active");
        }
        self.dispatch("TransferCancellationRequested", string(1, id))?;
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            let current = self.snapshot()?;
            if activity::owner(&current) != activity::owner(initial) {
                return Err("sign_in_required");
            }
            if let Some(transfer) = current.transfer(id) {
                if transfer["status"] == "Cancelled" {
                    if let Ok(data) = crate::automation::user_data() {
                        let _ = activity::result(
                            &data,
                            &activity::owner(initial),
                            id,
                            "Cancelled",
                            None,
                        );
                    }
                    return Ok(json!({"ok": true, "native_status": "Cancelled"}));
                }
                if transfer["completed"] == true {
                    return Err("cancel_not_active");
                }
            }
            thread::sleep(Duration::from_millis(125));
        }
        Err("cancel_unconfirmed")
    }

    fn publish_name(&self, args: &Arguments, snapshot: &Snapshot) -> Result<Value> {
        let name = args
            .name
            .as_deref()
            .map(str::trim)
            .filter(|name| state::registered_device_name(name))
            .ok_or("invalid_device_name")?;
        let device = snapshot.status["device_id"]
            .as_str()
            .filter(|device| uuid(device))
            .ok_or("sign_in_required")?;
        if snapshot.status["current_device_named"] == true {
            return Ok(json!({"ok": true, "status": "already_named"}));
        }
        self.dispatch(
            "UpdateDevice",
            [string(1, device), string(2, name)].concat(),
        )?;
        Ok(json!({"ok": true, "status": "requested"}))
    }

    fn send(&self, args: &Arguments, snapshot: Snapshot) -> Result<Value> {
        let peer = args.peer.as_deref().ok_or("invalid_peer")?;
        let exact = snapshot
            .destination(peer)
            .ok_or("invalid_peer_or_selection")?;
        let (user, device) = if let Some((user, device)) = state::peer_id(exact) {
            (user, Some(device))
        } else {
            (
                state::account_destination(exact).ok_or("invalid_peer")?,
                None,
            )
        };
        if !args.execute
            || args.files.is_empty()
            || (snapshot.status["user_id"]
                .as_str()
                .is_some_and(|own| own.eq_ignore_ascii_case(user))
                && device.is_none_or(|device| {
                    snapshot.status["device_id"]
                        .as_str()
                        .is_some_and(|own| own.eq_ignore_ascii_case(device))
                }))
        {
            return Err("invalid_peer_or_selection");
        }
        let id = match args.id.as_deref() {
            Some(id) if uuid(id) => id.to_owned(),
            Some(_) => return Err("invalid_transfer_id"),
            None => random_id()?,
        };
        if snapshot.transfers.iter().any(|item| {
            item["transfer_id"]
                .as_str()
                .is_some_and(|existing| existing.eq_ignore_ascii_case(&id))
        }) {
            return Err("transfer_id_exists");
        }
        let base = string(1, &id);
        let mut peer_fields = string(1, user);
        if let Some(device) = device {
            peer_fields.extend(string(2, device));
        }
        let route = [base.clone(), field(2, &peer_fields)].concat();
        let mut content = base;
        let mut paths = Vec::with_capacity(args.files.len());
        for path in &args.files {
            let path = fs::canonicalize(path).map_err(|_| "file_unavailable")?;
            if !path.is_file() && !path.is_dir() {
                return Err("file_unavailable");
            }
            content.extend(string(2, &crate::syncthing::friendly_path(&path)));
            paths.push(path);
        }
        let owner = activity::owner(&snapshot);
        let data = crate::automation::user_data().ok().filter(|_| {
            !paths.iter().any(|path| {
                path.components().any(|part| {
                    part.as_os_str()
                        .to_string_lossy()
                        .starts_with("mydrive-relay-v1.")
                })
            })
        });
        if let Some(data) = &data {
            if activity::record(data, &owner, exact, &id, &paths, false)
                == Err("transfer_id_exists")
            {
                return Err("transfer_id_exists");
            }
        }
        let dispatch = self
            .dispatch("TransferCreateRequested", route.clone())
            .and_then(|()| self.dispatch("TransferAddContentRequested", content))
            .and_then(|()| self.dispatch("TransferInviteRequested", route));
        if let Some(data) = &data {
            let (status, error) = match dispatch {
                Ok(()) => ("Waiting for recipient", None),
                Err(error) => ("Send not confirmed", Some(error_message(error))),
            };
            let _ = activity::result(data, &owner, &id, status, error);
        }
        dispatch?;
        Ok(
            json!({"ok": true, "phase": "dispatch_requested", "transfer_id": id, "completed": false}),
        )
    }

    fn registration(&self, verify: bool, initial: Snapshot, input: Option<&str>) -> Result<Value> {
        if self.desktop || initial.status["authenticated"] == true {
            return Err("invalid_command");
        }
        #[cfg(not(target_os = "macos"))]
        let marker = profile_marker(&self.profile)?;
        #[cfg(not(target_os = "macos"))]
        let name = marker["name"]
            .as_str()
            .filter(|name| state::safe_text(name, 160))
            .ok_or("profile_unavailable")?;
        #[cfg(target_os = "macos")]
        let name = match self.profile.file_name().and_then(|n| n.to_str()) {
            Some("destination") => "XOX",
            Some("standby") => "myDrive relay",
            _ => "myDrive on Mac",
        };
        let input = input_value(input, 256, "invalid_sign_in_input")?;
        let input = input.trim();
        if verify {
            if !(4..=16).contains(&input.len())
                || !input
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
            {
                return Err("invalid_sign_in_input");
            }
            #[cfg(not(target_os = "macos"))]
            let id = marker["deviceId"]
                .as_str()
                .filter(|id| uuid(id))
                .ok_or("profile_unavailable")?;
            #[cfg(target_os = "macos")]
            let id = mac::registration_device(&self.profile)?;
            self.dispatch(
                "RegistrationRequested",
                [
                    string(1, input),
                    string(2, id.as_ref()),
                    string(3, name),
                    number(4, 5),
                ]
                .concat(),
            )?;
        } else {
            if !state::email(input) {
                return Err("invalid_sign_in_input");
            }
            self.dispatch(
                "SendRegistrationCodeRequested",
                [string(1, input), string(2, name)].concat(),
            )?;
        }
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            let snapshot = self.snapshot()?;
            if verify && snapshot.status["authenticated"] == true {
                #[cfg(target_os = "macos")]
                let _ = mac::configure_receive(self);
                return Ok(snapshot.status);
            }
            if snapshot.registration_failed {
                return Err("registration_failed");
            }
            if !verify && snapshot.status["registration"] == "CODE_SENT" {
                return Ok(json!({"ok": true, "phase": "code_sent"}));
            }
            thread::sleep(Duration::from_millis(150));
        }
        Err("registration_unconfirmed")
    }
}

fn input_value(input: Option<&str>, max: usize, error: &'static str) -> Result<String> {
    let mut value = String::new();
    if let Some(input) = input {
        value.push_str(input);
    } else {
        io::stdin()
            .take((max + 1) as u64)
            .read_to_string(&mut value)
            .map_err(|_| error)?;
    }
    if value.len() > max {
        return Err(error);
    }
    Ok(value)
}

#[cfg(not(target_os = "macos"))]
#[derive(Default)]
struct SeparatePolicy {
    verification_deadline: Option<Instant>,
    accepted: HashSet<String>,
}

fn waiting(item: &Value) -> bool {
    eligible(item) && item["status"] == "Invited"
}

fn receiving(item: &Value) -> bool {
    eligible(item)
        && matches!(
            item["status"].as_str(),
            Some("Pending" | "Active" | "Completed")
        )
}

fn eligible(item: &Value) -> bool {
    item["direction"] == "Incoming" && item["has_error"] == false && item["dismissed"] == false
}

fn path_text(path: &Path) -> Result<&str> {
    path.to_str().ok_or("profile_unavailable")
}

fn create_plain_directory(path: &Path) -> Result<()> {
    let builder = &mut fs::DirBuilder::new();
    #[cfg(unix)]
    builder.mode(0o700);
    match builder.create(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => check_plain_directory(path),
        Err(_) => Err("profile_unavailable"),
    }
}

fn check_plain_directory(path: &Path) -> Result<()> {
    let metadata = fs::symlink_metadata(path).map_err(|_| "profile_unavailable")?;
    #[cfg(windows)]
    let plain = metadata.file_attributes() & 0x400 == 0;
    #[cfg(unix)]
    let plain = metadata.uid() == unsafe { libc::geteuid() } && metadata.mode() & 0o022 == 0;
    if metadata.is_dir() && plain {
        Ok(())
    } else {
        Err("profile_unavailable")
    }
}

fn random_id() -> Result<String> {
    let mut bytes = [0; 16];
    getrandom::fill(&mut bytes).map_err(|_| "identifier_unavailable")?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex = hex::encode(bytes);
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    ))
}

#[cfg(not(target_os = "macos"))]
fn profile_marker(profile: &Path) -> Result<Value> {
    check_plain_directory(profile)?;
    let contents = fs::read(profile.join(PROFILE_MARKER)).map_err(|_| "profile_unavailable")?;
    let marker: Value = serde_json::from_slice(&contents).map_err(|_| "profile_unavailable")?;
    if marker["version"] != 1 {
        return Err("profile_unavailable");
    }
    Ok(marker)
}

#[cfg(not(target_os = "macos"))]
fn prepare(profile: &Path, name: Option<&str>) -> Result<Value> {
    if profile.join(PROFILE_MARKER).is_file() {
        profile_marker(profile)?;
    } else {
        let parent = profile.parent().ok_or("profile_unavailable")?;
        fs::create_dir_all(parent).map_err(|_| "profile_unavailable")?;
        create_plain_directory(profile)?;
        for folder in ["cache", "state"] {
            let path = profile.join(folder);
            create_plain_directory(&path)?;
            if fs::read_dir(path)
                .map_err(|_| "profile_unavailable")?
                .next()
                .is_some()
            {
                return Err("profile_unavailable");
            }
        }
        create_plain_directory(&profile.join("downloads"))?;
        let marker =
            json!({"version": 1, "name": name.unwrap_or("myDrive"), "deviceId": random_id()?});
        let mut file =
            tempfile::NamedTempFile::new_in(profile).map_err(|_| "profile_unavailable")?;
        emit(&mut file, &marker)?;
        file.persist_noclobber(profile.join(PROFILE_MARKER))
            .map_err(|_| "profile_unavailable")?;
    }
    Ok(json!({"ok": true}))
}

#[cfg(not(target_os = "macos"))]
fn trusted_peers(profile: &Path) -> Result<BTreeSet<String>> {
    let path = profile.join("trusted-peers.txt");
    match fs::read_to_string(&path) {
        Ok(text) if text.len() <= 80_000 => Ok(text
            .lines()
            .filter(|line| state::peer_id(line).is_some())
            .map(str::to_owned)
            .collect()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(BTreeSet::new()),
        _ => Err("profile_unavailable"),
    }
}

fn emit(output: &mut impl Write, result: &Value) -> Result<()> {
    serde_json::to_writer(&mut *output, result).map_err(|_| "reply_unavailable")?;
    output
        .write_all(b"\n")
        .and_then(|()| output.flush())
        .map_err(|_| "reply_unavailable")
}

#[cfg(not(target_os = "macos"))]
fn command(args: &Arguments) -> Result<Value> {
    let local = state::local()?;
    let desktop = args.desktop || args.command == "desktop-serve";
    let session = Session::new(&local, args.profile.clone(), desktop);
    match args.command.as_str() {
        "standby" | "standby-manage" if !desktop => {
            let raw = input_value(None, 65536, "invalid_command")?;
            let payload: Value = serde_json::from_str(&raw).map_err(|_| "invalid_command")?;
            if args.command == "standby-manage" {
                let mut primary = local.join("myDrive/Blip");
                if payload["alternate"] == true {
                    primary.push("alternate");
                }
                let live = Session::new(&local, primary, payload["desktop"] == true).snapshot()?;
                if live.status["authenticated"] != true || activity::owner(&live) != payload["primary"] {
                    return Err("sign_in_required");
                }
                return standby::management::manage(&session, &payload);
            }
            return standby::tick(&session, &payload);
        }
        "doctor" => {
            host::library(&local)?;
            return Ok(json!({"ok": true, "native": true}));
        }
        "import-engine" if args.files.len() == 1 => {
            host::import_library(&local, &args.files[0])?;
            return Ok(json!({"ok": true, "native": true}));
        }
        "init" if !desktop => return prepare(&args.profile, args.name.as_deref()),
        "serve" | "desktop-serve" => {
            if desktop && !session.state.join("state.dat").is_file() {
                return Err("desktop_profile_missing");
            }
            if desktop {
                fs::create_dir_all(&session.profile).map_err(|_| "profile_unavailable")?;
            } else {
                profile_marker(&session.profile)?;
            }
            check_plain_directory(&session.profile)?;
            let library = host::library(&local)?;
            // Go has its own native logger. Keep its output off the machine-readable channel.
            let (pipe, _quiet) = HostOutput::quiet()?;
            // emit flushes at each JSON line boundary, including asynchronous events.
            let mut pipe = io::BufWriter::with_capacity(64 * 1024, pipe);
            session.serve(&library, &mut pipe)?;
            return Ok(json!({"ok": true}));
        }
        "trust" if !desktop => {
            profile_marker(&session.profile)?;
            let peer = args
                .peer
                .as_deref()
                .filter(|peer| state::peer_id(peer).is_some())
                .ok_or("invalid_peer")?;
            let mut peers = trusted_peers(&session.profile)?;
            peers.insert(peer.into());
            fs::write(
                session.profile.join("trusted-peers.txt"),
                peers.into_iter().collect::<Vec<_>>().join("\n"),
            )
            .map_err(|_| "profile_unavailable")?;
            return Ok(json!({"ok": true}));
        }
        _ => {}
    }
    let expected = match args.command.as_str() {
        "activity" | "retry" | "cancel" | "publish-name" | "rename-device" | "rename-account"
        | "send-owned" => Some(input_value(None, 128, "sign_in_required")?),
        _ => None,
    };
    client_command(&session, args, None, expected.as_deref().map(str::trim))
}

fn client_command(
    session: &Session,
    args: &Arguments,
    input: Option<&str>,
    owner: Option<&str>,
) -> Result<Value> {
    let snapshot = session.snapshot()?;
    let authenticated = snapshot.status["authenticated"] == true;
    if let Some(owner) = owner {
        let status = &snapshot.status;
        let current = format!(
            "{}:{}",
            status["user_id"].as_str().unwrap_or_default(),
            status["device_id"].as_str().unwrap_or_default()
        );
        if !authenticated || !owner.eq_ignore_ascii_case(&current) {
            return Err("sign_in_required");
        }
    }
    let result = match args.command.as_str() {
        "poll" => snapshot.poll(),
        "status" => snapshot.status,
        "devices" => json!({"ok": true, "devices": snapshot.devices}),
        "transfers" => json!({"ok": true, "transfers": snapshot.transfers}),
        "send-owned" if authenticated && owner.is_some() => session.send(args, snapshot)?,
        "send" if authenticated => session.send(args, snapshot)?,
        "activity" if authenticated => activity::list(&snapshot)?,
        "retry" if authenticated => activity::retry(session, args, snapshot)?,
        "cancel" if authenticated => session.cancel_send(args, &snapshot)?,
        "publish-name" if authenticated => session.publish_name(args, &snapshot)?,
        "rename-device" | "rename-account" if authenticated && owner.is_some() && args.execute => {
            let name = args
                .name
                .as_deref()
                .map(str::trim)
                .filter(|n| state::registered_device_name(n) && state::safe_text(n, 100))
                .ok_or("invalid_device_name")?;
            if args.command == "rename-account" && args.peer.is_none() {
                // Leave the optional search visibility setting untouched.
                session.dispatch("UpdateUser", string(1, name))?;
            } else if args.command == "rename-device" {
                let peer = args.peer.as_deref().ok_or("invalid_peer")?;
                let (user, device) = state::peer_id(peer).ok_or("invalid_peer")?;
                if snapshot.status["user_id"] != user
                    || !snapshot
                        .devices
                        .iter()
                        .any(|d| d["peer"] == peer && d["history"] == false)
                {
                    return Err("invalid_peer");
                }
                session.dispatch(
                    "UpdateDevice",
                    [string(1, device), string(2, name)].concat(),
                )?;
            } else {
                return Err("invalid_command");
            }
            json!({"ok":true,"status":"requested"})
        }
        "accept" | "accept-manual" if authenticated => session.accept(args, snapshot)?,
        "search" if authenticated => session.search(&snapshot.status, input)?,
        "search-clear" if authenticated => {
            session.dispatch("AbandonSearch", string(1, RECIPIENT_SEARCH))?;
            json!({"ok": true})
        }
        "login" => session.registration(false, snapshot, input)?,
        "verify" => session.registration(true, snapshot, input)?,
        "send" | "accept" | "accept-manual" | "search" | "search-clear" | "activity" | "retry"
        | "cancel" | "publish-name" => return Err("sign_in_required"),
        _ => return Err("invalid_command"),
    };
    Ok(result)
}

#[cfg(target_os = "macos")]
fn command(args: &Arguments) -> Result<Value> {
    if args.command == "prepare" {
        return mac::prepare();
    }
    client_command(&mac::discover()?, args, None, None)
}

#[cfg(windows)]
struct HostOutput {
    original_out: windows_sys::Win32::Foundation::HANDLE,
    original_err: windows_sys::Win32::Foundation::HANDLE,
    _null: fs::File,
}

#[cfg(windows)]
impl HostOutput {
    fn quiet() -> Result<(fs::File, Self)> {
        unsafe {
            let original_out = GetStdHandle(STD_OUTPUT_HANDLE);
            let original_err = GetStdHandle(STD_ERROR_HANDLE);
            let process = GetCurrentProcess();
            let mut handle = std::ptr::null_mut();
            if DuplicateHandle(
                process,
                original_out,
                process,
                &mut handle,
                0,
                0,
                DUPLICATE_SAME_ACCESS,
            ) == 0
            {
                return Err("reply_unavailable");
            }
            let output = fs::File::from_raw_handle(handle);
            let null = OpenOptions::new()
                .write(true)
                .open("NUL")
                .map_err(|_| "reply_unavailable")?;
            let quiet = Self {
                original_out,
                original_err,
                _null: null,
            };
            if SetStdHandle(STD_OUTPUT_HANDLE, quiet._null.as_raw_handle()) == 0
                || SetStdHandle(STD_ERROR_HANDLE, quiet._null.as_raw_handle()) == 0
            {
                return Err("reply_unavailable");
            }
            Ok((output, quiet))
        }
    }
}

#[cfg(windows)]
impl Drop for HostOutput {
    fn drop(&mut self) {
        unsafe {
            SetStdHandle(STD_OUTPUT_HANDLE, self.original_out);
            SetStdHandle(STD_ERROR_HANDLE, self.original_err);
        }
    }
}

#[cfg(target_os = "linux")]
struct HostOutput {
    saved: [std::os::fd::OwnedFd; 2],
}

#[cfg(target_os = "linux")]
impl HostOutput {
    fn quiet() -> Result<(fs::File, Self)> {
        use std::os::fd::{AsRawFd, FromRawFd};
        fn duplicate(fd: i32) -> Result<std::os::fd::OwnedFd> {
            let copy = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 3) };
            if copy < 0 {
                return Err("reply_unavailable");
            }
            Ok(unsafe { std::os::fd::OwnedFd::from_raw_fd(copy) })
        }
        let output = fs::File::from(duplicate(1)?);
        let saved = Self {
            saved: [duplicate(1)?, duplicate(2)?],
        };
        let null = OpenOptions::new()
            .write(true)
            .open("/dev/null")
            .map_err(|_| "reply_unavailable")?;
        if unsafe { libc::dup2(null.as_raw_fd(), 1) } < 0
            || unsafe { libc::dup2(null.as_raw_fd(), 2) } < 0
        {
            return Err("reply_unavailable");
        }
        Ok((output, saved))
    }
}

#[cfg(target_os = "linux")]
impl Drop for HostOutput {
    fn drop(&mut self) {
        use std::os::fd::AsRawFd;
        unsafe {
            libc::dup2(self.saved[0].as_raw_fd(), 1);
            libc::dup2(self.saved[1].as_raw_fd(), 2);
        }
    }
}

pub(crate) fn run(arguments: impl Iterator<Item = OsString>) -> i32 {
    let mut output = io::stdout();
    let result = Arguments::parse(arguments)
        .and_then(|args| match args.command.as_str() {
            "handoff-check" => standby::management::self_check(),
            _ => command(&args),
        })
        .unwrap_or_else(|error| json!({"ok": false, "error": error}));
    if emit(&mut output, &result).is_ok() && result["ok"] == true {
        0
    } else {
        1
    }
}

#[cfg(windows)]
pub(crate) fn poll(profile: PathBuf, desktop: bool) -> std::result::Result<Value, String> {
    state::local()
        .and_then(|local| Session::new(&local, profile, desktop).snapshot())
        .map(Snapshot::poll)
        .map_err(|_| "The local Blip connection is unavailable.".into())
}

pub(crate) fn error_message(error: &str) -> &'static str {
    match error {
        "relay_queue_busy" => "Finish queued transfers before changing the destination or removing senders.",
        "relay_identity_changed" => "Reconnect the original relay and local accounts. Saved transfers have been kept.",
        "native_engine_missing" => {
            "Install a compatible Blip engine to use myDrive's Windows Blip helper."
        }
        "native_engine_unsupported" => {
            "The installed Blip engine does not match this version of myDrive."
        }
        "desktop_profile_missing" => {
            "Sign in to the official Blip app once to reuse this computer's account."
        }
        "sign_in_required" => "The Blip device is signed out.",
        "activity_unavailable" => "myDrive could not read saved Send activity.",
        "activity_retry_unavailable" => "This transfer can no longer be retried safely. Choose the files again to start a new send.",
        "cancel_not_active" => "This send is no longer active. Refresh to check its status.",
        "cancel_unconfirmed" => "Blip hasn’t confirmed the cancellation. Refresh to check the send.",
        "receive_downloads_denied" => "macOS denied access to the Blip download folder. Allow myDrive in System Settings → Privacy & Security → Files and Folders, or choose another folder in myDrive Settings.",
        "receive_downloads_unavailable" => "myDrive couldn’t prepare the Blip download folder. Check that the folder in myDrive Settings is available and writable.",
        "native_connection_unavailable" => "The local Blip connection is unavailable.",
        "invalid_native_response" => "Blip returned a response myDrive could not read.",
        "native_response_too_large" => "Blip’s local response was too large to read.",
        "native_request_rejected" => "The local Blip engine rejected the request.",
        "profile_unavailable" => "myDrive could not access the Blip profile or receiving folder.",
        "receive_policy_unconfirmed" => "Blip hasn’t confirmed automatic receiving. Use Receive for this invitation.",
        "invalid_search" => "Enter a name or email address to search Blip.",
        "search_unavailable" => "Blip could not complete the search. Try again.",
        "host_already_running" => "The Blip profile is already running.",
        "accept_not_waiting" => {
            "This incoming transfer is no longer waiting. Refresh the transfer list."
        }
        "acceptance_unconfirmed" => {
            "Blip has not confirmed acceptance. Check transfers before trying again."
        }
        "invalid_peer_or_selection" => {
            "Select an available Blip person or device and existing files or folders."
        }
        _ => "Blip could not confirm the request. Refresh transfers before retrying.",
    }
}

#[cfg(all(test, not(target_os = "macos")))]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::thread;
    use std::time::{Duration, Instant};

    #[test]
    #[cfg(windows)]
    fn regular_downloads_and_relay_custody_use_different_locations() {
        let tmp = tempfile::tempdir().unwrap();
        let base = tmp.path().join("myDrive/Blip");
        let ordinary = json!({"direction":"Incoming","item_names":["photo.jpg"]});
        for desktop in [false, true] {
            let session = Session::new(tmp.path(), base.clone(), desktop);
            assert!(!session.isolate_incoming("", &ordinary));
        }
        let standby = Session::new(tmp.path(), base.join("standby"), false);
        assert!(standby.isolate_incoming("", &ordinary));
    }

    #[test]
    #[ignore = "Requires the approved local Blip library"]
    fn private_host_starts_without_java() {
        let variable = if cfg!(windows) {
            "MYDRIVE_BLIP_DLL"
        } else {
            "MYDRIVE_BLIP_LIBRARY"
        };
        let library = PathBuf::from(std::env::var_os(variable).expect("engine path"));
        let profile = tempfile::Builder::new().prefix("mdb-").tempdir().unwrap();
        let library = host::import_library(profile.path(), &library).unwrap();
        assert!(library.starts_with(profile.path()));
        let cache = profile.path().join("c");
        let state = profile.path().join("s");
        let socket = cache.join("sock");
        let host = host::Host::start(
            &library,
            &cache,
            &state,
            "https://127.0.0.1:9",
            &profile.path().join("host.lock"),
        )
        .unwrap();
        let start = Instant::now();
        let payload = loop {
            match rpc::call(&socket, "/rpc.Service/GetState", &[]) {
                Ok(payload) => break payload,
                Err(error) if start.elapsed() > Duration::from_secs(10) => panic!("{error}"),
                _ => thread::sleep(Duration::from_millis(100)),
            }
        };
        let envelope = rpc::Proto::parse(&payload).unwrap();
        assert!(envelope.has(2));
        let session = Session::new(profile.path(), profile.path().to_owned(), false);
        let session = Session { socket, ..session };
        assert_eq!(session.snapshot().unwrap().status["authenticated"], false);
        let agent = string(300, "mydrive.test");
        session.dispatch("SetUserAgent", field(1, &agent)).unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        while session.snapshot().unwrap().app_id_missing {
            assert!(Instant::now() < deadline);
            thread::sleep(Duration::from_millis(50));
        }
        drop(host);
        assert!(rpc::connect(&session.socket).is_err());
    }
}
