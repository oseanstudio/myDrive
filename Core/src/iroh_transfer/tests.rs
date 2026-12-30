use super::*;

#[tokio::test]
async fn damaged_history_does_not_block_unrelated_jobs_or_reset_identity() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let root = tmp.path().join("profile");
    let out = tmp.path().join("out");
    let (node, lock) = Node::open(root.clone(), out.clone()).await?;
    let other = SecretKey::from_bytes(&[8; 32]).public();
    let src = tmp.path().join("file");
    fs::write(&src, "original")?;
    node.command(json!({"action":"pair","id":other.to_string(),"name":"Test"}))
        .await?;
    node.command(json!({"action":"send","peer":peer(other),"paths":[src]}))
        .await?;
    let identity = node.me.clone();
    node.close().await;
    drop((node, lock));
    let bad = root.join("a".repeat(32));
    fs::create_dir(&bad)?;
    fs::write(bad.join("record"), b"{")?;
    fs::write(bad.join("0"), b"do not remove")?;
    let (node, lock) = Node::open(root.clone(), out.clone()).await?;
    assert_eq!(identity, node.me);
    let snapshot = node.command(json!({"action":"poll"})).await?;
    assert_eq!(snapshot["transfers"].as_array().unwrap().len(), 1);
    assert_eq!(snapshot["recovery_count"], 1);
    assert_eq!(fs::read(bad.join("0"))?, b"do not remove");
    assert_eq!(fs::read(bad.join("record"))?, b"{");
    node.close().await;
    drop((node, lock));
    fs::write(root.join("peers"), b"{")?;
    assert!(Node::open(root, out).await.is_err());
    Ok(())
}

fn entry(name: &str, dir: bool) -> Entry {
    Entry {
        name: name.into(),
        dir,
        size: 0,
        hash: [0; 32],
    }
}

#[test]
fn unsafe_or_ambiguous_manifests_fail_before_writing() {
    let mut m = Manifest {
        id: "0".repeat(32),
        from: "".into(),
        to: "".into(),
        entries: vec![],
    };
    for bad in [
        "",
        "/tmp",
        "../secret",
        "a\\b",
        "C:foo",
        "file:stream",
        "a//b",
        "a/../b",
        "prn.txt",
        "aux",
        "NUL .txt",
        "x.",
        ".stfolder",
        "a/b",
    ] {
        m.entries = vec![entry(bad, false)];
        assert!(storage::validate(&m).is_err(), "{bad}");
    }
    m.entries = vec![
        entry("root", true),
        entry("root/x", false),
        entry("root/X", false),
    ];
    assert!(storage::validate(&m).is_err());
    m.entries.pop();
    storage::validate(&m).unwrap();
    m.id = "../bad".into();
    assert!(storage::validate(&m).is_err());
}

#[test]
fn staged_files_are_immutable_and_downloads_do_not_overwrite() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let root = tmp.path().join("profile");
    fs::create_dir(&root)?;
    let source = tmp.path().join("input");
    fs::create_dir(&source)?;
    let out = tmp.path().join("out");
    fs::create_dir(&out)?;
    fs::write(source.join("x.txt"), b"original")?;
    fs::write(source.join(".DS_Store"), b"junk")?;
    fs::create_dir(source.join("empty"))?;
    let key = SecretKey::from_bytes(&[1; 32]);
    let job = storage::stage(
        &root,
        vec![source.clone()],
        peer(key.public()),
        peer(SecretKey::from_bytes(&[2; 32]).public()),
        &key,
    )?;
    let mut m = (*job.offer.manifest).clone();
    let from = endpoint(&m.from)?;
    from.verify(&serde_json::to_vec(&m)?, &job.offer.signature)
        .unwrap();
    assert_eq!(m.entries.len(), 3);
    fs::write(source.join("x.txt"), b"changed")?;
    fs::write(out.join("input"), b"existing")?;
    storage::publish(&root.join(&m.id), &out, &m)?;
    assert_eq!(fs::read(out.join("input"))?, b"existing");
    assert_eq!(fs::read(out.join("input (1)/x.txt"))?, b"original");
    assert!(out.join("input (1)/empty").is_dir());
    m.to = m.from.clone();
    assert!(from
        .verify(&serde_json::to_vec(&m)?, &job.offer.signature)
        .is_err());
    assert!(storage::stage(&root, vec![root.clone()], "".into(), "".into(), &key).is_err());
    Ok(())
}

#[tokio::test]
async fn send_schedules_only_the_new_transfer_without_waiting_for_a_sweep() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let (node, _lock) = Node::open(tmp.path().join("profile"), tmp.path().join("out")).await?;
    let other = SecretKey::from_bytes(&[7; 32]).public();
    node.command(json!({"action":"pair","id":other.to_string(),"name":"Fixture"}))
        .await?;
    let src = tmp.path().join("test.txt");
    fs::write(&src, b"test")?;
    let send = json!({"action":"send","peer":peer(other),"paths":[src]});
    node.command(send.clone()).await?;
    // Simulate the end of a sweep on this single-thread runtime. No timer,
    // discovery or network response is needed to observe the dispatch claim.
    node.state.lock().await.dispatcher_started = true;
    let result = node.command(send).await?;
    let id = result["transfer_id"].as_str().unwrap().replace('-', "");
    let state = node.state.try_lock().unwrap();
    assert_eq!(state.active, HashSet::from([id]));
    Ok(())
}

#[tokio::test]
async fn pairing_privileges_and_identity_survive_restart() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let root = tmp.path().join("profile");
    let downloads = tmp.path().join("downloads");
    let (node, lock) = Node::open(root.clone(), downloads.clone()).await?;
    let me = node.me.clone();
    assert!(Node::open(root.clone(), downloads.clone()).await.is_err());
    let sender = SecretKey::from_bytes(&[3; 32]).public();
    let relay = SecretKey::from_bytes(&[4; 32]).public();
    let src = tmp.path().join("hello.txt");
    fs::write(&src, b"hello")?;
    let send = json!({"action":"send","peer":peer(sender),"paths":[src]});
    assert!(node.command(send.clone()).await.is_err());
    let mut m = Manifest {
        id: "1".repeat(32),
        from: peer(sender),
        to: me.clone(),
        entries: vec![entry("x", false)],
    };
    for key in [sender, relay] {
        let saved = node
            .command(json!({"action":"pair","id":key.to_string(),"name":"Test"}))
            .await?;
        assert_eq!(saved["device"]["peer"], peer(key));
        assert_eq!(saved["device"]["name"], "Test");
        assert_eq!(saved["device"]["online"], false);
    }
    let allowed =
        |s: &Settings, m: &Manifest, remote: EndpointId| node.incoming_allowed(s, m, &peer(remote));
    let cfg = node.state.lock().await.settings.clone();
    assert!(allowed(&cfg, &m, sender));
    assert!(!allowed(&cfg, &m, relay));
    node.command(json!({"action":"relay","id":relay.to_string(),"enabled":true}))
        .await?;
    let cfg = node.state.lock().await.settings.clone();
    assert!(allowed(&cfg, &m, relay));
    m.to = peer(relay);
    assert!(!allowed(&cfg, &m, sender));
    node.command(json!({"action":"host","enabled":true}))
        .await?;
    assert!(allowed(&node.state.lock().await.settings, &m, sender));
    node.command(send).await?;
    node.ep.close().await;
    drop(lock);
    let (node, _lock) = Node::open(root, downloads).await?;
    assert_eq!(node.me, me);
    assert_eq!(
        node.command(json!({"action":"activity"})).await?["entries"][0]["status"],
        "Pending"
    );
    node.command(json!({"action":"forget","id":sender.to_string()}))
        .await?;
    assert_eq!(
        node.command(json!({"action":"poll"})).await?["transfers"][0]["status"],
        "Cancelled"
    );
    node.ep.close().await;
    Ok(())
}
