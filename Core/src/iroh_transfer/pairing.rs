//! Pairing is an explicit exchange over an authenticated Iroh connection.
//! This ALPN carries only bounded invitations and never accepts file offers.
use super::*;
use iroh::endpoint::Connection;
use tokio::time::timeout;

pub(super) const ALPN: &[u8] = b"mydrive/pair/1";
const LIFETIME: i64 = 15 * 60;
const MAX_REQUESTS: usize = 32;
const MAX_CONNECTING: usize = 4;
const MAX_MESSAGE: usize = 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
enum Phase {
    Waiting,
    Pending,
    Declined,
    Cancelling,
    Withdrawn,
}

#[derive(Clone, Serialize, Deserialize)]
struct Invitation {
    id: String,
    name: String,
    expires: i64,
    phase: Phase,
}

impl Invitation {
    fn live(&self) -> bool {
        self.expires > now()
    }
}

#[derive(Default, Clone, Serialize, Deserialize)]
pub(super) struct Requests {
    incoming: BTreeMap<String, Invitation>,
    outgoing: BTreeMap<String, Invitation>,
}

impl Requests {
    fn prune(&mut self) {
        self.incoming.retain(|_, request| request.live());
        self.outgoing.retain(|_, request| request.live());
    }

    pub(super) fn forget(&mut self, peer: &str) {
        self.incoming.remove(peer);
        self.outgoing.remove(peer);
    }

    pub(super) fn view(&self) -> Vec<Value> {
        self.incoming
            .iter()
            .filter(|(_, request)| request.live() && request.phase == Phase::Pending)
            .map(|(peer, request)| request_view(peer, request, "Incoming"))
            .chain(
                self.outgoing
                    .iter()
                    .filter(|(_, request)| request.live())
                    .map(|(peer, request)| request_view(peer, request, "Outgoing")),
            )
            .collect()
    }
}

fn request_view(peer: &str, request: &Invitation, direction: &str) -> Value {
    json!({
        "peer": peer, "id":request.id, "name":request.name,
        "direction":direction, "status":request.phase,
    })
}

#[derive(Serialize, Deserialize)]
enum Message {
    Invite { id: String, name: String },
    Withdraw { id: String },
}

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
enum Reply {
    Pending,
    Accepted,
    Declined,
    Withdrawn,
    Busy,
}

fn valid_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

impl Node {
    fn save_pairing(&self, state: &mut State, settings: Settings) -> Result<()> {
        save(&self.root.join("peers"), &settings)?;
        state.settings = settings;
        self.changes.send_replace(());
        Ok(())
    }

    pub(super) async fn pairing_command(&self, action: &str, q: &Value) -> Result<Value> {
        let field = |name: &str| q[name].as_str().unwrap_or("");
        let mut state = self.state.lock().await;
        let mut settings = state.settings.clone();
        settings.pairing.prune();

        if action == "pair.request" {
            let id: EndpointId = field("id")
                .trim()
                .parse()
                .map_err(|_| anyhow!("Invalid Iroh ID"))?;
            ensure!(id != self.ep.id(), "This is your own device");
            let peer = peer(id);
            if settings.peers.contains_key(&peer) {
                return Ok(
                    json!({"ok":true, "paired":true, "pair_requests":settings.pairing.view()}),
                );
            }
            ensure!(settings.peers.len() < 128, "Too many paired devices");
            let name = field("name").trim();
            ensure!(usernames::valid_device_name(name), "Enter a device name");
            if let Some(request) = settings.pairing.outgoing.get(&peer) {
                ensure!(
                    request.phase != Phase::Cancelling,
                    "The last request is still cancelling"
                );
                if request.phase != Phase::Declined {
                    return Ok(json!({"ok":true, "pair_requests":settings.pairing.view()}));
                }
            } else {
                ensure!(
                    settings.pairing.outgoing.len() < MAX_REQUESTS,
                    "Too many pending pairing requests"
                );
            }
            let mut token = [0; 16];
            getrandom::fill(&mut token).map_err(|_| anyhow!("Cannot create pairing request"))?;
            settings.pairing.outgoing.insert(
                peer.clone(),
                Invitation {
                    id: hex::encode(token),
                    name: name.to_owned(),
                    expires: now() + LIFETIME,
                    phase: Phase::Waiting,
                },
            );
            self.save_pairing(&mut state, settings)?;
            state.pairing_next.remove(&peer);
            if state.dispatcher_started {
                self.dispatch_pairing_requests(&mut state);
            }
            return Ok(json!({"ok":true, "pair_requests":state.settings.pairing.view()}));
        }

        let peer = field("peer");
        endpoint(peer)?;
        let id = field("id");
        if action == "pair.cancel" {
            let request = settings
                .pairing
                .outgoing
                .get_mut(peer)
                .filter(|r| r.id == id)
                .context("This pairing request expired")?;
            if request.phase == Phase::Declined {
                settings.pairing.outgoing.remove(peer);
            } else {
                request.phase = Phase::Cancelling;
            }
        } else {
            let request = settings
                .pairing
                .incoming
                .get_mut(peer)
                .filter(|r| r.id == id && r.phase == Phase::Pending)
                .context("This pairing request expired or was already answered")?;
            if action == "pair.accept" {
                ensure!(
                    settings.peers.len() < 128 || settings.peers.contains_key(peer),
                    "Too many paired devices"
                );
                settings.peers.insert(peer.to_owned(), request.name.clone());
                settings.pairing.forget(peer);
            } else {
                request.phase = Phase::Declined;
            }
        }
        self.save_pairing(&mut state, settings)?;
        state.pairing_next.remove(peer);
        if state.dispatcher_started && action == "pair.cancel" {
            self.dispatch_pairing_requests(&mut state);
        }
        if action == "pair.accept" {
            return Ok(
                json!({"ok":true, "pair_requests":state.settings.pairing.view(), "device":{
                    "peer":peer, "name":state.settings.peers[peer], "kind":"Desktop", "name_known":true,
                    "history":false, "online":false, "can_relay":false
                }}),
            );
        }
        Ok(json!({"ok":true, "pair_requests": state.settings.pairing.view()}))
    }

    pub(super) async fn receive_pairing(&self, connection: Connection) -> Result<()> {
        let remote = peer(connection.remote_id());
        let (mut tx, mut rx) = connection.accept_bi().await?;
        let request = serde_json::from_slice(&rx.read_to_end(MAX_MESSAGE).await?)?;
        let reply = self.answer_pairing(&remote, request).await?;
        tx.write_all(&serde_json::to_vec(&reply)?).await?;
        tx.finish()?;
        let _ = tx.stopped().await;
        Ok(())
    }

    async fn answer_pairing(&self, peer: &str, message: Message) -> Result<Reply> {
        ensure!(peer != self.me);
        let mut state = self.state.lock().await;
        let mut settings = state.settings.clone();
        settings.pairing.prune();
        match message {
            Message::Withdraw { id } => {
                ensure!(valid_id(&id));
                if let Some(request) = settings.pairing.incoming.get_mut(peer) {
                    if request.id == id && request.phase == Phase::Pending {
                        request.phase = Phase::Withdrawn;
                        self.save_pairing(&mut state, settings)?;
                    }
                }
                Ok(Reply::Withdrawn)
            }
            Message::Invite { id, name } => {
                ensure!(valid_id(&id) && usernames::valid_device_name(&name));
                if settings.peers.contains_key(peer) {
                    return Ok(Reply::Accepted);
                }
                if let Some(request) = settings.pairing.incoming.get(peer) {
                    match request.phase {
                        Phase::Declined => return Ok(Reply::Declined),
                        Phase::Withdrawn if request.id == id => return Ok(Reply::Withdrawn),
                        Phase::Withdrawn => {}
                        _ if request.id == id => return Ok(Reply::Pending),
                        _ => return Ok(Reply::Busy),
                    }
                } else if settings.pairing.incoming.len() >= MAX_REQUESTS {
                    return Ok(Reply::Busy);
                }
                settings.pairing.incoming.insert(
                    peer.to_owned(),
                    Invitation {
                        id,
                        name,
                        expires: now() + LIFETIME,
                        phase: Phase::Pending,
                    },
                );
                self.save_pairing(&mut state, settings)?;
                Ok(Reply::Pending)
            }
        }
    }

    pub(super) fn dispatch_pairing_requests(&self, state: &mut State) {
        let free = MAX_CONNECTING.saturating_sub(state.pairing_active.len());
        if free == 0 {
            return;
        }
        let now = Instant::now();
        state.pairing_next.retain(|peer, _| {
            state
                .settings
                .pairing
                .outgoing
                .get(peer)
                .is_some_and(Invitation::live)
        });
        let mut ready: Vec<_> = state
            .settings
            .pairing
            .outgoing
            .iter()
            .filter(|(peer, request)| {
                request.live()
                    && request.phase != Phase::Declined
                    && !state.pairing_active.contains(*peer)
                    && state
                        .pairing_next
                        .get(*peer)
                        .is_none_or(|next| *next <= now)
            })
            .collect();
        ready.sort_by_key(|(peer, _)| state.pairing_next.get(*peer).copied());
        for (peer, request) in ready.into_iter().take(free) {
            state.pairing_active.insert(peer.clone());
            state
                .pairing_next
                .insert(peer.clone(), now + Duration::from_secs(4));
            let node = self.clone();
            let peer = peer.clone();
            let request = request.clone();
            tokio::spawn(async move {
                let reply = timeout(
                    Duration::from_secs(8),
                    node.exchange_pairing(&peer, &request),
                )
                .await;
                let mut state = node.state.lock().await;
                state.pairing_active.remove(&peer);
                if let Ok(Ok(reply)) = reply {
                    let _ = node.finish_pairing(&mut state, &peer, &request, reply);
                }
            });
        }
    }

    async fn exchange_pairing(&self, peer: &str, request: &Invitation) -> Result<Reply> {
        let address = self.nearby.address(endpoint(peer)?);
        let connection = self
            .ep
            .connect(address, ALPN)
            .await
            .map_err(|e| anyhow!("{e}"))?;
        let (mut tx, mut rx) = connection.open_bi().await?;
        let message = if request.phase == Phase::Cancelling {
            Message::Withdraw {
                id: request.id.clone(),
            }
        } else {
            Message::Invite {
                id: request.id.clone(),
                name: self.pair_name.clone(),
            }
        };
        tx.write_all(&serde_json::to_vec(&message)?).await?;
        tx.finish()?;
        Ok(serde_json::from_slice(&rx.read_to_end(MAX_MESSAGE).await?)?)
    }

    fn finish_pairing(
        &self,
        state: &mut State,
        peer: &str,
        sent: &Invitation,
        reply: Reply,
    ) -> Result<()> {
        let mut settings = state.settings.clone();
        let Some(current) = settings
            .pairing
            .outgoing
            .get_mut(peer)
            .filter(|r| r.live() && r.id == sent.id && r.phase == sent.phase)
        else {
            return Ok(());
        };
        match (current.phase, reply) {
            (Phase::Cancelling, Reply::Withdrawn) => {
                settings.pairing.outgoing.remove(peer);
            }
            (Phase::Waiting | Phase::Pending, Reply::Accepted) => {
                ensure!(settings.peers.len() < 128 || settings.peers.contains_key(peer));
                settings.peers.insert(peer.to_owned(), current.name.clone());
                settings.pairing.forget(peer);
                self.save_pairing(state, settings)?;
                state.seen.insert(peer.to_owned(), Instant::now());
                return Ok(());
            }
            (Phase::Waiting, Reply::Pending) => current.phase = Phase::Pending,
            (Phase::Waiting | Phase::Pending, Reply::Declined) => current.phase = Phase::Declined,
            _ => return Ok(()),
        }
        self.save_pairing(state, settings)
    }
}
