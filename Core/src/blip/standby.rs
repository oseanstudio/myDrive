//! An auxiliary device on the destination's account. Only take invitations
//! from pinned devices after the primary has been visibly offline for a grace period.
use super::{activity, state, uuid, Arguments, Result, Session};
use crate::relay;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Deserialize)]
struct Route {
    primary: String,
    receiver: String,
    destination: String,
    sources: Vec<String>,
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
    first_seen: u64,
    claimed: bool,
    send_id: String,
}

fn complete(t: &Value) -> bool {
    t["completed"] == true && t["status"] == "Completed" && t["has_error"] == false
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
    let online = snapshot
        .devices
        .iter()
        .find(|d| d["peer"] == route.destination && d["history"] == false)
        .and_then(|d| d["online"].as_bool());
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let journal = session.profile.join("handoffs");
    super::create_plain_directory(&journal)?;
    let mut waiting = 0;
    let mut action = None;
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
                    fs::remove_file(&record).map_err(|_| "profile_unavailable")?;
                    continue;
                }
                waiting += 1;
                continue;
            }
        }
        if !job.claimed && (online != Some(false) || !incoming.is_some_and(super::waiting)) {
            fs::remove_file(&record).map_err(|_| "profile_unavailable")?;
            continue;
        }
        waiting += 1;
        if action.is_some() || !route.allows(&job.source, approved) {
            continue;
        }
        let Some(t) = incoming else { continue };
        if super::waiting(t) && online == Some(false) && now.saturating_sub(job.first_seen) >= 5 {
            job.claimed = true;
            save(&record, &job)?;
            session.request_acceptance(id, true)?;
            action = Some("accept");
        } else if job.claimed && complete(t) && online == Some(true) {
            let files = payload(&session.inbox, id)?;
            if files.is_empty() {
                continue;
            }
            if job.send_id.is_empty() {
                job.send_id = super::random_id()?;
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
    if online == Some(false) {
        for t in snapshot.transfers.iter().filter(|t| super::waiting(t)) {
            let source = t["peer"].as_str().unwrap_or("");
            let Some(id) = t["transfer_id"].as_str().filter(|s| uuid(s)) else {
                continue;
            };
            if !route.allows(source, approved) || journal.join(id).exists() {
                continue;
            }
            save(
                &journal.join(id),
                &Job {
                    source: source.into(),
                    destination: route.destination.clone(),
                    receiver: route.receiver.clone(),
                    first_seen: now,
                    claimed: false,
                    send_id: String::new(),
                },
            )?;
            waiting += 1;
        }
    }
    Ok(json!({"ok":true, "waiting":waiting, "action":action, "online":online}))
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
        };
        assert!(route.valid(&route.receiver, &route.primary));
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
