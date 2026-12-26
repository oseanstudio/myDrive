//! In-process version of the desktop JSON protocol. Only local UI code
//! can submit requests. One runtime and one endpoint live for the session.
#[path = "../../../Core/src/iroh_transfer/mod.rs"]
#[allow(dead_code)]
mod iroh_transfer;
#[path = "../../../Core/src/json_file.rs"]
mod json_file;

use anyhow::{ensure, Result};
use iroh_transfer::Node;
use serde_json::{json, Value};
use std::{fs::File, path::PathBuf, sync::Mutex};
use tokio::runtime::Runtime;

struct Session {
    runtime: Runtime,
    node: Node,
    _lock: File,
}
static SESSION: Mutex<Option<Session>> = Mutex::new(None);

fn request(input: &str) -> Result<Value> {
    let command: Value = serde_json::from_str(input)?;
    let mut state = SESSION
        .lock()
        .map_err(|_| anyhow::anyhow!("Restart myDrive"))?;
    if command["action"] == "stop" {
        if let Some(session) = state.take() {
            session.runtime.block_on(session.node.close());
        }
        return Ok(json!({"ok":true}));
    }
    if state.is_none() {
        ensure!(command["action"] == "poll", "Open Iroh first");
        let profile = PathBuf::from(command["profile"].as_str().unwrap_or_default());
        let downloads = PathBuf::from(command["downloads"].as_str().unwrap_or_default());
        ensure!(!downloads.starts_with(&profile));
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()?;
        let (node, lock) = runtime.block_on(Node::open(profile, downloads))?;
        let _entered = runtime.enter();
        node.start();
        drop(_entered);
        *state = Some(Session {
            runtime,
            node,
            _lock: lock,
        });
    }
    let session = state.as_ref().unwrap();
    session.runtime.block_on(session.node.command(command))
}

fn reply(input: &str) -> String {
    std::panic::catch_unwind(|| request(input))
        .unwrap_or_else(|_| Err(anyhow::anyhow!("Restart Iroh")))
        .unwrap_or_else(|e| json!({"ok":false,"error":e.to_string()}))
        .to_string()
}

#[cfg(target_os = "ios")]
mod apple {
    use std::ffi::{c_char, CStr, CString};
    // The Swift bridge passes a borrowed, NUL-terminated UTF-8 string and
    // returns the resulting allocation to mydrive_iroh_free exactly once.
    #[no_mangle]
    pub unsafe extern "C" fn mydrive_iroh_request(input: *const c_char) -> *mut c_char {
        if input.is_null() {
            return std::ptr::null_mut();
        }
        let request = CStr::from_ptr(input).to_string_lossy();
        CString::new(super::reply(&request)).unwrap().into_raw()
    }
    #[no_mangle]
    pub unsafe extern "C" fn mydrive_iroh_free(output: *mut c_char) {
        if !output.is_null() {
            drop(CString::from_raw(output))
        }
    }
}

#[cfg(target_os = "android")]
#[no_mangle]
pub extern "system" fn Java_net_oseanstudio_mydrive_IrohNative_request(
    mut env: jni::JNIEnv,
    _object: jni::objects::JObject,
    input: jni::objects::JString,
) -> jni::sys::jstring {
    let Ok(text) = env.get_string(&input) else {
        return std::ptr::null_mut();
    };
    let response = reply(&String::from(text));
    env.new_string(response)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[cfg(test)]
mod bridge_tests {
    use super::*;
    #[test]
    fn mobile_session_reopens_without_replacing_identity() {
        let tmp = tempfile::tempdir().unwrap();
        let poll = json!({
            "action":"poll",
            "profile":tmp.path().join("profile"),
            "downloads":tmp.path().join("downloads")
        })
        .to_string();
        let call = |q: &str| -> Value { serde_json::from_str(&reply(q)).unwrap() };
        let first = call(&poll);
        assert_eq!(first["ok"], true);
        let id = &first["status"]["iroh_id"];
        assert_eq!(id.as_str().unwrap().len(), 64);
        assert_eq!(call(r#"{"action":"stop"}"#)["ok"], true);
        assert_eq!(call(&poll)["status"]["iroh_id"], *id);
        assert_eq!(call(r#"{"action":"stop"}"#)["ok"], true);
    }
}
