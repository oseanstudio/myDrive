use super::*;
use iroh::endpoint::{Connection, RecvStream, SendStream};

use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    time::{sleep, timeout},
};

const WAIT: Duration = Duration::from_secs(45);
#[derive(Serialize, Deserialize)]
enum Request {
    Ping,
    Withdraw(String),
    // Legacy receivers ignore the extra field. Legacy senders omit it and
    // must receive only the original reply variants.
    Offer {
        manifest: Arc<Manifest>,
        signature: Signature,
        #[serde(default)]
        watch: bool,
    },
    Check {
        id: String,
        signature: Signature,
    },
}
#[derive(Serialize, Deserialize)]
enum Reply {
    Ready,
    Wait,
    Declined,
    Receive(Vec<u64>),
    Stored,
    Delivered(Signature),
    Watching,
    Known,
    Held,
    NeedOffer,
}
async fn write(stream: &mut SendStream, msg: &impl Serialize) -> Result<()> {
    let bytes = serde_json::to_vec(msg)?;
    ensure!(bytes.len() <= storage::MAX_HEADER);
    timeout(WAIT, stream.write_all(&(bytes.len() as u32).to_be_bytes())).await??;
    timeout(WAIT, stream.write_all(&bytes)).await??;
    Ok(())
}
async fn read<T: serde::de::DeserializeOwned>(stream: &mut RecvStream) -> Result<T> {
    let mut len = [0; 4];
    timeout(WAIT, stream.read_exact(&mut len)).await??;
    let len = u32::from_be_bytes(len) as usize;
    ensure!(len <= storage::MAX_HEADER);
    let mut bytes = vec![0; len];
    timeout(WAIT, stream.read_exact(&mut bytes)).await??;
    Ok(serde_json::from_slice(&bytes)?)
}
fn receipt(offer: &Offer) -> Vec<u8> {
    let mut bytes = b"mydrive/received/1/".to_vec();
    bytes.extend(offer.signature.to_bytes());
    bytes
}

// Race only transport connections. Never send a manifest or file to a runner-up.
// Once a route works, give higher-priority connections a short chance to finish.
async fn preferred<T: Send + 'static>(
    mut attempts: tokio::task::JoinSet<(usize, Option<T>)>,
    grace: Duration,
) -> Option<(usize, T)> {
    let mut best = None;
    let mut deadline = None;
    let mut pending: HashSet<_> = (0..attempts.len()).collect();
    loop {
        let result = match deadline {
            None => attempts.join_next().await,
            Some(limit) => match tokio::time::timeout_at(limit, attempts.join_next()).await {
                Ok(result) => result,
                Err(_) => break,
            },
        };
        let Some(result) = result else { break };
        let Ok((rank, connection)) = result else {
            continue;
        };
        pending.remove(&rank);
        if let Some(connection) = connection {
            if best.as_ref().is_none_or(|(current, _)| rank < *current) {
                best = Some((rank, connection));
                deadline.get_or_insert_with(|| tokio::time::Instant::now() + grace);
            }
        }
        if best
            .as_ref()
            .is_some_and(|(rank, _)| pending.iter().all(|i| i > rank))
        {
            break;
        }
    }
    best
}

impl Node {
    pub(crate) fn start(&self) {
        let n = self.clone();
        tokio::spawn(async move {
            let limit = Arc::new(tokio::sync::Semaphore::new(16));
            while let Some(incoming) = n.ep.accept().await {
                let Ok(slot) = limit.clone().try_acquire_owned() else {
                    incoming.refuse();
                    continue;
                };
                let node = n.clone();
                tokio::spawn(async move {
                    let _slot = slot;
                    if let Ok(Ok(c)) = timeout(Duration::from_secs(10), incoming).await {
                        #[cfg(feature = "desktop-discovery")]
                        if c.alpn() == super::pairing::ALPN {
                            let _ = timeout(Duration::from_secs(8), node.receive_pairing(c)).await;
                            return;
                        }
                        let _ = node.receive(c).await;
                    }
                });
            }
        });
        let n = self.clone();
        tokio::spawn(async move {
            let mut next = Instant::now();
            loop {
                {
                    let mut s = n.state.lock().await;
                    s.dispatcher_started = true;
                    #[cfg(feature = "desktop-discovery")]
                    n.dispatch_pairing_requests(&mut s);
                    if Instant::now() >= next {
                        next = Instant::now() + Duration::from_secs(20);
                        for id in s.settings.peers.keys().cloned() {
                            n.probe_peer(id);
                        }
                    }
                    let ids: Vec<_> = s
                        .jobs
                        .iter()
                        .filter(|(id, j)| {
                            !s.active.contains(*id)
                                && (j.withdraw
                                    || (j.role == Role::Send
                                        && matches!(
                                            j.status.as_str(),
                                            "Pending" | "Invited" | "Paused"
                                        ))
                                    || (j.role == Role::Relay
                                        && j.status == "Stored"
                                        && s.settings.host))
                        })
                        .map(|(id, _)| id.clone())
                        .collect();
                    for id in ids {
                        n.start_dispatch(&mut s, id);
                    }
                }
                sleep(Duration::from_secs(2)).await;
            }
        });
    }
    // User actions and the periodic recovery loop share the same per-job lock.
    pub(super) fn start_dispatch(&self, s: &mut State, id: String) {
        if !s.active.insert(id.clone()) {
            return;
        }
        let node = self.clone();
        let withdrawing = s.jobs[&id].withdraw;
        tokio::spawn(async move {
            let _ = node.dispatch(&id).await;
            let mut s = node.state.lock().await;
            if let Some(j) = s.jobs.get_mut(&id) {
                if j.status == "Active" {
                    j.change(if j.role == Role::Relay {
                        "Stored"
                    } else {
                        "Pending"
                    });
                }
            }
            s.active.remove(&id);
            if !withdrawing && s.jobs[&id].withdraw {
                node.start_dispatch(&mut s, id);
            }
        });
    }
    pub(super) fn probe_peer(&self, id: String) {
        let node = self.clone();
        tokio::spawn(async move {
            let _ = timeout(Duration::from_secs(8), async {
                let connection = node.connect(&id).await?;
                let (mut tx, mut rx) = connection.open_bi().await?;
                write(&mut tx, &Request::Ping).await?;
                if matches!(read(&mut rx).await?, Reply::Ready) {
                    let mut state = node.state.lock().await;
                    if state.settings.peers.contains_key(&id) {
                        state.seen.insert(id, Instant::now());
                    }
                }
                Ok::<_, anyhow::Error>(())
            })
            .await;
        });
    }
    async fn connect(&self, to: &str) -> Result<Connection> {
        let id = endpoint(to)?;
        #[cfg(feature = "desktop-discovery")]
        let address = self.nearby.address(id);
        #[cfg(not(feature = "desktop-discovery"))]
        let address = id;
        let c = timeout(Duration::from_secs(6), self.ep.connect(address, ALPN))
            .await?
            .map_err(|e| anyhow!("{e}"))?;
        Ok(c)
    }
    async fn receive(&self, c: Connection) -> Result<()> {
        let remote = peer(c.remote_id());
        ensure!(self.state.lock().await.settings.peers.contains_key(&remote));
        let (mut tx, mut rx) = timeout(WAIT, c.accept_bi()).await??;
        let req: Request = read(&mut rx).await?;
        self.state
            .lock()
            .await
            .seen
            .insert(remote.clone(), Instant::now());
        let reply = match req {
            Request::Ping => Reply::Ready,
            Request::Withdraw(id) => {
                // Only the authenticated original sender can withdraw its own offer.
                let mut s = self.state.lock().await;
                ensure!(!s.blocked.contains(&id), "Transfer needs recovery");
                if let Some(job) = s.jobs.get_mut(&id) {
                    ensure!(job.offer.manifest.from == remote && job.role == Role::Receive);
                    if job.status == "Publishing" {
                        return Err(anyhow!("Finishing delivery"));
                    }
                    if let Some(sig) = job.receipt {
                        Reply::Delivered(sig)
                    } else {
                        job.change("Cancelled");
                        self.persist(job)?;
                        self.changes.send_replace(());
                        self.clean(job);
                        Reply::Declined
                    }
                } else {
                    Reply::Declined
                }
            }
            Request::Check { id, signature } => {
                let offer = {
                    let s = self.state.lock().await;
                    ensure!(!s.blocked.contains(&id), "Transfer needs recovery");
                    s.jobs
                        .get(&id)
                        .filter(|j| {
                            j.checked_by.as_ref() == Some(&remote) && j.offer.signature == signature
                        })
                        .map(|j| j.offer.clone())
                };
                if let Some(offer) = offer {
                    self.respond(&offer, &remote, true, &mut tx, &mut rx)
                        .await?
                } else {
                    Reply::NeedOffer
                }
            }
            Request::Offer {
                manifest,
                signature,
                watch,
            } => {
                let offer = Offer {
                    manifest,
                    signature,
                };
                let m = &offer.manifest;
                storage::validate(m)?;
                let id = m.id.clone();
                endpoint(&m.from)?
                    .verify(&serde_json::to_vec(m)?, &offer.signature)
                    .map_err(|_| anyhow!("Invalid sender"))?;
                let mut s = self.state.lock().await;
                let direct = m.to == self.me;
                ensure!(!s.blocked.contains(&id), "Transfer needs recovery");
                ensure!(
                    self.incoming_allowed(&s.settings, m, &remote),
                    "Unpaired transfer route"
                );
                if !s.jobs.contains_key(&id) {
                    ensure!(s.jobs.values().filter(|j| !j.done()).count() < 128);
                    ensure!(m.entries.iter().filter(|e| !e.name.contains('/')).count() <= 256);
                    let job = if direct {
                        Job::new(offer.clone(), Role::Receive, "Invited")
                    } else {
                        let reserved = s
                            .jobs
                            .values()
                            .filter(|j| j.role == Role::Relay && !j.done())
                            .fold(0u64, |n, j| {
                                n.saturating_add(j.total().saturating_sub(j.progress))
                            });
                        ensure!(
                            reserved.saturating_add(m.entries.iter().map(|e| e.size).sum::<u64>())
                                <= fs2::available_space(&self.root)?
                                    .saturating_sub(1024 * 1024 * 1024)
                        );
                        Job::new(offer.clone(), Role::Relay, "Pending")
                    };
                    fs::create_dir(self.root.join(&id))?;
                    self.persist(&job)?;
                    s.jobs.insert(id.clone(), job);
                }
                let job = s.jobs.get_mut(&id).unwrap();
                ensure!(job.offer.signature == offer.signature);
                if watch {
                    job.checked_by = Some(remote.clone());
                }
                drop(s);
                self.respond(&offer, &remote, watch, &mut tx, &mut rx)
                    .await?
            }
        };
        write(&mut tx, &reply).await?;
        tx.finish()?;
        let _ = timeout(WAIT, tx.stopped()).await;
        Ok(())
    }
    async fn respond(
        &self,
        offer: &Offer,
        remote: &str,
        watch: bool,
        tx: &mut SendStream,
        rx: &mut RecvStream,
    ) -> Result<Reply> {
        let m = &offer.manifest;
        let id = m.id.clone();
        let mut changes = self.changes.subscribe();
        let mut s = self.state.lock().await;
        ensure!(self.incoming_allowed(&s.settings, m, remote));
        if watch && s.jobs[&id].status == "Invited" {
            // Leave slots free for withdrawals, new offers and other peers.
            let Ok(_slot) = self.waiting.try_acquire() else {
                return Ok(Reply::Known);
            };
            drop(s);
            write(tx, &Reply::Watching).await?;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
            loop {
                s = self.state.lock().await;
                ensure!(self.incoming_allowed(&s.settings, m, remote));
                if s.jobs[&id].status != "Invited" {
                    break;
                }
                drop(s);
                tokio::select! {
                    _ = tokio::time::sleep_until(deadline) => return Ok(Reply::Known),
                    _ = tx.stopped() => return Err(anyhow!("Invitation closed")),
                    _ = changes.changed() => {}
                }
            }
        }
        let job = &s.jobs[&id];
        let reply = if let Some(sig) = job.receipt {
            Reply::Delivered(sig)
        } else if job.status == "Cancelled" {
            Reply::Declined
        } else if job.role == Role::Relay
            && (job.status == "Stored" || job.status == "Active" && job.via.is_some())
        {
            Reply::Stored
        } else if job.status != "Pending" || !s.active.insert(id.clone()) {
            Reply::Wait
        } else {
            s.jobs.get_mut(&id).unwrap().change("Active");
            drop(s);
            let result = self.download(offer, tx, rx, remote).await;
            let mut s = self.state.lock().await;
            s.active.remove(&id);
            if let Some(j) = s.jobs.get_mut(&id) {
                if j.status == "Active" {
                    j.change("Pending");
                }
            }
            if matches!(result, Ok(Reply::Stored)) && s.dispatcher_started {
                self.start_dispatch(&mut s, id);
            }
            result?
        };
        Ok(match reply {
            Reply::Stored if watch => Reply::Held,
            other => other,
        })
    }
    async fn download(
        &self,
        offer: &Offer,
        tx: &mut SendStream,
        rx: &mut RecvStream,
        remote: &str,
    ) -> Result<Reply> {
        let m = &offer.manifest;
        let dir = self.root.join(&m.id);
        let mut offsets = Vec::new();
        for (i, e) in m.entries.iter().enumerate() {
            let size = fs::metadata(dir.join(i.to_string()))
                .map(|x| x.len())
                .unwrap_or(0);
            ensure!(size <= e.size);
            offsets.push(size);
        }
        write(tx, &Reply::Receive(offsets.clone())).await?;
        let mut buf = vec![0; 256 * 1024];
        let mut progress = 0;
        for (i, e) in m.entries.iter().enumerate() {
            if e.dir {
                continue;
            }
            let path = dir.join(i.to_string());
            let mut file = tokio::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&path)
                .await?;
            let mut remaining = e.size - offsets[i];
            progress += offsets[i];
            while remaining > 0 {
                let n = remaining.min(buf.len() as u64) as usize;
                timeout(WAIT, rx.read_exact(&mut buf[..n])).await??;
                let mut s = self.state.lock().await;
                ensure!(self.incoming_allowed(&s.settings, m, remote));
                let j = s.jobs.get_mut(&m.id).unwrap();
                ensure!(j.status == "Active");
                progress += n as u64;
                j.progress = progress;
                drop(s);
                file.write_all(&buf[..n]).await?;
                remaining -= n as u64;
            }
            file.flush().await?;
            drop(file);
            let p = path.clone();
            if tokio::task::spawn_blocking(move || storage::digest(&p)).await?? != e.hash {
                fs::remove_file(path)?;
                return Err(anyhow!("File changed"));
            }
        }
        let mut s = self.state.lock().await;
        ensure!(self.incoming_allowed(&s.settings, m, remote));
        let j = s.jobs.get_mut(&m.id).unwrap();
        ensure!(j.status == "Active");
        if j.role == Role::Relay {
            j.change("Stored");
            j.via = Some(remote.into());
            self.persist(j)?;
            return Ok(Reply::Stored);
        }
        j.change("Publishing");
        self.persist(j)?;
        drop(s);
        let dest = self.downloads.clone();
        let manifest = m.clone();
        let items = tokio::task::spawn_blocking(move || {
            fs::create_dir_all(&dest)?;
            storage::publish(&dir, &dest, &manifest)
        })
        .await?;
        let mut s = self.state.lock().await;
        let j = s.jobs.get_mut(&m.id).unwrap();
        match items {
            Ok(v) => j.items = v,
            Err(e) => {
                j.change("Failed");
                self.persist(j)?;
                return Err(e);
            }
        }
        let sig = self.key.sign(&receipt(offer));
        j.receipt = Some(sig);
        j.change("Completed");
        self.persist(j)?;
        self.clean(j);
        Ok(Reply::Delivered(sig))
    }
    async fn next_route(
        &self,
        targets: &mut Vec<String>,
        race: bool,
    ) -> Option<(String, Connection)> {
        while !targets.is_empty() {
            if !race || targets.len() == 1 {
                let target = targets.remove(0);
                if let Ok(c) = self.connect(&target).await {
                    return Some((target, c));
                }
                continue;
            }
            // A warm direct connection usually wins before we even dial a relay.
            let count = targets.len().min(3);
            let mut attempts = tokio::task::JoinSet::new();
            for (rank, target) in targets.iter().take(count).cloned().enumerate() {
                let node = self.clone();
                attempts.spawn(async move {
                    if rank > 0 {
                        sleep(Duration::from_millis(120 * rank as u64)).await;
                    }
                    (rank, node.connect(&target).await.ok())
                });
            }
            if let Some((rank, c)) = preferred(attempts, Duration::from_millis(550)).await {
                return Some((targets.remove(rank), c));
            }
            targets.drain(..count);
        }
        None
    }
    async fn dispatch(&self, id: &str) -> Result<()> {
        let (job, mut targets) = {
            let s = self.state.lock().await;
            let j = &s.jobs[id];
            ensure!(!j.done() || j.withdraw);
            let m = &j.offer.manifest;
            ensure!(s.settings.peers.contains_key(&m.to));
            if j.role == Role::Relay {
                ensure!(s.settings.host && s.settings.peers.contains_key(&m.from));
            }
            let mut targets = vec![m.to.clone()];
            if j.role == Role::Send && !j.withdraw {
                if let Some(via) = &j.via {
                    if s.settings.relays.contains(via) {
                        targets.insert(0, via.clone())
                    }
                } else {
                    targets.extend(s.settings.relays.iter().filter(|p| **p != m.to).cloned());
                }
            }
            (j.clone(), targets)
        };
        let to = &job.offer.manifest.to;
        // A relay that already holds the payload gets first chance to return its receipt.
        while let Some((target, c)) = self.next_route(&mut targets, job.via.is_none()).await {
            // Pairing, cancellation or relay permissions can change while dialing.
            {
                let s = self.state.lock().await;
                let current = &s.jobs[id];
                ensure!(current.withdraw == job.withdraw && (!current.done() || job.withdraw));
                ensure!(s.settings.peers.contains_key(to));
                if &target != to {
                    ensure!(
                        s.settings.peers.contains_key(&target)
                            && s.settings.relays.contains(&target)
                    );
                }
                if job.role == Role::Relay {
                    ensure!(
                        s.settings.host && s.settings.peers.contains_key(&job.offer.manifest.from)
                    );
                }
            }
            let Ok((mut tx, mut rx)) = c.open_bi().await else {
                continue;
            };
            if job.withdraw {
                write(&mut tx, &Request::Withdraw(id.into())).await?;
                let result: Reply = read(&mut rx).await?;
                let mut s = self.state.lock().await;
                let j = s.jobs.get_mut(id).unwrap();
                if let Reply::Delivered(sig) = result {
                    endpoint(to)?
                        .verify(&receipt(&j.offer), &sig)
                        .map_err(|_| anyhow!("Unconfirmed delivery"))?;
                    j.receipt = Some(sig);
                    j.change("Completed");
                } else {
                    ensure!(matches!(result, Reply::Declined));
                }
                j.withdraw = false;
                self.persist(j)?;
                return Ok(());
            }
            let compact = job.acknowledged_by.as_ref() == Some(&target);
            let req = if compact {
                Request::Check {
                    id: id.to_string(),
                    signature: job.offer.signature,
                }
            } else {
                Request::Offer {
                    manifest: job.offer.manifest.clone(),
                    signature: job.offer.signature,
                    watch: true,
                }
            };
            if write(&mut tx, &req).await.is_err() {
                continue;
            }
            let Ok(Ok(mut reply)) = timeout(Duration::from_secs(10), read::<Reply>(&mut rx)).await
            else {
                if compact {
                    self.state
                        .lock()
                        .await
                        .jobs
                        .get_mut(id)
                        .unwrap()
                        .acknowledged_by = None;
                    return Ok(());
                }
                continue;
            };
            if compact && matches!(reply, Reply::NeedOffer) {
                self.state
                    .lock()
                    .await
                    .jobs
                    .get_mut(id)
                    .unwrap()
                    .acknowledged_by = None;
                return Ok(());
            }
            if &target == to && matches!(reply, Reply::Watching | Reply::Known) {
                let mut changes = self.changes.subscribe();
                {
                    let mut s = self.state.lock().await;
                    let j = s.jobs.get_mut(id).unwrap();
                    ensure!(!j.done());
                    j.acknowledged_by = Some(target.clone());
                    if j.role == Role::Send && j.status != "Invited" {
                        j.change("Invited");
                        self.persist(j)?;
                    }
                }
                if matches!(reply, Reply::Known) {
                    return Ok(());
                }
                let response = read::<Reply>(&mut rx);
                tokio::pin!(response);
                loop {
                    {
                        let s = self.state.lock().await;
                        ensure!(!s.jobs[id].done() && s.settings.peers.contains_key(to));
                        if job.role == Role::Relay {
                            ensure!(
                                s.settings.host
                                    && s.settings.peers.contains_key(&job.offer.manifest.from)
                            );
                        }
                    }
                    tokio::select! {
                        r=&mut response=>{reply=r?;break;}
                        _=changes.changed()=>{}
                    }
                }
                if matches!(reply, Reply::Known) {
                    return Ok(());
                }
            }
            self.state
                .lock()
                .await
                .seen
                .insert(target.clone(), Instant::now());
            if let Reply::Receive(offsets) = reply {
                let entries = &job.offer.manifest.entries;
                ensure!(offsets.len() == entries.len());
                let mut progress = 0;
                let mut buf = vec![0; 256 * 1024];
                for (i, e) in entries.iter().enumerate() {
                    if e.dir {
                        continue;
                    }
                    let mut f =
                        tokio::fs::File::open(self.root.join(id).join(i.to_string())).await?;
                    ensure!(offsets[i] <= e.size);
                    use tokio::io::AsyncSeekExt;
                    f.seek(std::io::SeekFrom::Start(offsets[i])).await?;
                    progress += offsets[i];
                    loop {
                        let n = f.read(&mut buf).await?;
                        if n == 0 {
                            break;
                        }
                        let mut s = self.state.lock().await;
                        ensure!(
                            s.settings.peers.contains_key(&target)
                                && s.settings.peers.contains_key(to)
                        );
                        if job.role == Role::Relay {
                            ensure!(
                                s.settings.host
                                    && s.settings.peers.contains_key(&job.offer.manifest.from)
                            );
                        }
                        if &target != to {
                            ensure!(s.settings.relays.contains(&target));
                        }
                        let j = s.jobs.get_mut(id).unwrap();
                        ensure!(!j.done());
                        j.status = "Active".into();
                        progress += n as u64;
                        j.progress = progress;
                        drop(s);
                        timeout(WAIT, tx.write_all(&buf[..n])).await??;
                    }
                }
                tx.finish()?;
                reply = read::<Reply>(&mut rx).await?;
            }
            let mut s = self.state.lock().await;
            let j = s.jobs.get_mut(id).unwrap();
            if j.done() {
                return Ok(());
            }
            match reply {
                Reply::Delivered(sig) => {
                    endpoint(to)?
                        .verify(&receipt(&job.offer), &sig)
                        .map_err(|_| anyhow!("Unconfirmed delivery"))?;
                    j.receipt = Some(sig);
                    j.change("Completed");
                    self.persist(j)?;
                    self.clean(j);
                }
                Reply::Declined if &target == to || j.via.as_ref() == Some(&target) => {
                    j.change("Cancelled");
                    self.persist(j)?;
                    self.clean(j);
                }
                Reply::Stored | Reply::Held if &target != to => {
                    if matches!(reply, Reply::Held) {
                        j.acknowledged_by = Some(target.clone());
                    }
                    if j.via.is_none() {
                        j.via = Some(target);
                        j.change("Paused");
                        self.persist(j)?;
                    }
                }
                Reply::Wait if &target == to => {
                    if j.role == Role::Send && j.status != "Invited" {
                        j.change("Invited");
                        self.persist(j)?;
                    }
                }
                _ => continue,
            }
            return Ok(());
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compact_check_omits_names_and_legacy_offers_do_not_enable_watching() {
        let id = "a".repeat(32);
        let key = SecretKey::from_bytes(&[3; 32]);
        let manifest = Arc::new(Manifest {
            id: id.clone(),
            from: peer(key.public()),
            to: "destination".into(),
            entries: (0..2500)
                .map(|i| Entry {
                    name: format!("private-image-{i}"),
                    size: 4,
                    dir: false,
                    hash: [153; 32],
                })
                .collect(),
        });
        let signature = key.sign(&serde_json::to_vec(&manifest).unwrap());
        let legacy = json!({"Offer":Offer{manifest:manifest.clone(),signature}});
        assert!(matches!(
            serde_json::from_value::<Request>(legacy).unwrap(),
            Request::Offer { watch: false, .. }
        ));
        let message = serde_json::to_value(Request::Offer {
            manifest,
            signature,
            watch: true,
        })
        .unwrap();
        let previous: Offer = serde_json::from_value(message["Offer"].clone()).unwrap();
        assert_eq!(previous.signature, signature);
        let check = serde_json::to_string(&Request::Check { id, signature }).unwrap();
        assert!(!check.contains("private-image"));
        assert!(check.len() < 512);
        assert!(check.len() * 1000 < message.to_string().len());
        println!(
            "offer={} check={} bytes",
            message.to_string().len() + 4,
            check.len() + 4
        );
    }

    #[tokio::test]
    async fn connections_favor_the_first_reachable_route_with_a_bounded_wait() {
        let mut attempts = tokio::task::JoinSet::new();
        attempts.spawn(async { (0, None) });
        attempts.spawn(async {
            tokio::task::yield_now().await;
            (1, Some("primary"))
        });
        attempts.spawn(async { (2, Some("backup")) });
        assert_eq!(
            preferred(attempts, Duration::from_secs(1)).await,
            Some((1, "primary"))
        );

        let mut attempts = tokio::task::JoinSet::new();
        attempts.spawn(std::future::pending());
        attempts.spawn(std::future::pending());
        attempts.spawn(async { (2, Some("backup")) });
        let route = timeout(
            Duration::from_secs(1),
            preferred(attempts, Duration::from_millis(10)),
        )
        .await;
        assert_eq!(route.unwrap(), Some((2, "backup")));
    }
}
