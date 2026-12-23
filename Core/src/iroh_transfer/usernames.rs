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

fn valid_device_name(name: &str) -> bool {
    !name.trim().is_empty() && name.len() <= 100 && !name.chars().any(char::is_control)
}

impl Node {
    pub(super) async fn usernames(&self, action: &str, q: Value) -> Result<Value> {
        let field = |name: &str| q[name].as_str().unwrap_or("");
        // Release clients share one namespace. Debug builds can target an isolated test directory.
        let origin = if cfg!(debug_assertions) {
            std::env::var("MYDRIVE_USERNAME_DIRECTORY").unwrap_or_else(|_| PRODUCTION.to_owned())
        } else {
            PRODUCTION.to_owned()
        };
        let handle = normalize(field("handle"))?;
        let url = Url::parse(&format!("{origin}/v1/{handle}"))?;
        let client = Client::builder()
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
        let profile = read().await?;
        if action == "username.lookup" {
            let own_id = self.ep.id().to_string();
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
            return Ok(json!({"ok":true, "handle":handle, "devices":devices}));
        }
        let op = action
            .strip_prefix("username.")
            .context("Invalid username action")?;
        let name = field("name").trim();
        let target = field("id");
        {
            let s = self.state.lock().await;
            if op == "publish" {
                ensure!(valid_device_name(name), "Enter a device name");
                if let Some(current) = &s.settings.username {
                    ensure!(
                        current == &handle,
                        "Hide this device from @{current} before publishing under another username"
                    );
                }
            } else if matches!(op, "allow" | "revoke") {
                let id: EndpointId = target
                    .parse()
                    .map_err(|_| anyhow!("Choose a paired device"))?;
                ensure!(
                    op == "revoke" || s.settings.peers.contains_key(&peer(id)),
                    "Pair this device first"
                );
            }
        }
        let message = serde_json::to_string(&Change {
            handle: &handle,
            audience: url.origin().ascii_serialization(),
            actor: self.ep.id().to_string(),
            revision: profile.revision,
            action: op,
            name,
            target,
        })?;
        let signature = self
            .key
            .sign(format!("{SIGNATURE_DOMAIN}{message}").as_bytes());
        let response = client
            .post(url)
            .json(&json!({"message":message,"signature":hex::encode(signature.to_bytes())}))
            .send()
            .await
            .context("Could not reach the username directory")?;
        read_profile(response).await?;
        if matches!(op, "publish" | "hide") {
            let mut s = self.state.lock().await;
            let mut settings = s.settings.clone();
            if op == "publish" {
                settings.username = Some(handle.clone());
            } else if settings.username.as_deref() == Some(&handle) {
                settings.username = None;
            }
            save(&self.root.join("peers"), &settings)?;
            s.settings = settings;
        }
        Ok(json!({"ok":true,"handle":handle}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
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
