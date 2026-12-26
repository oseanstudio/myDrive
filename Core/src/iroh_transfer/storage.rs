use super::*;
use sha2::{Digest, Sha256};
use std::{
    fs::File,
    io::{Read, Write},
    path::Component,
};
pub(super) const MAX_ITEMS: usize = 50000;
pub(super) const MAX_HEADER: usize = 16 * 1024 * 1024;

pub(super) fn save(path: &Path, value: &impl Serialize) -> Result<()> {
    let mut out = tempfile::NamedTempFile::new_in(path.parent().unwrap())?;
    crate::json_file::write(&mut out, value)?;
    out.as_file().sync_all()?;
    out.persist(path)?;
    Ok(())
}
fn valid_name(name: &str) -> bool {
    let stem = name
        .split('.')
        .next()
        .unwrap_or("")
        .trim_end()
        .to_ascii_uppercase();
    !name.is_empty()
        && name.len() <= 255
        && !name.ends_with([' ', '.'])
        && !name
            .chars()
            .any(|c| c.is_control() || r#"<>:"/\|?*"#.contains(c))
        && !matches!(
            stem.as_str(),
            "CON" | "NUL" | "PRN" | "AUX" | "CONIN$" | "CONOUT$" | ".STFOLDER"
        )
        && !((stem.starts_with("COM") || stem.starts_with("LPT"))
            && stem.chars().count() == 4
            && stem.chars().last().unwrap().is_numeric())
        && !matches!(
            name.to_ascii_lowercase().as_str(),
            ".stfolder" | ".stignore" | ".stversions" | "desktop.ini" | "autorun.inf"
        )
}
fn validate_path(name: &str) -> Result<()> {
    ensure!(
        name.len() <= 4096
            && name.split('/').count() <= 64
            && name.split('/').all(valid_name)
            && Path::new(name)
                .components()
                .all(|c| matches!(c, Component::Normal(_))),
        "Unsupported file name"
    );
    Ok(())
}
pub(super) fn validate(m: &Manifest) -> Result<()> {
    ensure!(
        m.id.len() == 32
            && m.id
                .bytes()
                .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
    );
    ensure!(!m.entries.is_empty() && m.entries.len() <= MAX_ITEMS);
    let mut paths = HashMap::new();
    let mut size = 0u64;
    for e in &m.entries {
        validate_path(&e.name)?;
        if let Some((parent, _)) = e.name.rsplit_once('/') {
            ensure!(paths.get(&parent.to_lowercase()) == Some(&true));
        }
        ensure!(
            paths.insert(e.name.to_lowercase(), e.dir).is_none(),
            "Duplicate file names"
        );
        ensure!(!e.dir || e.size == 0);
        size = size.checked_add(e.size).context("Batch is too large")?;
    }
    ensure!(size <= i64::MAX as u64);
    Ok(())
}

pub(super) fn stage(
    root: &Path,
    paths: Vec<PathBuf>,
    from: String,
    to: String,
    sk: &SecretKey,
) -> Result<Job> {
    fn add(src: &Path, name: String, tmp: &Path, entries: &mut Vec<Entry>) -> Result<()> {
        validate_path(&name)?;
        ensure!(entries.len() < MAX_ITEMS, "Too many files");
        let md = src.symlink_metadata()?;
        ensure!(
            md.is_file() || md.is_dir(),
            "Links and special files are not supported"
        );
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            ensure!(
                md.file_attributes() & 0x400 == 0,
                "Reparse points are not supported"
            );
        }
        let mut hash = Sha256::new();
        let size = if md.is_file() {
            let mut input = File::open(src)?;
            let mut out = File::create_new(tmp.join(entries.len().to_string()))?;
            let mut buf = vec![0u8; 256 * 1024];
            loop {
                let n = input.read(&mut buf)?;
                if n == 0 {
                    break;
                }
                hash.update(&buf[..n]);
                out.write_all(&buf[..n])?;
            }
            out.sync_all()?;
            ensure!(
                out.metadata()?.len() == md.len()
                    && md.modified()? == src.metadata()?.modified()?,
                "File changed while copying"
            );
            md.len()
        } else {
            0
        };
        entries.push(Entry {
            name: name.clone(),
            size,
            dir: md.is_dir(),
            hash: hash.finalize().into(),
        });
        if md.is_dir() {
            for item in fs::read_dir(src)? {
                let item = item?;
                let child = item
                    .file_name()
                    .into_string()
                    .map_err(|_| anyhow!("Unsupported file name"))?;
                if child.starts_with("._")
                    || matches!(
                        child.to_lowercase().as_str(),
                        ".ds_store"
                            | "thumbs.db"
                            | "desktop.ini"
                            | ".stfolder"
                            | ".stversions"
                            | ".stignore"
                    )
                {
                    continue;
                }
                add(&item.path(), format!("{name}/{child}"), tmp, entries)?;
            }
        }
        Ok(())
    }
    ensure!((1..=256).contains(&paths.len()), "Choose up to 256 items");
    let mut entries = Vec::new();
    let tmp = tempfile::tempdir_in(root)?;
    for p in paths {
        let absolute = p.canonicalize()?;
        let private = root.canonicalize()?;
        ensure!(
            p.is_absolute() && !absolute.starts_with(&private) && !private.starts_with(&absolute),
            "Cannot send private app storage"
        );
        let name = p
            .file_name()
            .and_then(|v| v.to_str())
            .context("Missing file name")?;
        add(&p, name.to_owned(), tmp.path(), &mut entries)?;
    }
    let mut random = [0; 16];
    getrandom::fill(&mut random).map_err(|_| anyhow!("No entropy"))?;
    let id = hex::encode(random);
    let manifest = Manifest {
        from,
        to,
        id: id.clone(),
        entries,
    };
    validate(&manifest)?;
    let offer = Offer {
        signature: sk.sign(&serde_json::to_vec(&manifest)?),
        manifest: Arc::new(manifest),
    };
    ensure!(
        serde_json::to_vec(&offer)?.len() < MAX_HEADER,
        "File list too large"
    );
    let job = Job::new(offer, Role::Send, "Pending");
    save(&tmp.path().join("record"), &job)?;
    fs::rename(tmp.path(), root.join(&id))?;
    Ok(job)
}
pub(super) fn digest(path: &Path) -> Result<[u8; 32]> {
    let mut hash = Sha256::new();
    std::io::copy(&mut File::open(path)?, &mut hash)?;
    Ok(hash.finalize().into())
}

// Never overwrite a user's existing download. Reserve each top-level name
// with an exclusive create before publishing its already verified contents.
pub(super) fn publish(dir: &Path, downloads: &Path, m: &Manifest) -> Result<Vec<Value>> {
    let tmp = tempfile::tempdir_in(downloads)?;
    for (i, e) in m.entries.iter().enumerate() {
        let path = tmp.path().join(&e.name);
        if e.dir {
            fs::create_dir(path)?;
        } else {
            let mut file = File::create_new(&path)?;
            std::io::copy(&mut File::open(dir.join(i.to_string()))?, &mut file)?;
            file.sync_all()?;
        }
    }
    let mut items = Vec::new();
    for e in m.entries.iter().filter(|e| !e.name.contains('/')) {
        let src = tmp.path().join(&e.name);
        let mut dest = downloads.join(&e.name);
        for n in 1..=10000 {
            let publish = if e.dir {
                fs::create_dir(&dest)
            } else {
                fs::hard_link(&src, &dest)
            };
            match publish {
                Ok(()) => break,
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists && n < 10000 => {
                    let stem = src.file_stem().unwrap().to_string_lossy();
                    let suffix = src
                        .extension()
                        .map(|x| format!(".{}", x.to_string_lossy()))
                        .unwrap_or_default();
                    dest = downloads.join(format!("{stem} ({n}){suffix}"));
                }
                Err(e) => return Err(e.into()),
            }
        }
        if e.dir {
            for child in fs::read_dir(&src)? {
                let child = child?;
                fs::rename(child.path(), dest.join(child.file_name()))?;
            }
        }
        items.push(json!({"name":e.name,"path":dest,"is_directory":e.dir,"size":e.size}));
    }
    Ok(items)
}
