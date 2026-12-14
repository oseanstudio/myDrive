//! Explicit management calls only. No polling operation changes a route.
use super::super::Snapshot;
use super::*;

fn read_route(path: &Path) -> Result<Option<Route>> {
    match fs::read(path) {
        Ok(data) => serde_json::from_slice(&data)
            .map(Some)
            .map_err(|_| "profile_unavailable"),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err("profile_unavailable"),
    }
}

fn eligible_devices(snapshot: &Snapshot, receiver: &str) -> Vec<Value> {
    let mut devices = Vec::new();
    for d in &snapshot.devices {
        let id = d["peer"].as_str().unwrap_or_default();
        if d["history"] != false
            || d["can_relay"] != true
            || id == receiver
            || state::peer_id(id).is_none()
            || id.split(':').next() != receiver.split(':').next()
        {
            continue;
        }
        devices.push(json!({"peer":id,"name":d["name"],"online":d["online"]}));
    }
    devices
}

fn validate(
    route: &Route,
    receiver: &str,
    primary: &str,
    devices: &[Value],
    approved: &[Value],
    old: Option<&Route>,
    queued: bool,
) -> Result<()> {
    let known = |id: &str| devices.iter().any(|d| d["peer"] == id);
    if !route.valid(receiver, primary)
        || !known(&route.destination)
        || route.preferred.as_deref().is_some_and(|p| !known(p))
        || route.sources.is_empty()
        || route.sources.len() > 256
        || !route
            .sources
            .iter()
            .all(|s| s != primary && route.allows(s, approved))
    {
        return Err("invalid_peer_or_selection");
    }
    if queued
        && !old.is_some_and(|r| {
            r.destination == route.destination
                && r.sources.iter().all(|s| route.sources.contains(s))
        })
    {
        return Err("relay_queue_busy");
    }
    Ok(())
}

pub(in crate::blip) fn manage(session: &Session, input: &Value) -> Result<Value> {
    if session.desktop || !session.profile.ends_with("standby") {
        return Err("invalid_command");
    }
    super::super::check_plain_directory(&session.profile)?;
    let op = input["op"].as_str().ok_or("invalid_command")?;
    let snap = session.snapshot()?;
    if matches!(op, "login" | "verify") {
        return session.registration(op == "verify", snap, input["text"].as_str());
    }
    if !matches!(op, "inspect" | "check" | "save" | "remove") {
        return Err("invalid_command");
    }
    if snap.status["authenticated"] != true {
        return Ok(
            json!({"ok":true,"authenticated":false,"registration":snap.status["registration"]}),
        );
    }
    let receiver = activity::owner(&snap);
    let primary = input["primary"].as_str().ok_or("sign_in_required")?;
    let approved = input["approved"].as_array().ok_or("invalid_command")?;
    let _lock = relay::job_lock(&session.profile).map_err(|_| "profile_unavailable")?;
    let path = session.profile.join("route.json");
    let mut route = read_route(&path)?;
    if route.as_ref().is_some_and(|r| !r.valid(&receiver, primary)) {
        return Err("relay_identity_changed");
    }
    let devices = eligible_devices(&snap, &receiver);
    let rows = history(&session.profile, &receiver, &snap)?;
    let queued = rows.iter().any(|v| v["active"] == true);
    let mut renamed = false;
    if op == "save" {
        if input["receiver"] != receiver {
            return Err("relay_identity_changed");
        }
        let next = Route {
            receiver: receiver.clone(),
            primary: primary.into(),
            destination: input["destination"].as_str().unwrap_or_default().into(),
            sources: serde_json::from_value(input["sources"].clone())
                .map_err(|_| "invalid_peer_or_selection")?,
            preferred: input["preferred"]
                .as_str()
                .filter(|s| !s.is_empty())
                .map(str::to_owned),
        };
        validate(
            &next,
            &receiver,
            primary,
            &devices,
            approved,
            route.as_ref(),
            queued,
        )?;
        if snap.status["native_auto_accept_disabled"] != true {
            return Err("receive_policy_unconfirmed");
        }
        relay::put(&path, &next).map_err(|_| "profile_unavailable")?;
        if let Some(label) = input["label"]
            .as_str()
            .map(str::trim)
            .filter(|n| state::registered_device_name(n) && state::safe_text(n, 100))
        {
            let (_, device) = state::peer_id(&receiver).ok_or("sign_in_required")?;
            renamed = session
                .dispatch(
                    "UpdateDevice",
                    [
                        super::super::string(1, device),
                        super::super::string(2, label),
                    ]
                    .concat(),
                )
                .is_ok();
        }
        route = Some(next);
    } else if op == "remove" {
        if input["receiver"] != receiver || route.is_none() {
            return Err("relay_identity_changed");
        }
        if queued {
            return Err("relay_queue_busy");
        }
        fs::remove_file(&path).map_err(|_| "profile_unavailable")?;
        route = None;
    }
    let me = snap.devices.iter().find(|d| d["peer"] == receiver);
    let ready = route.as_ref().is_some_and(|r| {
        !r.sources.is_empty()
            && r.sources.iter().all(|s| r.allows(s, approved))
            && devices.iter().any(|d| d["peer"] == r.destination)
            && r.preferred
                .as_ref()
                .is_none_or(|id| devices.iter().any(|d| d["peer"] == *id))
    }) && snap.status["native_auto_accept_disabled"] == true;
    let check = if op == "check" {
        super::super::check_plain_directory(&session.inbox)?;
        let _probe = tempfile::NamedTempFile::new_in(&session.inbox)
            .map_err(|_| "receive_downloads_unavailable")?;
        Some(match route.as_ref() {
            None => "Account connected and storage writable. Choose a destination.",
            Some(_) if !ready => "Check device identities and sender permissions.",
            Some(r) => match presence(&snap.devices, &r.destination) {
                Some(true) => "Account and storage ready. Destination reports online.",
                Some(false) => "Account and storage ready. Destination reports offline.",
                None => "Account and storage ready. Destination status unknown.",
            },
        })
    } else {
        None
    };
    Ok(
        json!({"ok":true,"authenticated":true,"check":check,"receiver":receiver,"devices":devices,"route":route,
        "name":me.map(|v|&v["name"]),"renamed":renamed,"ready":ready,"activity":rows}),
    )
}

pub(super) fn receipt(root: &Path, job: &Job, id: &str, now: u64) -> Result<()> {
    let path = root.join("receipts.json");
    let mut list = receipts(&path)?;
    list.retain(|r| r["id"] != id);
    list.insert(0,json!({"id":id,"receiver":job.receiver,"destination":job.destination,"time":now,"active":false,
        "stage":"Delivered · local copy removed"}));
    list.truncate(30);
    relay::put(&path, &list).map_err(|_| "profile_unavailable")
}
fn receipts(path: &Path) -> Result<Vec<Value>> {
    if !path.exists() {
        return Ok(Vec::new());
    }
    serde_json::from_slice(&fs::read(path).map_err(|_| "profile_unavailable")?)
        .map_err(|_| "profile_unavailable")
}
fn history(root: &Path, receiver: &str, snap: &Snapshot) -> Result<Vec<Value>> {
    let dir = root.join("handoffs");
    let mut rows = Vec::new();
    if dir.exists() {
        super::super::check_plain_directory(&dir)?;
        for f in fs::read_dir(&dir).map_err(|_| "profile_unavailable")? {
            let f = f.map_err(|_| "profile_unavailable")?;
            let id = f.file_name().to_string_lossy().to_string();
            if !uuid(&id) {
                continue;
            }
            let j: Job =
                serde_json::from_slice(&fs::read(f.path()).map_err(|_| "profile_unavailable")?)
                    .map_err(|_| "profile_unavailable")?;
            if j.receiver != receiver {
                continue;
            }
            let stage = if !j.send_id.is_empty() {
                match snap.transfer(&j.send_id) {
                    Some(t) if complete(t) => "Delivered · cleaning up",
                    Some(t) if t["has_error"] == true || t["status"] == "Cancelled" => {
                        "Delivery failed · copy kept"
                    }
                    Some(_) => "Forwarding",
                    None => "Waiting for confirmation",
                }
            } else if j.retry_at_ms > 0 {
                "Retry scheduled"
            } else if snap.transfer(&id).is_some_and(complete) {
                "Stored · waiting for destination"
            } else if j.claimed {
                "Receiving"
            } else {
                "Waiting to accept"
            };
            rows.push(json!({"id":id,"time":j.first_seen_ms,"stage":stage,"active":true,"destination":j.destination}));
        }
    }
    rows.sort_by_key(|v| std::cmp::Reverse(v["time"].as_u64().unwrap_or_default()));
    rows.extend(
        receipts(&root.join("receipts.json"))?
            .into_iter()
            .filter(|r| r["receiver"] == receiver),
    );
    Ok(rows)
}

/// Exercise the packaged routing logic in isolated temporary storage, without
/// discovering an account, opening a network connection or touching real jobs.
pub(in crate::blip) fn self_check() -> Result<Value> {
    let tmp = tempfile::tempdir().map_err(|_| "profile_unavailable")?;
    let a = super::super::random_id()?;
    let b = super::super::random_id()?;
    let primary = format!("{a}:{}", super::super::random_id()?);
    let phone = format!("{a}:{}", super::super::random_id()?);
    let receiver = format!("{b}:{}", super::super::random_id()?);
    let destination = format!("{b}:{}", super::super::random_id()?);
    let route = Route {
        primary: primary.clone(),
        receiver: receiver.clone(),
        destination: destination.clone(),
        preferred: None,
        sources: vec![phone.clone()],
    };
    let path = tmp.path().join("route.json");
    relay::put(&path, &route).map_err(|_| "profile_unavailable")?;
    let route = read_route(&path)?.ok_or("profile_unavailable")?;
    let devices = [json!({"peer":destination,"history":false,"online":false})];
    validate(
        &route,
        &receiver,
        &primary,
        &devices,
        &[json!(phone)],
        None,
        false,
    )?;
    if route.delay(&devices, &json!({"link_only":true})) != Some(0) || route.allows(&phone, &[]) {
        return Err("invalid_command");
    }
    Ok(json!({"ok":true,"handoff":true}))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn peer(u: &str) -> String {
        format!("{}:{}", u, crate::blip::random_id().unwrap())
    }
    fn example() -> Route {
        let user = crate::blip::random_id().unwrap();
        let phone = crate::blip::random_id().unwrap();
        Route {
            primary: peer(&phone),
            receiver: peer(&user),
            destination: peer(&user),
            preferred: Some(peer(&user)),
            sources: vec![peer(&phone)],
        }
    }
    #[test]
    fn setup_requires_live_scoped_receivers_and_explicit_sources() {
        let r = example();
        let devices = [json!({"peer":r.destination}), json!({"peer":r.preferred})];
        let approved = [json!(r.sources[0])];
        assert!(validate(
            &r,
            &r.receiver,
            &r.primary,
            &devices,
            &approved,
            None,
            false
        )
        .is_ok());
        assert!(validate(&r, &r.receiver, &r.primary, &devices, &[], None, false).is_err());
        assert!(validate(
            &r,
            &r.receiver,
            &r.primary,
            &devices[..1],
            &approved,
            None,
            false
        )
        .is_err());
        assert!(validate(
            &r,
            &r.receiver,
            &r.destination,
            &devices,
            &approved,
            None,
            false
        )
        .is_err());
        assert!(validate(
            &r,
            &r.receiver,
            &r.primary,
            &devices,
            &approved,
            Some(&r),
            true
        )
        .is_ok());
        let mut next: Route = serde_json::from_value(json!(r)).unwrap();
        next.destination = next.preferred.take().unwrap();
        assert_eq!(
            validate(
                &next,
                &r.receiver,
                &r.primary,
                &devices,
                &approved,
                Some(&r),
                true
            ),
            Err("relay_queue_busy")
        );
    }
    #[test]
    fn journal_restart_stable_ids_and_bounded_receipts() {
        let root = tempfile::tempdir().unwrap();
        let r = example();
        let mut job:Job=serde_json::from_value(json!({"receiver":r.receiver,"source":r.sources[0],"destination":r.destination,"claimed":true,"send_id":"","first_seen_ms":13})).unwrap();
        let id = crate::blip::random_id().unwrap();
        let send = delivery_id(&job, &id);
        assert!(uuid(&send));
        job.receiver = r.preferred.unwrap();
        assert_eq!(delivery_id(&job, &id.to_uppercase()), send);
        job.retries = 1;
        assert_ne!(delivery_id(&job, &id), send);
        for n in 0..35 {
            receipt(root.path(), &job, &crate::blip::random_id().unwrap(), n).unwrap();
        }
        receipt(root.path(), &job, &id, 44).unwrap();
        receipt(root.path(), &job, &id, 45).unwrap();
        let rows = receipts(&root.path().join("receipts.json")).unwrap();
        assert_eq!(rows.len(), 30);
        assert_eq!(rows[0]["time"], 45);
        assert_eq!(rows.iter().filter(|v| v["id"] == id).count(), 1);
    }
    #[test]
    fn never_retry_rejections_or_ambiguous_sends() {
        let mut t = json!({"status":"Cancelled","has_error":true,"completed":false,"error_message":"connection timed out"});
        assert!(transient(&t));
        for s in ["Pending", "Completed", "Active", "Invited"] {
            t["status"] = json!(s);
            assert!(!transient(&t));
        }
        t["status"] = json!("Cancelled");
        for msg in [
            "user revoked invite",
            "cancelled after timeout",
            "declined",
            "",
        ] {
            t["error_message"] = json!(msg);
            assert!(!transient(&t));
        }
    }
}
