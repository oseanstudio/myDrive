//! Desktop discovery supplies address hints. Pairing and transfer authorization
//! still use the authenticated Iroh endpoint ID.
use super::*;
use iroh::EndpointAddr;
use mdns_sd::{IfKind, ServiceDaemon, ServiceEvent, ServiceInfo};
use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::Mutex as SyncMutex,
};
use tokio::{net::UdpSocket, task::JoinHandle, time};

const SERVICE: &str = "_mydrive-iroh._udp.local.";
const TAIL_PORT: u16 = 37592;
const QUERY: &[u8] = b"mydrive-discovery/1?";
const MAX_DEVICES: usize = 128;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Network {
    Lan,
    Tailscale,
}

#[derive(Clone)]
struct Device {
    id: EndpointId,
    name: String,
    addresses: Vec<SocketAddr>,
    network: Network,
    expires: Option<Instant>,
}

#[derive(Clone, Default)]
pub(super) struct Nearby(Arc<SyncMutex<HashMap<String, Device>>>);

impl Nearby {
    fn insert(&self, key: String, device: Device) {
        let mut entries = self.0.lock().unwrap();
        entries.retain(|_, device| device.live());
        if entries.len() < MAX_DEVICES || entries.contains_key(&key) {
            entries.insert(key, device);
        }
    }

    pub(super) fn devices(&self, paired: &BTreeMap<String, String>) -> Vec<Value> {
        let entries = self.0.lock().unwrap();
        let mut unique = BTreeMap::new();
        for device in entries.values().filter(|device| device.live()) {
            let id = peer(device.id);
            if paired.contains_key(&id) {
                continue;
            }
            // Prefer the LAN entry when a device is visible through both networks.
            if !unique.contains_key(&id) || device.network == Network::Lan {
                unique.insert(
                    id.clone(),
                    json!({
                        "peer": id, "id": device.id.to_string(), "name": device.name,
                        "network": if device.network == Network::Lan { "LAN" } else { "Tailscale" }
                    }),
                );
            }
        }
        unique.into_values().collect()
    }

    pub(super) fn address(&self, id: EndpointId) -> EndpointAddr {
        let mut endpoint = EndpointAddr::new(id);
        for device in self
            .0
            .lock()
            .unwrap()
            .values()
            .filter(|d| d.id == id && d.live())
        {
            for address in &device.addresses {
                endpoint = endpoint.with_ip_addr(*address);
            }
        }
        endpoint
    }
}

impl Device {
    fn live(&self) -> bool {
        self.expires.is_none_or(|expiry| expiry > Instant::now())
    }
}

pub(super) struct Discovery {
    lan: Option<(ServiceDaemon, String)>,
    tasks: Vec<JoinHandle<()>>,
}

impl Drop for Discovery {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
        if let Some((lan, fullname)) = &self.lan {
            let _ = lan.unregister(fullname);
            let _ = lan.shutdown();
        }
    }
}

fn endpoint_port(node: &Node) -> Option<u16> {
    node.ep
        .bound_sockets()
        .iter()
        .find(|a| a.is_ipv4())
        .map(SocketAddr::port)
}

pub(super) fn device_name() -> String {
    let name = std::env::var("MYDRIVE_DEVICE_NAME")
        .ok()
        .or_else(|| std::env::var("COMPUTERNAME").ok())
        .or_else(|| {
            let output = std::process::Command::new("/bin/hostname").output().ok()?;
            output
                .status
                .success()
                .then(|| String::from_utf8_lossy(&output.stdout).trim().to_owned())
        });
    name.filter(|s| usernames::valid_device_name(s))
        .unwrap_or_else(|| "myDrive".into())
}

impl Node {
    pub(super) fn start_discovery(&self) -> Discovery {
        let mut discovery = Discovery {
            lan: None,
            tasks: Vec::new(),
        };
        let Some(port) = endpoint_port(self) else {
            return discovery;
        };
        let id = self.ep.id();
        let name = device_name();
        if let Ok((daemon, fullname, task)) = start_lan(id, name.clone(), port, self.nearby.clone())
        {
            discovery.lan = Some((daemon, fullname));
            discovery.tasks.push(task);
        }
        let nearby = self.nearby.clone();
        discovery.tasks.push(tokio::spawn(async move {
            run_tailscale(id, name, port, nearby).await;
        }));
        discovery
    }
}

fn start_lan(
    id: EndpointId,
    name: String,
    port: u16,
    nearby: Nearby,
) -> Result<(ServiceDaemon, String, JoinHandle<()>)> {
    let hex = id.to_string();
    let service = ServiceInfo::new(
        SERVICE,
        &hex[..32],
        &format!("mydrive-{}.local.", &hex[..16]),
        "",
        port,
        [("id", hex.as_str()), ("name", name.as_str())].as_slice(),
    )?
    .enable_addr_auto();
    let fullname = service.get_fullname().to_owned();
    let daemon = ServiceDaemon::new()?;
    let setup = (|| {
        daemon.disable_interface(vec![IfKind::LoopbackV4, IfKind::LoopbackV6])?;
        let events = daemon.browse(SERVICE)?;
        daemon.register(service)?;
        Ok::<_, anyhow::Error>(events)
    })();
    let events = match setup {
        Ok(events) => events,
        Err(error) => {
            let _ = daemon.shutdown();
            return Err(error);
        }
    };
    let task = tokio::spawn(async move {
        while let Ok(event) = events.recv_async().await {
            match event {
                ServiceEvent::ServiceResolved(info) => {
                    let Some(remote) = info
                        .get_property_val_str("id")
                        .and_then(|s| s.parse::<EndpointId>().ok())
                    else {
                        continue;
                    };
                    let Some(name) = info
                        .get_property_val_str("name")
                        .filter(|s| usernames::valid_device_name(s))
                    else {
                        continue;
                    };
                    let port = info.get_port();
                    if remote == id || port == 0 {
                        continue;
                    }
                    let addresses: Vec<_> = info
                        .get_addresses_v4()
                        .into_iter()
                        .filter(|ip| usable_lan(*ip))
                        .take(8)
                        .map(|ip| SocketAddr::new(ip.into(), port))
                        .collect();
                    if addresses.is_empty() {
                        continue;
                    }
                    nearby.insert(
                        info.get_fullname().to_string(),
                        Device {
                            id: remote,
                            name: name.to_string(),
                            addresses,
                            network: Network::Lan,
                            expires: None,
                        },
                    );
                }
                ServiceEvent::ServiceRemoved(_, fullname) => {
                    nearby.0.lock().unwrap().remove(&fullname);
                }
                _ => {}
            }
        }
    });
    Ok((daemon, fullname, task))
}

fn tail_ip(ip: Ipv4Addr) -> bool {
    ip.octets()[0] == 100 && (64..=127).contains(&ip.octets()[1])
}

fn usable_lan(ip: Ipv4Addr) -> bool {
    !tail_ip(ip)
        && !ip.is_unspecified()
        && !ip.is_loopback()
        && !ip.is_multicast()
        && !ip.is_broadcast()
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "PascalCase")]
struct TailNode {
    #[serde(default, rename = "TailscaleIPs")]
    ips: Vec<IpAddr>,
    #[serde(default)]
    online: bool,
}

impl TailNode {
    fn ipv4(&self) -> Option<Ipv4Addr> {
        self.ips.iter().find_map(|ip| match ip {
            IpAddr::V4(ip) if tail_ip(*ip) => Some(*ip),
            _ => None,
        })
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct TailStatus {
    backend_state: String,
    #[serde(rename = "Self", default)]
    local: TailNode,
    #[serde(default)]
    peer: Option<HashMap<String, TailNode>>,
}

fn tail_cli() -> PathBuf {
    let mut paths = Vec::new();
    if cfg!(windows) {
        if let Some(root) = std::env::var_os("ProgramFiles") {
            paths.push(PathBuf::from(root).join("Tailscale/tailscale.exe"));
        }
    } else if cfg!(target_os = "macos") {
        paths.extend([
            PathBuf::from("/Applications/Tailscale.app/Contents/MacOS/Tailscale"),
            PathBuf::from("/opt/homebrew/bin/tailscale"),
            PathBuf::from("/usr/local/bin/tailscale"),
        ]);
    }
    paths
        .into_iter()
        .find(|p| p.is_file())
        .unwrap_or_else(|| PathBuf::from("tailscale"))
}

async fn tail_status(cli: &Path) -> Option<(Ipv4Addr, HashSet<Ipv4Addr>)> {
    let mut command = tokio::process::Command::new(cli);
    command
        .args(["status", "--json"])
        .env("TAILSCALE_BE_CLI", "1")
        .kill_on_drop(true);
    #[cfg(windows)]
    command.creation_flags(0x08000000);
    let response = time::timeout(Duration::from_secs(3), command.output())
        .await
        .ok()?
        .ok()?;
    if !response.status.success() || response.stdout.len() > 4 * 1024 * 1024 {
        return None;
    }
    let status: TailStatus = serde_json::from_slice(&response.stdout).ok()?;
    if status.backend_state != "Running" {
        return None;
    }
    let local = status.local.ipv4()?;
    let peers = status
        .peer
        .unwrap_or_default()
        .into_values()
        .filter(|p| p.online)
        .filter_map(|p| p.ipv4())
        .filter(|ip| *ip != local)
        .take(MAX_DEVICES)
        .collect();
    Some((local, peers))
}

#[derive(Serialize, Deserialize)]
struct TailReply {
    id: EndpointId,
    name: String,
    port: u16,
}

async fn run_tailscale(id: EndpointId, name: String, port: u16, nearby: Nearby) {
    let cli = tail_cli();
    let reply =
        serde_json::to_vec(&TailReply { id, name, port }).expect("serializable discovery reply");
    let mut interval = time::interval(Duration::from_secs(10));
    let mut local = None;
    let mut socket: Option<UdpSocket> = None;
    let mut peers = HashSet::new();
    let mut packet = [0; 512];
    loop {
        let received = tokio::select! {
            _ = interval.tick() => {
                let status = tail_status(&cli).await;
                let address = status.as_ref().map(|(addr, _)| *addr);
                peers = status.map(|(_, peers)| peers).unwrap_or_default();
                nearby.0.lock().unwrap().retain(|_, device| device.network != Network::Tailscale ||
                    device.addresses.iter().any(|addr| matches!(addr.ip(), IpAddr::V4(ip) if peers.contains(&ip))));
                if local != address || socket.is_none() {
                    socket = match address {
                        Some(addr) => UdpSocket::bind((addr, TAIL_PORT)).await.ok(),
                        None => None,
                    };
                    local = address;
                }
                if let Some(socket) = &socket {
                    for addr in &peers { let _ = socket.send_to(QUERY, (*addr, TAIL_PORT)).await; }
                }
                continue;
            }
            received = async {
                match &socket {
                    Some(socket) => socket.recv_from(&mut packet).await,
                    None => std::future::pending().await,
                }
            } => received,
        };
        let (n, source) = match received {
            Ok((n, SocketAddr::V4(source))) => (n, source),
            // A tailnet peer without myDrive can return ICMP port unreachable.
            // Windows delivers that to recv_from on the shared socket.
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::ConnectionRefused
                ) =>
            {
                continue
            }
            Err(_) => {
                socket = None;
                continue;
            }
            Ok(_) => continue,
        };
        if source.port() != TAIL_PORT || !peers.contains(source.ip()) {
            continue;
        }
        if &packet[..n] == QUERY {
            if let Some(socket) = &socket {
                let _ = socket.send_to(&reply, source).await;
            }
            continue;
        }
        let Ok(hit) = serde_json::from_slice::<TailReply>(&packet[..n]) else {
            continue;
        };
        if hit.id == id || hit.port == 0 || !usernames::valid_device_name(&hit.name) {
            continue;
        }
        nearby.insert(
            source.to_string(),
            Device {
                id: hit.id,
                name: hit.name,
                addresses: vec![SocketAddr::new((*source.ip()).into(), hit.port)],
                network: Network::Tailscale,
                expires: Some(Instant::now() + Duration::from_secs(30)),
            },
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_nearby_row_per_id_and_no_row_after_pairing() {
        let nearby = Nearby::default();
        let id = SecretKey::from_bytes(&[64; 32]).public();
        let lan = "192.168.0.2:1234".parse().unwrap();
        let tailnet = "100.100.1.2:1234".parse().unwrap();
        let device = Device {
            id,
            name: "Laptop".into(),
            addresses: vec![lan],
            network: Network::Lan,
            expires: None,
        };
        nearby.insert("lan".into(), device.clone());
        nearby.insert(
            "tail".into(),
            Device {
                addresses: vec![tailnet],
                network: Network::Tailscale,
                expires: Some(Instant::now() + Duration::from_secs(10)),
                ..device
            },
        );
        let mut paired = BTreeMap::new();
        let found = nearby.devices(&paired);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0]["network"], "LAN");
        paired.insert(peer(id), "Laptop".into());
        assert!(nearby.devices(&paired).is_empty());
        assert_eq!(nearby.address(id).ip_addrs().count(), 2);
    }
}
