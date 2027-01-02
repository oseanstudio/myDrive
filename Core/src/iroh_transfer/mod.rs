//! Account-free transfers. The desktop owns one JSON-lines child per profile.
//! Endpoint keys never enter UI replies. Peer IDs use the two UUID-shaped
//! fields of the existing native card model, losslessly encoding all 32 bytes.
#[cfg(feature = "desktop-discovery")]
mod discovery;
#[cfg(feature = "desktop-discovery")]
mod pairing;
mod storage;
#[cfg(test)]
mod tests;
mod usernames;
mod wire;
use anyhow::{anyhow, ensure, Context, Result};
use iroh::{endpoint::presets, Endpoint, EndpointId, SecretKey, Signature};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap, HashSet},
    fs,
    io::{BufRead, Write},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};
use storage::save;
use tokio::sync::Mutex;
const ALPN: &[u8] = b"mydrive/transfer/1";

fn now() -> i64 {
    chrono::Utc::now().timestamp()
}
fn uuid(s: &str) -> String {
    format!(
        "{}-{}-{}-{}-{}",
        &s[..8],
        &s[8..12],
        &s[12..16],
        &s[16..20],
        &s[20..]
    )
}
fn peer(id: EndpointId) -> String {
    let h = hex::encode(id.as_bytes());
    format!("{}:{}", uuid(&h[..32]), uuid(&h[32..]))
}
fn endpoint(id: &str) -> Result<EndpointId> {
    let key: EndpointId = id
        .replace(['-', ':'], "")
        .parse()
        .map_err(|_| anyhow!("Invalid Iroh ID"))?;
    ensure!(peer(key) == id, "Invalid Iroh ID");
    Ok(key)
}
#[derive(Serialize, Deserialize, Clone)]
struct Entry {
    name: String,
    dir: bool,
    size: u64,
    hash: [u8; 32],
}
#[derive(Serialize, Deserialize, Clone)]
struct Manifest {
    id: String,
    from: String,
    to: String,
    entries: Vec<Entry>,
}
#[derive(Serialize, Deserialize, Clone)]
struct Offer {
    manifest: Arc<Manifest>,
    signature: Signature,
}
#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Debug)]
enum Role {
    Send,
    Receive,
    Relay,
}
#[derive(Serialize, Deserialize, Clone)]
struct Job {
    offer: Offer,
    role: Role,
    status: String,
    updated: i64,
    items: Vec<Value>,
    #[serde(default)]
    receipt: Option<Signature>,
    #[serde(default)]
    via: Option<String>,
    #[serde(default)]
    withdraw: bool,
    #[serde(skip)]
    progress: u64,
    // A compact check is valid only for an offer acknowledged in this session.
    #[serde(skip)]
    checked_by: Option<String>,
    #[serde(skip)]
    acknowledged_by: Option<String>,
    #[serde(skip)]
    summary: std::sync::OnceLock<(u64, Vec<String>)>,
}
impl Job {
    fn new(offer: Offer, role: Role, status: &str) -> Self {
        Self {
            offer,
            role,
            status: status.into(),
            updated: now(),
            items: vec![],
            receipt: None,
            via: None,
            withdraw: false,
            progress: 0,
            checked_by: None,
            acknowledged_by: None,
            summary: Default::default(),
        }
    }
    fn change(&mut self, status: &str) {
        self.status = status.into();
        self.updated = now();
    }
    fn done(&self) -> bool {
        matches!(self.status.as_str(), "Completed" | "Cancelled")
    }
    fn summary(&self) -> &(u64, Vec<String>) {
        self.summary.get_or_init(|| {
            let mut total = 0;
            let mut names = Vec::new();
            for e in &self.offer.manifest.entries {
                total += e.size;
                if !e.name.contains('/') {
                    names.push(e.name.clone());
                }
            }
            (total, names)
        })
    }
    fn total(&self) -> u64 {
        self.summary().0
    }
    fn view(&self) -> Value {
        let m = &self.offer.manifest;
        let incoming = self.role == Role::Receive;
        let names = &self.summary().1;
        let link = |n: &str| {
            let s = n.to_ascii_lowercase();
            s.ends_with(".url") || s.ends_with(".webloc")
        };
        let links: Vec<_> = self
            .items
            .iter()
            .filter(|i| i["is_directory"] == false && link(i["name"].as_str().unwrap_or("")))
            .map(|i| &i["path"])
            .collect();
        let complete = self.status == "Completed";
        let link_only = incoming
            && m.entries.len() <= 16
            && m.entries
                .iter()
                .all(|e| !e.dir && e.size > 0 && e.size <= 65536 && link(&e.name));
        json!({
            "transfer_id": uuid(&m.id),
            "direction": if incoming { "Incoming" } else { "Outgoing" },
            "peer": if incoming { &m.from } else { &m.to },
            "item_names": names, "total_bytes": self.total(), "updated_at":self.updated,
            "status":self.status, "completed":complete, "has_error":self.status=="Failed",
            "error_message": if self.status=="Failed" { Some("Iroh could not save the transfer. Check the download folder and available space.") } else { None },
            "dismissed":self.status=="Cancelled",
            "progress": if complete {self.total()} else {self.progress},
            "link_only":link_only, "link_files":links, "received_items":self.items,"via":self.via
        })
    }
}
#[derive(Default, Serialize, Deserialize, Clone)]
struct Settings {
    peers: BTreeMap<String, String>,
    relays: Vec<String>,
    host: bool,
    #[serde(default)]
    username: Option<String>,
    #[serde(default)]
    username_name: Option<String>,
    #[cfg(feature = "desktop-discovery")]
    #[serde(default)]
    pairing: pairing::Requests,
}
struct State {
    settings: Settings,
    jobs: HashMap<String, Job>,
    blocked: HashSet<String>,
    active: HashSet<String>,
    dispatcher_started: bool,
    seen: HashMap<String, Instant>,
    #[cfg(feature = "desktop-discovery")]
    pairing_active: HashSet<String>,
    #[cfg(feature = "desktop-discovery")]
    pairing_next: HashMap<String, Instant>,
}
#[derive(Clone)]
pub(crate) struct Node {
    ep: Endpoint,
    key: SecretKey,
    me: String,
    root: PathBuf,
    downloads: PathBuf,
    state: Arc<Mutex<State>>,
    changes: tokio::sync::watch::Sender<()>,
    waiting: Arc<tokio::sync::Semaphore>,
    #[cfg(feature = "desktop-discovery")]
    nearby: discovery::Nearby,
    #[cfg(feature = "desktop-discovery")]
    pair_name: String,
}
impl Node {
    pub(crate) async fn close(&self) {
        self.ep.close().await
    }
    pub(crate) async fn open(root: PathBuf, downloads: PathBuf) -> Result<(Self, fs::File)> {
        ensure!(root.is_absolute() && downloads.is_absolute());
        fs::create_dir_all(&root)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&root, fs::Permissions::from_mode(0o700))?;
        }
        let lock = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(root.join("lock"))?;
        // On macOS a just-closed profile can briefly remain locked during restart.
        // Never proceed without the exclusive lock or retry other filesystem errors.
        let deadline = Instant::now() + Duration::from_millis(250);
        loop {
            match fs2::FileExt::try_lock_exclusive(&lock) {
                Ok(()) => break,
                Err(e)
                    if cfg!(target_os = "macos")
                        && e.kind() == std::io::ErrorKind::WouldBlock
                        && Instant::now() < deadline =>
                {
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
                Err(e) => return Err(e).context("Iroh is already running"),
            }
        }
        let path = root.join("identity");
        if !path.exists() {
            let mut bytes = [0; 32];
            getrandom::fill(&mut bytes).map_err(|_| anyhow!("Cannot create device identity"))?;
            let mut file = tempfile::NamedTempFile::new_in(&root)?;
            file.write_all(&bytes)?;
            file.as_file().sync_all()?;
            file.persist_noclobber(&path)?;
        }
        let secret: [u8; 32] = fs::read(&path)?
            .try_into()
            .map_err(|_| anyhow!("Invalid identity"))?;
        let key = SecretKey::from_bytes(&secret);
        let settings = if root.join("peers").exists() {
            serde_json::from_slice(&fs::read(root.join("peers"))?)?
        } else {
            Settings::default()
        };
        let mut jobs = HashMap::new();
        let mut blocked = HashSet::new();
        for item in fs::read_dir(&root)? {
            let item = item?;
            let id = item.file_name().to_string_lossy().to_string();
            if id.len() != 32 || !id.bytes().all(|b| b.is_ascii_hexdigit()) {
                continue;
            }
            // Keep damaged records and staged files intact. An unknown delivery or
            // cancellation state must never turn into a fresh invitation.
            let load = || -> Result<Job> {
                ensure!(item.file_type()?.is_dir());
                let path = item.path().join("record");
                ensure!(fs::symlink_metadata(&path)?.is_file());
                let job: Job = serde_json::from_slice(&fs::read(path)?)?;
                storage::validate(&job.offer.manifest)?;
                ensure!(job.offer.manifest.id == id);
                Ok(job)
            };
            let Ok(mut job) = load() else {
                blocked.insert(id.to_ascii_lowercase());
                continue;
            };
            if job.status == "Active" {
                job.change(if job.role == Role::Relay && job.via.is_some() {
                    "Stored"
                } else {
                    "Pending"
                })
            }
            if job.status == "Publishing" {
                job.change("Failed")
            }
            jobs.insert(id, job);
        }
        let ep = Endpoint::builder(presets::N0)
            .secret_key(key.clone())
            .alpns(vec![
                ALPN.to_vec(),
                #[cfg(feature = "desktop-discovery")]
                pairing::ALPN.to_vec(),
            ])
            .bind()
            .await
            .map_err(|e| anyhow!("{e}"))?;
        let me = peer(ep.id());
        let state = State {
            settings,
            jobs,
            blocked,
            active: HashSet::new(),
            dispatcher_started: false,
            seen: HashMap::new(),
            #[cfg(feature = "desktop-discovery")]
            pairing_active: HashSet::new(),
            #[cfg(feature = "desktop-discovery")]
            pairing_next: HashMap::new(),
        };
        Ok((
            Self {
                ep,
                key,
                me,
                root,
                downloads,
                state: Arc::new(Mutex::new(state)),
                changes: tokio::sync::watch::channel(()).0,
                waiting: Arc::new(tokio::sync::Semaphore::new(12)),
                #[cfg(feature = "desktop-discovery")]
                nearby: discovery::Nearby::default(),
                #[cfg(feature = "desktop-discovery")]
                pair_name: discovery::device_name(),
            },
            lock,
        ))
    }
    fn incoming_allowed(&self, config: &Settings, m: &Manifest, remote: &str) -> bool {
        if m.from == m.to
            || m.from == self.me
            || !config.peers.contains_key(&m.from)
            || !config.peers.contains_key(remote)
        {
            return false;
        }
        if m.to == self.me {
            remote == m.from || config.relays.iter().any(|r| r == remote)
        } else {
            config.host && remote == m.from && config.peers.contains_key(&m.to)
        }
    }
    fn persist(&self, job: &Job) -> Result<()> {
        save(&self.root.join(&job.offer.manifest.id).join("record"), job)
    }
    fn clean(&self, job: &Job) {
        let dir = self.root.join(&job.offer.manifest.id);
        for i in 0..job.offer.manifest.entries.len() {
            let _ = fs::remove_file(dir.join(i.to_string()));
        }
    }
    pub(crate) async fn command(&self, q: Value) -> Result<Value> {
        let field = |name: &str| q[name].as_str().unwrap_or("");
        ensure!(
            field("owner").is_empty() || field("owner") == self.me,
            "Device changed"
        );
        let action = field("action");
        if matches!(
            action,
            "username.lookup"
                | "username.publish"
                | "username.hide"
                | "username.allow"
                | "username.revoke"
        ) {
            let action = action.to_owned();
            return self.usernames(&action, q).await;
        }
        #[cfg(feature = "desktop-discovery")]
        if matches!(
            action,
            "pair.request" | "pair.accept" | "pair.decline" | "pair.cancel"
        ) {
            return self.pairing_command(action, &q).await;
        }
        let mut s = self.state.lock().await;
        match action {
            "activity" => {
                let mut jobs: Vec<_> = s.jobs.values().filter(|j| j.role == Role::Send).collect();
                jobs.sort_by_key(|j| std::cmp::Reverse(j.updated));
                let entries:Vec<_>=jobs.into_iter().take(100).map(|j|{
                    let m=&j.offer.manifest;
                    let names=&j.summary().1;
                    let detail=match j.status.as_str(){
                        "Paused"=>format!("Stored on {} until the destination confirms receipt",j.via.as_ref().and_then(|k|s.settings.peers.get(k)).map(String::as_str).unwrap_or("a trusted relay")),
                        "Pending"=>"Waiting for the other device".into(),
                        "Invited"=>"Waiting for approval".into(),
                        _=>String::new()
                    };
                    json!({
                        "id":uuid(&m.id),"at":j.updated,"peer":m.to,"kind":"Iroh",
                        "name":names.join(", "),"detail":detail,"status":j.status,"can_retry":j.status=="Failed"
                    })
                }).collect();
                Ok(json!({"ok":true,"entries":entries}))
            }
            "poll" | "status" | "search" => {
                #[cfg(feature = "desktop-discovery")]
                let nearby = self.nearby.devices(&s.settings.peers);
                #[cfg(not(feature = "desktop-discovery"))]
                let nearby: Vec<Value> = Vec::new();
                #[cfg(feature = "desktop-discovery")]
                let pair_requests = s.settings.pairing.view();
                #[cfg(not(feature = "desktop-discovery"))]
                let pair_requests: Vec<Value> = Vec::new();
                let (user, device) = self.me.split_once(':').unwrap();
                let mut devices = Vec::new();
                for (id, name) in &s.settings.peers {
                    let online = s.seen.get(id).is_some_and(|at| at.elapsed().as_secs() < 35);
                    devices.push(json!({
                        "peer":id, "name":name, "kind":"Desktop", "name_known":true,
                        "history":false, "online":online, "can_relay":false,
                        "iroh_id":endpoint(id)?.to_string()
                    }));
                }
                let mut jobs: Vec<_> = s.jobs.values().filter(|j| j.role != Role::Relay).collect();
                jobs.sort_by_key(|j| std::cmp::Reverse(j.updated));
                let transfers: Vec<_> = jobs
                    .iter()
                    .enumerate()
                    .filter(|(i, j)| *i < 100 || !j.done())
                    .map(|(_, j)| j.view())
                    .collect();
                Ok(json!({
                    "ok":true,
                    "status":{
                        "authenticated":true,"user_id":user,"device_id":device,
                        "current_device_named":true,"native_auto_accept_disabled":true,
                        "receive_policy_verified":true,"desktop_session":false,
                        "registration":"REGISTERED","iroh_id":self.ep.id().to_string()
                    },
                    "devices":devices,"nearby":nearby,"pair_requests":pair_requests,"people":[],"transfers":transfers,
                    "relays":s.settings.relays,"host":s.settings.host,"username":s.settings.username,
                    "username_name":s.settings.username_name,
                    "holding":s.jobs.values().filter(|j|j.role==Role::Relay && !j.done()).count(),
                    "recovery_count":s.blocked.len()
                }))
            }
            "pair" | "forget" | "relay" | "host" => {
                let mut config = s.settings.clone();
                let mut paired = None;
                if action == "host" {
                    config.host = q["enabled"].as_bool().context("Choose a relay setting")?;
                } else {
                    let key: EndpointId = field("id")
                        .trim()
                        .parse()
                        .map_err(|_| anyhow!("Paste the other device's Iroh ID"))?;
                    ensure!(key != self.ep.id(), "This is your own device");
                    let id = peer(key);
                    if action == "pair" {
                        let name = field("name").trim();
                        ensure!(
                            !name.is_empty()
                                && name.len() <= 100
                                && !name.chars().any(char::is_control),
                            "Enter a device name"
                        );
                        ensure!(config.peers.len() < 128 || config.peers.contains_key(&id));
                        config.peers.insert(id.clone(), name.into());
                        #[cfg(feature = "desktop-discovery")]
                        config.pairing.forget(&id);
                        paired = Some(id);
                    } else {
                        ensure!(config.peers.contains_key(&id), "Pair this device first");
                        config.relays.retain(|p| p != &id);
                        if action == "forget" {
                            config.peers.remove(&id);
                            #[cfg(feature = "desktop-discovery")]
                            config.pairing.forget(&id);
                            s.seen.remove(&id);
                        } else if q["enabled"] == true {
                            config.relays.push(id);
                        }
                    }
                }
                // Revocation also invalidates pending invitations and queued copies.
                // Re-pairing later must never release old files.
                if action == "forget" {
                    for job in s.jobs.values_mut() {
                        let m = &job.offer.manifest;
                        if !job.done()
                            && job.status != "Publishing"
                            && [&m.from, &m.to]
                                .iter()
                                .any(|id| **id != self.me && !config.peers.contains_key(*id))
                        {
                            job.change("Cancelled");
                            self.persist(job)?;
                            self.clean(job);
                        }
                    }
                }
                save(&self.root.join("peers"), &config)?;
                s.settings = config;
                self.changes.send_replace(());
                if let Some(id) = paired {
                    if s.dispatcher_started {
                        self.probe_peer(id.clone());
                    }
                    let online = s
                        .seen
                        .get(&id)
                        .is_some_and(|seen| seen.elapsed().as_secs() < 35);
                    return Ok(json!({"ok":true, "device":{
                        "peer":id, "name":s.settings.peers[&id], "kind":"Desktop", "name_known":true,
                        "history":false, "online":online, "can_relay":false
                    }}));
                }
                Ok(json!({"ok":true}))
            }
            "send" => {
                let to = field("peer").to_string();
                ensure!(
                    s.settings.peers.contains_key(&to),
                    "Pair the destination first"
                );
                ensure!(
                    s.jobs.values().filter(|j| !j.done()).count() < 128,
                    "Finish or cancel pending transfers first"
                );
                drop(s);
                let paths = serde_json::from_value(q["paths"].clone())?;
                let node = self.clone();
                let job = tokio::task::spawn_blocking(move || {
                    storage::stage(&node.root, paths, node.me, to, &node.key)
                })
                .await??;
                let id = job.offer.manifest.id.clone();
                let mut s = self.state.lock().await;
                s.jobs.insert(id.clone(), job);
                // The first sweep handles any sends queued before start().
                if s.dispatcher_started {
                    self.start_dispatch(&mut s, id.clone());
                }
                Ok(json!({"ok":true,"transfer_id":uuid(&id)}))
            }
            "accept" | "accept-manual" | "cancel" | "retry" => {
                let id = field("id").replace('-', "").to_ascii_lowercase();
                let job = s.jobs.get_mut(&id).context("Unknown transfer")?;
                if action == "cancel" {
                    ensure!(
                        !job.done() && job.status != "Publishing" && job.via.is_none(),
                        "Transfer already handed off"
                    );
                    job.withdraw = job.role == Role::Send;
                    job.change("Cancelled");
                } else if action == "retry" {
                    ensure!(job.role == Role::Send && job.status == "Failed");
                    job.change("Pending");
                } else {
                    ensure!(
                        job.role == Role::Receive && job.status == "Invited",
                        "Invitation no longer available"
                    );
                    job.change("Pending");
                }
                self.persist(job)?;
                if job.done() {
                    self.clean(job);
                }
                self.changes.send_replace(());
                if (job.withdraw || action == "retry") && s.dispatcher_started {
                    self.start_dispatch(&mut s, id.clone());
                }
                Ok(json!({"ok":true,"transfer_id":uuid(&id),"phase":"receiving_confirmed"}))
            }
            _ => Err(anyhow!("Unsupported Iroh operation")),
        }
    }
}

pub fn run(mut args: impl Iterator<Item = std::ffi::OsString>) -> Result<()> {
    let root = PathBuf::from(args.next().context("Missing profile")?);
    let downloads = PathBuf::from(args.next().context("Missing download directory")?);
    ensure!(
        !downloads.starts_with(&root),
        "Choose a folder outside the private Iroh profile"
    );
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(3)
        .enable_all()
        .build()?
        .block_on(async {
            let (node, _lock) = Node::open(root, downloads).await?;
            node.start();
            #[cfg(feature = "desktop-discovery")]
            let _discovery = node.start_discovery();
            let (tx, mut rx) = tokio::sync::mpsc::channel(4);
            std::thread::spawn(move || {
                for line in std::io::stdin().lock().lines().map_while(Result::ok) {
                    if line.len() > 1024 * 1024 || tx.blocking_send(line).is_err() {
                        break;
                    }
                }
            });
            while let Some(line) = rx.recv().await {
                if line == "STOP" {
                    break;
                }
                let response = match serde_json::from_str(&line) {
                    Ok(q) => node.command(q).await,
                    Err(e) => Err(e.into()),
                };
                println!(
                    "{}",
                    response.unwrap_or_else(|e| json!({"ok":false,"error":e.to_string()}))
                );
            }
            node.close().await;
            Ok(())
        })
}
