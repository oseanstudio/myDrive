//! An auxiliary receiver for invitations from pinned devices. Allow direct
//! receipt first, but bound the effect of stale presence on phone links.
use super::{activity, state, uuid, Arguments, Result, Session};
use crate::relay;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub(super) mod management;

#[derive(Serialize, Deserialize)]
struct Route {
    primary: String,
    receiver: String,
    destination: String,
    sources: Vec<String>,
    #[serde(default)]
    preferred: Option<String>,
}

impl Route {
    fn valid(&self, owner: &str, primary: &str) -> bool {
        let Some((user, _)) = state::peer_id(owner) else {
            return false;
        };
        self.primary == primary
            && state::peer_id(primary).is_some()
            && self.receiver == owner
            && owner != self.destination
            && state::peer_id(&self.destination).is_some_and(|(u, _)| u == user)
            && self.preferred.as_deref().is_none_or(|p| {
                p != owner
                    && p != self.destination
                    && state::peer_id(p).is_some_and(|(u, _)| u == user)
            })
    }

    fn can_receive(&self, devices: &[Value]) -> bool {
        presence(devices, &self.destination) == Some(false)
            && self
                .preferred
                .as_deref()
                .is_none_or(|peer| presence(devices, peer) == Some(false))
    }

    fn delay(&self, devices: &[Value], invitation: &Value) -> Option<u64> {
        if self.can_receive(devices) {
            return Some(0);
        }
        // Each potentially reachable receiver gets a short head start.
        // An explicit offline report skips its slot entirely.
        const SLOT_MS: u64 = 600;
        let direct = presence(devices, &self.destination);
        let direct_delay = if direct == Some(false) {
            0
        } else if invitation["link_only"] == true
            && devices
                .iter()
                .any(|d| d["peer"] == self.destination && d["history"] == false)
        {
            SLOT_MS
        } else {
            return None;
        };
        let backup = self
            .preferred
            .as_ref()
            .is_some_and(|p| presence(devices, p) != Some(false));
        Some(direct_delay + if backup { SLOT_MS } else { 0 })
    }

    fn allows(&self, source: &str, approved: &[Value]) -> bool {
        state::peer_id(source).is_some()
            && source != self.receiver
            && source != self.destination
            && self.sources.iter().any(|p| p == source)
            && approved.iter().any(|p| p == source)
    }
}

#[derive(Serialize, Deserialize)]
struct Job {
    source: String,
    destination: String,
    receiver: String,
    #[serde(default)]
    first_seen_ms: u64,
    #[serde(default)]
    last_attempt_ms: Option<u64>,
    claimed: bool,
    send_id: String,
    #[serde(default)]
    retries: u8,
    #[serde(default)]
    retry_at_ms: u64,
}

fn presence(devices: &[Value], peer: &str) -> Option<bool> {
    devices
        .iter()
        .find(|d| d["peer"] == peer && d["history"] == false)
        .and_then(|d| d["online"].as_bool())
}

fn complete(t: &Value) -> bool {
    t["completed"] == true && t["status"] == "Completed" && t["has_error"] == false
}

// Both standbys derive the same outgoing UUID for one incoming offer.
// Scoping to the destination keeps intentional sends to other devices distinct.
fn delivery_id(job: &Job, id: &str) -> String {
    use sha2::{Digest, Sha256};
    let material = format!(
        "mydrive-handoff-v1/{}/{}/{}/{}",
        job.source,
        job.destination,
        id.to_ascii_lowercase(),
        job.retries
    );
    let mut hash = Sha256::digest(material.as_bytes());
    hash[6] = (hash[6] & 15) | 0x80;
    hash[8] = (hash[8] & 63) | 0x80;
    let h = hex::encode(&hash[..16]);
    format!(
        "{}-{}-{}-{}-{}",
        &h[..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..]
    )
}

fn transient(t: &Value) -> bool {
    if t["status"] != "Cancelled" || t["completed"] != false || t["has_error"] != true {
        return false;
    }
    let reason = t["error_message"]
        .as_str()
        .unwrap_or_default()
        .to_ascii_lowercase();
    !["revoked", "declined", "cancelled", "canceled", "denied"]
        .iter()
        .any(|s| reason.contains(s))
        && [
            "timed out",
            "timeout",
            "network unreachable",
            "connection reset",
            "connection lost",
            "temporarily unavailable",
        ]
        .iter()
        .any(|s| reason.contains(s))
}

fn payload(root: &Path, id: &str) -> Result<Vec<PathBuf>> {
    if !uuid(id) {
        return Err("invalid_transfer_id");
    }
    super::check_plain_directory(root)?;
    let dir = root.join(id);
    super::check_plain_directory(&dir)?;
    relay::check_tree(&dir, 0).map_err(|_| "file_unavailable")?;
    let mut paths = Vec::new();
    for entry in fs::read_dir(dir).map_err(|_| "file_unavailable")? {
        paths.push(entry.map_err(|_| "file_unavailable")?.path());
        if paths.len() > 256 {
            return Err("file_unavailable");
        }
    }
    paths.sort();
    Ok(paths)
}

fn save(path: &Path, job: &Job) -> Result<()> {
    relay::put(path, job).map_err(|_| "profile_unavailable")
}

// A phone upload can finish between two tray polls. Wake the queue once at
// that transition, without treating completed history as a new invitation.
#[cfg(any(windows, test))]
fn queue_changed(transfers: &[Value], watched: &mut std::collections::HashSet<String>) -> bool {
    let mut next = std::collections::HashSet::new();
    let mut wake = false;
    for t in transfers {
        if !super::eligible(t) {
            continue;
        }
        let Some(id) = t["transfer_id"].as_str() else { continue };
        if super::waiting(t) || matches!(t["status"].as_str(), Some("Pending" | "Active")) {
            next.insert(id.to_owned());
            wake |= super::waiting(t);
        } else if complete(t) && watched.contains(id) {
            wake = true;
        }
    }
    *watched = next;
    wake
}

#[cfg(windows)]
pub(super) fn check_invites(session: &Session, watched: &mut std::collections::HashSet<String>) -> Result<()> {
    let snapshot = session.snapshot()?;
    if !queue_changed(&snapshot.transfers, watched) {
        return Ok(());
    }
    let local = state::local()?;
    let root = local.join("myDrive");
    let mut profile = root.join("Blip");
    if session.profile != profile.join("standby") {
        return Err("invalid_command");
    }
    let prefs: Value = serde_json::from_slice(
        &fs::read(root.join("preferences.json")).map_err(|_| "profile_unavailable")?,
    )
    .map_err(|_| "profile_unavailable")?;
    if prefs["BlipRelayEnabled"] != true {
        return Ok(());
    }
    if prefs["BlipAlternateProfile"] == true {
        profile.push("alternate");
    }
    let primary = Session::new(&local, profile, prefs["BlipSeparateProfile"] != true).snapshot()?;
    if primary.status["authenticated"] != true
        || primary.status["user_id"] != prefs["BlipAutoOpenAccount"]
    {
        return Err("sign_in_required");
    }
    tick(
        session,
        &json!({"primary":activity::owner(&primary), "approved":prefs["BlipAutoReceivePeers"]}),
    )?;
    Ok(())
}

pub(super) fn tick(session: &Session, request: &Value) -> Result<Value> {
    if session.desktop || !session.profile.ends_with("standby") {
        return Err("invalid_command");
    }
    super::check_plain_directory(&session.profile)?;
    let _lock = relay::job_lock(&session.profile).map_err(|_| "profile_unavailable")?;
    let config = fs::read(session.profile.join("route.json")).map_err(|_| "profile_unavailable")?;
    let route: Route = serde_json::from_slice(&config).map_err(|_| "profile_unavailable")?;
    let snapshot = session.snapshot()?;
    let approved = request["approved"].as_array().ok_or("invalid_command")?;
    if snapshot.status["authenticated"] != true
        || !route.valid(
            &activity::owner(&snapshot),
            request["primary"].as_str().unwrap_or(""),
        )
    {
        return Err("sign_in_required");
    }
    if snapshot.status["native_auto_accept_disabled"] != true {
        #[cfg(target_os = "macos")]
        super::mac::configure_receive(session)?;
        return Err("receive_policy_unconfirmed");
    }
    let online = presence(&snapshot.devices, &route.destination);
    let can_receive = route.can_receive(&snapshot.devices);
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64;
    let journal = session.profile.join("handoffs");
    super::create_plain_directory(&journal)?;
    let mut waiting = 0;
    let mut action = None;
    {
        for t in snapshot.transfers.iter().filter(|t| super::waiting(t)) {
            let source = t["peer"].as_str().unwrap_or("");
            let Some(id) = t["transfer_id"].as_str().filter(|s| uuid(s)) else {
                continue;
            };
            if route.delay(&snapshot.devices, t).is_none()
                || !route.allows(source, approved)
                || journal.join(id).exists()
            {
                continue;
            }
            save(
                &journal.join(id),
                &Job {
                    source: source.into(),
                    destination: route.destination.clone(),
                    receiver: route.receiver.clone(),
                    first_seen_ms: now,
                    last_attempt_ms: None,
                    claimed: false,
                    send_id: String::new(),
                    retries: 0,
                    retry_at_ms: 0,
                },
            )?;
        }
    }
    // A record is written before acceptance and before dispatch. A restart can
    // recover from either boundary without sending a second copy.
    for entry in fs::read_dir(&journal).map_err(|_| "profile_unavailable")? {
        let record = entry.map_err(|_| "profile_unavailable")?.path();
        let Some(id) = record
            .file_name()
            .and_then(|s| s.to_str())
            .filter(|s| uuid(s))
        else {
            continue;
        };
        let mut job: Job =
            serde_json::from_slice(&fs::read(&record).map_err(|_| "profile_unavailable")?)
                .map_err(|_| "profile_unavailable")?;
        if job.receiver != route.receiver || job.destination != route.destination {
            continue;
        }
        if job.first_seen_ms == 0 {
            // Older journals stored seconds. Give an unclaimed invite a fresh window.
            job.first_seen_ms = now;
            save(&record, &job)?;
        }
        let incoming = snapshot
            .transfer(id)
            .filter(|t| t["direction"] == "Incoming" && t["peer"] == job.source);
        if !job.send_id.is_empty() {
            if let Some(t) = snapshot.transfer(&job.send_id) {
                if t["direction"] == "Outgoing" && t["peer"] == job.destination && complete(t) {
                    let dir = session.inbox.join(id);
                    if dir.exists() {
                        payload(&session.inbox, id)?;
                        fs::remove_dir_all(dir).map_err(|_| "file_unavailable")?;
                    }
                    management::receipt(&session.profile, &job, id, now)?;
                    fs::remove_file(&record).map_err(|_| "profile_unavailable")?;
                    continue;
                }
                // Only retry a confirmed terminal network error, never an ambiguous send or rejection.
                if t["direction"] == "Outgoing"
                    && t["peer"] == job.destination
                    && transient(t)
                    && job.retries < 3
                    && route.allows(&job.source, approved)
                    && incoming.is_some_and(complete)
                {
                    job.retry_at_ms = now + 5000 * (1u64 << job.retries);
                    job.retries += 1;
                    job.send_id.clear();
                    save(&record, &job)?;
                }
                waiting += 1;
                continue;
            }
        }
        if incoming.is_some_and(|t| t["status"] == "Cancelled") && job.send_id.is_empty() {
            let folder = session.inbox.join(id);
            if !folder.exists() || payload(&session.inbox, id)?.is_empty() {
                fs::remove_file(&record).map_err(|_| "profile_unavailable")?;
                continue;
            }
        }
        let delay = incoming
            .filter(|t| super::waiting(t))
            .and_then(|t| route.delay(&snapshot.devices, t));
        if !job.claimed && (delay.is_none() || !route.allows(&job.source, approved)) {
            fs::remove_file(&record).map_err(|_| "profile_unavailable")?;
            continue;
        }
        waiting += 1;
        if action.is_some() || !route.allows(&job.source, approved) {
            continue;
        }
        let Some(t) = incoming else { continue };
        if delay.is_some_and(|ms| now.saturating_sub(job.first_seen_ms) >= ms) {
            if job
                .last_attempt_ms
                .is_some_and(|last| now.saturating_sub(last) < 1500)
            {
                continue;
            }
            // The invitation may have been withdrawn during journal I/O.
            let fresh = session.snapshot()?;
            if activity::owner(&fresh) != route.receiver
                || fresh.status["native_auto_accept_disabled"] != true
            {
                return Err("sign_in_required");
            }
            let Some(invite) = fresh
                .transfer(id)
                .filter(|t| t["peer"] == job.source && super::waiting(t))
            else {
                continue;
            };
            if !route
                .delay(&fresh.devices, invite)
                .is_some_and(|ms| now.saturating_sub(job.first_seen_ms) >= ms)
            {
                continue;
            }
            job.claimed = true;
            job.last_attempt_ms = Some(now);
            save(&record, &job)?;
            session.request_acceptance(id, true)?;
            action = Some("accept");
        } else if job.claimed && complete(t) && online == Some(true) && now >= job.retry_at_ms {
            let files = payload(&session.inbox, id)?;
            if files.is_empty() {
                continue;
            }
            if job.send_id.is_empty() {
                job.send_id = delivery_id(&job, id);
                job.retry_at_ms = 0;
                save(&record, &job)?;
            }
            let args = Arguments {
                command: "send".into(),
                profile: session.profile.clone(),
                desktop: false,
                peer: Some(job.destination),
                id: Some(job.send_id),
                files,
                name: None,
                execute: true,
            };
            let fresh = session.snapshot()?;
            if activity::owner(&fresh) != route.receiver {
                return Err("sign_in_required");
            }
            session.send(&args, fresh)?;
            action = Some("send");
        }
    }
    Ok(
        json!({"ok":true, "waiting":waiting, "action":action, "online":online,"can_receive":can_receive}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn peer(account: &str) -> String {
        format!("{}:{}", account, super::super::random_id().unwrap())
    }

    #[test]
    fn pin_both_local_identities_the_target_and_the_approved_phone() {
        let user = super::super::random_id().unwrap();
        let other = super::super::random_id().unwrap();
        let source = peer(&other);
        let mut route = Route {
            primary: peer(&other),
            receiver: peer(&user),
            destination: peer(&user),
            sources: vec![source.clone()],
            preferred: None,
        };
        let offline = json!({"peer":route.destination,"history":false,"online":false});
        assert!(!route.can_receive(&[]));
        assert!(route.can_receive(std::slice::from_ref(&offline)));
        assert!(route.valid(&route.receiver, &route.primary));
        route.preferred = Some(peer(&other));
        assert!(!route.valid(&route.receiver, &route.primary));
        route.preferred = Some(route.destination.clone());
        assert!(!route.valid(&route.receiver, &route.primary));
        let first = peer(&user);
        route.preferred = Some(first.clone());
        assert!(route.valid(&route.receiver, &route.primary));
        assert!(!route.can_receive(std::slice::from_ref(&offline)));
        for (history, online, allowed) in [
            (true, false, false),
            (false, true, false),
            (false, false, true),
        ] {
            let priority = json!({"peer":first,"online":online,"history":history});
            assert_eq!(
                route.can_receive(&[offline.clone(), priority.clone()]),
                allowed
            );
            assert!(!route.can_receive(&[priority.clone()]));
            assert!(!route.can_receive(&[
                json!({"peer":route.destination,"online":true,"history":false}),
                priority
            ]));
        }
        assert!(!route.valid(&peer(&user), &route.primary));
        assert!(!route.valid(&route.receiver, &peer(&other)));
        assert!(route.allows(&source, &[json!(source)]));
        assert!(!route.allows(&source, &[]));
        let sibling = peer(&other);
        assert!(!route.allows(&sibling, &[json!(sibling)]));
        route.destination = route.receiver.clone();
        assert!(!route.valid(&route.receiver, &route.primary));
        route.destination = peer(&other);
        assert!(!route.valid(&route.receiver, &route.primary));
    }

    #[test]
    fn phone_completion_wakes_forwarding_once_and_history_never_does() {
        let mut watched = std::collections::HashSet::new();
        let event = |status: &str| json!({"direction":"Incoming","transfer_id":"id",
            "dismissed":false,"has_error":false,"completed":status=="Completed","status":status});
        let mut poll = |status: &str| queue_changed(&[event(status)], &mut watched);
        assert!(!poll("Completed"));
        assert!(poll("Invited"));
        assert!(!poll("Pending"));
        assert!(!poll("Active"));
        assert!(poll("Completed"));
        assert!(!poll("Completed"));
        assert!(poll("Invited"));
        assert!(!poll("Cancelled"));
        assert!(!poll("Completed"));
    }

    #[test]
    fn offline_skips_slots_and_unanswered_invites_fall_through_in_order() {
        let user = super::super::random_id().unwrap();
        let mut route = Route {
            primary: peer(&user),
            receiver: peer(&user),
            destination: peer(&user),
            sources: vec![],
            preferred: None,
        };
        let link = json!({"link_only":true});
        let file = json!({"link_only":false});
        let online = json!({"peer":route.destination,"history":false,"online":true});
        let offline = json!({"peer":route.destination,"history":false,"online":false});
        assert_eq!(route.delay(&[offline.clone()], &link), Some(0));
        assert_eq!(route.delay(&[offline.clone()], &file), Some(0));
        assert_eq!(route.delay(&[online.clone()], &link), Some(600));
        assert_eq!(route.delay(&[online.clone()], &file), None);
        assert_eq!(route.delay(&[], &link), None);
        assert_eq!(
            route.delay(&[json!({"peer":route.destination,"history":true})], &link),
            None
        );
        let first = peer(&user);
        route.preferred = Some(first.clone());
        assert_eq!(route.delay(&[online.clone()], &link), Some(1200));
        let busy = json!({"peer":first,"history":false,"online":true});
        let down = json!({"peer":first,"history":false,"online":false});
        assert_eq!(
            route.delay(&[online.clone(), busy.clone()], &link),
            Some(1200)
        );
        assert_eq!(route.delay(&[online.clone(), down], &link), Some(600));
        assert_eq!(route.delay(&[online, busy.clone()], &file), None);
        assert_eq!(route.delay(&[offline.clone(), busy], &file), Some(600));
        assert_eq!(
            route.delay(
                &[
                    offline.clone(),
                    json!({"peer":first,"history":false,"online":true})
                ],
                &link
            ),
            Some(600)
        );
        assert_eq!(
            route.delay(
                &[
                    offline,
                    json!({"peer":first,"history":false,"online":false})
                ],
                &link
            ),
            Some(0)
        );
    }

    #[test]
    fn cleanup_requires_unequivocal_completion() {
        let mut transfer = json!({"status":"Completed","has_error":false,"completed":true});
        assert!(complete(&transfer));
        for (key, value) in [
            ("status", json!("Active")),
            ("completed", json!(false)),
            ("has_error", json!(true)),
        ] {
            let saved = transfer[key].clone();
            transfer[key] = value;
            assert!(!complete(&transfer));
            transfer[key] = saved;
        }
    }

    #[test]
    fn pending_payload_is_confined_to_one_transfer() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("downloads");
        super::super::create_plain_directory(&root).unwrap();
        let id = super::super::random_id().unwrap();
        let dir = root.join(&id);
        super::super::create_plain_directory(&dir).unwrap();
        fs::write(dir.join("test.url"), "test").unwrap();
        fs::write(root.join("unrelated"), "untouched").unwrap();
        assert_eq!(payload(&root, &id).unwrap(), vec![dir.join("test.url")]);
        assert!(payload(&root, "..").is_err());
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(root.join("unrelated"), dir.join("shortcut")).unwrap();
            assert!(payload(&root, &id).is_err());
        }
    }
}
