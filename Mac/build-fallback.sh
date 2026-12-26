#!/bin/bash
# Run over SSH against a disposable checkout of an explicitly selected main commit.
set -euo pipefail
[[ $(uname -m) == arm64 && $(uname -s) == Darwin ]]
[[ $1 =~ ^0\.4\.[0-9]+$ && $2 =~ ^[a-f0-9]{40}$ ]]
[[ $(git rev-parse HEAD) == "$2" && -z $(git status --porcelain) ]]
export MYDRIVE_VERSION="$1"
export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
export RUNNER_TEMP="$(cd .. && pwd -P)"
export MYDRIVE_BUILD_DIR="$RUNNER_TEMP/package"
export CARGO_TARGET_DIR="$RUNNER_TEMP/rust" CARGO_BUILD_TARGET=aarch64-apple-darwin
export GOTOOLCHAIN=local CGO_ENABLED=0 CARGO_BUILD_JOBS=6
export OPENSSL_DIR="$(brew --prefix openssl@3)"
unset MYDRIVE_DEVELOPMENT_PROJECT_ROOT
# No login-shell changes. Keep the toolchain and its output in the build scratch area.
if ! command -v rustc >/dev/null || ! command -v cargo >/dev/null; then
  export CARGO_HOME="$RUNNER_TEMP/cargo" RUSTUP_HOME="$RUNNER_TEMP/rustup"
  (
    cd "$RUNNER_TEMP"
    curl -fsSL --retry 2 --max-time 120 https://static.rust-lang.org/rustup/dist/aarch64-apple-darwin/rustup-init -o rustup-init
    echo '217d1f3386b158fa54c14e234bf59b060abfb955d511e2603e94ace0467796f8  rustup-init' | shasum -a 256 -c -
    chmod +x rustup-init
    ./rustup-init -y --no-modify-path --profile minimal
  )
  export PATH="$CARGO_HOME/bin:$PATH"
fi
if ! go version 2>/dev/null | grep -q 'go1.27.4 darwin/arm64'; then
  (
    cd "$RUNNER_TEMP"
    curl -fsSL --retry 2 --max-time 150 https://go.dev/dl/go1.27.4.darwin-arm64.tar.gz -o go.tgz
    echo '91a44a2b8a716600ad94a4f143e156116620db8828086a6e3602291be9bd0bb4  go.tgz' | shasum -a 256 -c -
    tar xzf go.tgz
  )
  export PATH="$RUNNER_TEMP/go/bin:$PATH"
fi
node tests/source-safety.mjs .
bash Mac/check-release.sh native
(cd Core/SmbHost && go run build.go --test)
cargo test --release --locked --manifest-path Core/Cargo.toml
bash Mac/build.sh
bash Mac/check-release.sh vendor
bash Mac/check-release.sh app
test "$RUNNER_TEMP" != /
mkdir "$RUNNER_TEMP/volume"
ui=$(mktemp -d "$HOME/Library/Caches/myDrive-fixture.XXXXXXXX")
trap 'rm -rf -- "$ui"' EXIT
app="$MYDRIVE_BUILD_DIR/myDrive.app"
CFFIXED_USER_HOME="$ui" HOME="$ui" \
  "$app/Contents/MacOS/myDrive" --diagnose-offscreen "$ui/layout"
ditto "$app" "$RUNNER_TEMP/volume/myDrive.app"
ln -s /Applications "$RUNNER_TEMP/volume/Applications"
codesign --verify --deep --strict "$RUNNER_TEMP/volume/myDrive.app"
hdiutil create -format UDZO -fs HFS+ -volname myDrive -srcfolder "$RUNNER_TEMP/volume" myDrive-macOS-AppleSilicon.dmg
bash Mac/check-release.sh dmg
shasum -a 256 -c myDrive-macOS-AppleSilicon.dmg.sha256
