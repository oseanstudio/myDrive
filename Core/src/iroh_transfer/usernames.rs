use super::*;
use reqwest::{Client, StatusCode, Url};

const PRODUCTION: &str = "https://mydrive-usernames.oseanstudiowork.workers.dev";
const SIGNATURE_DOMAIN: &str = "mydrive username v1\n";

#[derive(Deserialize, Serialize)]
struct Device {
    id: String,
    name: String,
}

#[derive(Deserialize)]
struct Profile {
    revision: u64,
    devices: Vec<Device>,
}

#[derive(Serialize)]
struct Change<'a> {
    handle: &'a str,
    audience: String,
    actor: String,
    revision: u64,
    action: &'a str,
    name: &'a str,
    target: &'a str,
}

fn normalize(raw: &str) -> Result<String> {
    let handle = raw
        .trim()
        .strip_prefix('@')
        .unwrap_or(raw.trim())
        .to_ascii_lowercase();
    let mut bytes = handle.bytes();
    ensure!(
        (3..=24).contains(&handle.len())
            && bytes.next().is_some_and(|b| b.is_ascii_lowercase())
            && bytes.all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_'),
        "Use 3–24 letters, digits or underscores, starting with a letter"
    );
    Ok(handle)
}

async fn read_profile(mut reply: reqwest::Response) -> Result<Profile> {
    let status = reply.status();
    let mut bytes = Vec::new();
    while let Some(chunk) = reply
        .chunk()
        .await
        .context("Username directory did not finish responding")?
    {
        ensure!(
            bytes.len() + chunk.len() <= 8192,
            "Invalid directory response"
        );
        bytes.extend_from_slice(&chunk);
    }
    if status != StatusCode::OK {
        let reply: Value = serde_json::from_slice(&bytes).unwrap_or_default();
        let message = reply["error"]
            .as_str()
            .unwrap_or("Username directory unavailable");
        return Err(anyhow!("{message}"));
    }
    let result: Profile = serde_json::from_slice(&bytes).context("Invalid directory response")?;
    ensure!(result.devices.len() <= 16, "Invalid directory response");
    for device in &result.devices {
        ensure!(device.id.len() == 64 && device.id.parse::<EndpointId>().is_ok());
        ensure!(
            valid_device_name(&device.name),
            "Invalid directory response"
        );
    }
    Ok(result)
}

pub(super) fn valid_device_name(name: &str) -> bool {
    !name.trim().is_empty() && name.len() <= 100 && !name.chars().any(char::is_control)
}

impl Settings {
    fn check_username_change(
        &self,
        op: &str,
        handle: &str,
        name: &str,
        target: &str,
    ) -> Result<()> {
        match op {
            "publish" => {
                ensure!(valid_device_name(name), "Enter a device name");
                if let Some(current) = &self.username {
                    ensure!(
                        current == handle,
                        "Hide this device from @{current} before publishing under another username"
                    );
                }
            }
            "allow" | "revoke" => {
                let id: EndpointId = target
                    .parse()
                    .map_err(|_| anyhow!("Choose a paired device"))?;
                ensure!(
                    op == "revoke" || self.peers.contains_key(&peer(id)),
                    "Pair this device first"
                );
            }
            "hide" => {}
            _ => return Err(anyhow!("Invalid username action")),
        }
        Ok(())
    }
}

impl Node {
    pub(super) async fn usernames(&self, action: &str, q: Value) -> Result<Value> {
        // Release clients share one namespace. Debug builds can target an isolated test directory.
        let origin = if cfg!(debug_assertions) {
            std::env::var("MYDRIVE_USERNAME_DIRECTORY").unwrap_or_else(|_| PRODUCTION.to_owned())
        } else {
            PRODUCTION.to_owned()
        };
        self.username_request(&origin, action, q).await
    }

    async fn username_request(&self, origin: &str, action: &str, q: Value) -> Result<Value> {
        let field = |name: &str| q[name].as_str().unwrap_or("");
        let handle = normalize(field("handle"))?;
        let op = action
            .strip_prefix("username.")
            .context("Invalid username action")?;
        let name = field("name").trim();
        let target = field("id");
        let validate = |s: &Settings| s.check_username_change(op, &handle, name, target);
        if op != "lookup" {
            validate(&self.state.lock().await.settings)?;
        }
        let url = Url::parse(&format!("{origin}/v1/{handle}"))?;
        let client = Client::builder()
            .user_agent(concat!("myDrive/", env!("CARGO_PKG_VERSION")))
            .timeout(Duration::from_secs(8))
            .redirect(reqwest::redirect::Policy::none())
            .build()?;
        let read = || async {
            let response = client
                .get(url.clone())
                .send()
                .await
                .context("Could not reach the username directory")?;
            read_profile(response).await
        };
        let mut profile = read().await?;
        if op == "lookup" {
            let own_id = self.ep.id().to_string();
            let published_here = profile.devices.iter().any(|device| device.id == own_id);
            let mut devices = Vec::new();
            for device in profile.devices.into_iter().filter(|d| d.id != own_id) {
                let id: EndpointId = device
                    .id
                    .parse()
                    .map_err(|_| anyhow!("Invalid device ID"))?;
                devices.push(json!({
                    "id": device.id,
                    "iroh_id": device.id,
                    "name": device.name,
                    "online": false,
                    "peer": peer(id)
                }));
            }
            return Ok(
                json!({"ok":true, "handle":handle, "devices":devices, "published_here":published_here}),
            );
        }
        let actor = self.ep.id().to_string();
        let mut attempt = 0;
        let updated = loop {
            // Pairings or the active username may have changed during the directory read.
            validate(&self.state.lock().await.settings)?;
            let message = serde_json::to_string(&Change {
                handle: &handle,
                audience: url.origin().ascii_serialization(),
                actor: actor.clone(),
                revision: profile.revision,
                action: op,
                name,
                target,
            })?;
            let signature = self
                .key
                .sign(format!("{SIGNATURE_DOMAIN}{message}").as_bytes());
            let response = client
                .post(url.clone())
                .json(&json!({"message":message,"signature":hex::encode(signature.to_bytes())}))
                .send()
                .await
                .context("Could not reach the username directory")?;
            if response.status() == StatusCode::CONFLICT && attempt == 0 {
                attempt += 1;
                profile = read().await?;
                continue;
            }
            break read_profile(response).await?;
        };
        if op == "publish" {
            ensure!(
                updated
                    .devices
                    .iter()
                    .any(|device| device.id == actor && device.name == name),
                "The directory did not confirm publication"
            );
        }
        if matches!(op, "publish" | "hide") {
            let mut s = self.state.lock().await;
            let mut settings = s.settings.clone();
            if op == "publish" {
                settings.username = Some(handle.clone());
                settings.username_name = Some(name.to_owned());
            } else if settings.username.as_deref() == Some(&handle) {
                settings.username = None;
                settings.username_name = None;
            }
            save(&self.root.join("peers"), &settings)?;
            s.settings = settings;
        }
        Ok(json!({"ok":true,"handle":handle,"name":name}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn invalid_changes_fail_before_contacting_the_directory() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let (node, _lock) = Node::open(tmp.path().join("profile"), tmp.path().join("out")).await?;
        let target = SecretKey::from_bytes(&[7; 32]).public().to_string();
        // An invalid origin makes any attempt to prepare a request fail distinctly.
        for (action, expected) in [
            ("username.publish", "Enter a device name"),
            ("username.allow", "Pair this device first"),
        ] {
            let args = json!({"handle":"alice","name":"  ","id":target});
            let err = node.username_request("", action, args).await.unwrap_err();
            assert_eq!(err.to_string(), expected);
        }
        node.close().await;
        Ok(())
    }

    #[test]
    fn recheck_pairing_before_allow_but_keep_revocation_available() {
        let mut settings = Settings::default();
        let id = SecretKey::from_bytes(&[7; 32]).public();
        let target = id.to_string();
        settings.peers.insert(peer(id), "Laptop".into());
        let check = |s: &Settings, op| s.check_username_change(op, "alice", "", &target);
        assert!(check(&settings, "allow").is_ok());
        settings.peers.clear();
        assert!(check(&settings, "allow").is_err());
        assert!(check(&settings, "revoke").is_ok());
        assert!(check(&settings, "publish").is_err());
        settings.username = Some("existing".into());
        assert!(settings
            .check_username_change("publish", "alice", "Mac", "")
            .is_err());
    }

    #[test]
    fn exact_handle_normalization() {
        assert_eq!(normalize(" @Osean_1 ").unwrap(), "osean_1");
        for invalid in [
            "@xy",
            "11abc",
            "a/b",
            "a.b",
            "@@pat",
            "a b",
            "аbc",
            "abc?other",
        ] {
            assert!(normalize(invalid).is_err(), "{invalid}");
        }
    }
}
