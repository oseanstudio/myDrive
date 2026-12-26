"""Watch a main push. Build on an authorized SSH Mac only if hosted capacity is unavailable."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import time

REPO = "oseanstudio/myDrive"
MAC = "myDrive-macOS-AppleSilicon.dmg"
PACKAGES = [MAC, "myDrive-Windows-x64-Setup.exe", "myDrive-Linux-x86_64.AppImage"]


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def run(*args):
    return subprocess.check_output(args, text=True, encoding="utf8", timeout=240).strip()


def gh(*args):
    return run("gh", *args)


def api(path):
    return json.loads(gh("api", f"repos/{REPO}/{path}"))


def build_mac(opts, sha, version, dest):
    params = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=12"]
    if opts.key:
        params += ["-i", opts.key]
    ssh = ["ssh", *params, opts.mac]
    scratch = run(*ssh, 'mktemp -d /private/tmp/myDrive-CI.XXXXXXXX')
    require(re.fullmatch(r"/private/tmp/myDrive-CI\.[a-zA-Z0-9]{8}", scratch),
            "Unexpected build directory")
    try:
        source = f"{scratch}/src"
        command = (f"git clone --quiet --depth=1 --branch main https://github.com/{REPO}.git {source}"
                   f" && cd {source} && test $(git rev-parse HEAD) = {sha}"
                   f" && bash Mac/build-fallback.sh {version} {sha}")
        subprocess.run([*ssh, command], check=True, timeout=2400)
        for name in (MAC, MAC + ".sha256"):
            run("scp", "-q", *params, f"{opts.mac}:{source}/{name}", str(dest / name))
    finally:
        run(*ssh, f"rm -rf -- {shlex.quote(scratch)}")


def files_at(dest):
    files = {}
    for name in PACKAGES:
        for part in (name, name + ".sha256"):
            path = dest / part
            require(path.is_file() and not path.is_symlink() and path.stat().st_size, f"Missing {part}")
            files[part] = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()
        checksum = (dest / (name + ".sha256")).read_text().strip().split()
        require(checksum == [files[name][7:], name], f"Checksum failed for {name}")
    return files


def verify(release, sha, files):
    require(release["target_commitish"] == sha, "Release target differs")
    require(len(release["assets"]) == len(files) and
            {a["name"]: a["digest"] for a in release["assets"] if a["state"] == "uploaded"} == files,
            "Uploaded files differ from verified packages")


def capacity_only(mac):
    if mac.get("runner_name") or mac.get("steps"):
        return False
    if mac["status"] == "queued":
        return True
    annotations = api(f"check-runs/{mac['id']}/annotations")
    return any("capacity constraints" in a["message"] or "not acquired by Runner" in a["message"]
               for a in annotations)


def release(opts, dest):
    path = f"actions/runs/{opts.run}"
    info = api(path)
    sha = info["head_sha"]
    require(info["path"] == ".github/workflows/desktop-release.yml" and info["event"] == "push"
            and info["head_branch"] == "main" and re.fullmatch("[0-9a-f]{40}", sha)
            and sha == run("git", "rev-parse", "HEAD") == api("commits/main")["sha"], "Unexpected release run")
    version = "0.4." + str(info["run_number"] + 20)
    tag = "v" + version
    deadline = time.monotonic() + 2700
    queued = None
    previous = ""
    while time.monotonic() < deadline:
        jobs = {j["name"]: j for j in api(path + "/jobs")["jobs"]}
        state = ", ".join(f"{k} {v['conclusion'] or v['status']}" for k, v in jobs.items())
        if state != previous:
            print(state, flush=True)
            previous = state
        if jobs.get("release", {}).get("conclusion") == "success":
            return
        for name in ("windows", "linux / build", "version"):
            require(jobs.get(name, {}).get("conclusion") in (None, "success"), f"{name} failed")
        mac = jobs.get("mac / build")
        if mac and capacity_only(mac):
            queued = queued or time.monotonic()
            if time.monotonic() - queued >= opts.wait or mac["status"] == "completed":
                if not (dest / MAC).exists():
                    print(f"Building {tag} on the fallback Mac", flush=True)
                    build_mac(opts, sha, version, dest)
                    continue
                if all(jobs.get(n, {}).get("conclusion") == "success" for n in ("windows", "linux / build", "version")):
                    break
        elif mac and mac["conclusion"] not in (None, "success"):
            raise RuntimeError("Mac job failed for a reason other than runner capacity")
        time.sleep(20)
    else:
        raise TimeoutError("Desktop build did not settle")
    for artifact in ("myDrive-Windows-x64", "myDrive-Linux-x86_64"):
        gh("run", "download", str(opts.run), "-R", REPO, "--dir", str(dest), "--name", artifact)
    files = files_at(dest)
    print(f"All packages verified for {sha}", flush=True)
    if not opts.publish:
        return
    require(api("commits/main")["sha"] == sha, "Main advanced during build")
    latest = api("releases/latest")["tag_name"]
    require(tuple(map(int, latest.lstrip("v").split("."))) < tuple(map(int, version.split("."))),
            "A matching or newer version is already published")
    require(capacity_only(next(j for j in api(path + "/jobs")["jobs"] if j["name"] == "mac / build")),
            "Hosted runner became available, leaving publication to CI")
    notes = (Path(opts.notes).read_text(encoding="utf8") + "\n\n" if opts.notes else "")
    notes += (f"Built from {sha}. Windows and Linux passed GitHub Actions. "
              "The Apple Silicon DMG was built and verified separately because the hosted Mac runner "
              "was unavailable. The Windows installer is unsigned and the DMG is ad-hoc signed.")
    gh("release", "create", tag, "-R", REPO, "--target", sha, "--draft", "--title", f"myDrive {version}",
       "--notes", notes, *(str(dest / name) for name in files))
    draft = next(r for r in api("releases?per_page=100") if r["tag_name"] == tag and r["draft"])
    verify(draft, sha, files)
    require(api("commits/main")["sha"] == sha and api("releases/latest")["tag_name"] == latest,
            "Main or latest changed. Left a draft.")
    gh("release", "edit", tag, "-R", REPO, "--draft=false", "--latest")
    published = api("releases/latest")
    verify(published, sha, files)
    require(published["tag_name"] == tag and api(f"commits/{tag}")["sha"] == sha, "Check tag")
    print(published["html_url"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=int)
    parser.add_argument("--mac", required=True, help="SSH alias or user@host of a trusted Apple Silicon Mac")
    parser.add_argument("--key")
    parser.add_argument("--wait", type=int, default=120, help="Seconds to wait for a hosted Mac")
    parser.add_argument("--notes", type=Path)
    parser.add_argument("--publish", action="store_true", help="Publish verified fallback packages")
    options = parser.parse_args()
    require(re.fullmatch(r"[a-zA-Z0-9_][\w@.-]*", options.mac), "Invalid SSH target")
    with tempfile.TemporaryDirectory() as folder:
        release(options, Path(folder))
