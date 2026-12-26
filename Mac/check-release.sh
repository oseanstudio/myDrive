#!/bin/bash
# The hosted runner and the SSH fallback run the same package checks.
set -euo pipefail
case "$1" in
  native)
    swiftc -swift-version 5 Mac/App/Sources/Models.swift Mac/App/Sources/FolderPeers.swift Mac/Tests/FolderPeersSmoke.swift -o "$RUNNER_TEMP/folder-peers-test"
    "$RUNNER_TEMP/folder-peers-test"
    swiftc -swift-version 5 Mac/App/Sources/Preferences.swift Mac/Tests/PreferencesSmoke.swift -o "$RUNNER_TEMP/preferences-test"
    "$RUNNER_TEMP/preferences-test"
    swiftc -swift-version 5 Mac/App/Sources/BlipPolicy.swift Mac/Tests/BlipPolicySmoke.swift -o "$RUNNER_TEMP/blip-policy-test"
    "$RUNNER_TEMP/blip-policy-test"
    swiftc -swift-version 5 Mac/App/Sources/{Support,Models,CoreBridge}.swift Mac/Tests/CoreBridgeSmoke.swift -o "$RUNNER_TEMP/bridge-test"
    "$RUNNER_TEMP/bridge-test"
    ;;
  vendor)
    fixture=$(mktemp -d /tmp/mdblip.XXXXXX)
    trap 'rm -rf -- "$fixture"' EXIT
    archive="$RUNNER_TEMP/blip-vendor.zip"
    framework=Blip.app/Contents/Frameworks/BlipKit.framework/Versions/A/BlipKit
    curl --fail --location --silent --show-error --max-time 60 https://static.blip.net/mac/Blip-20261029214736.zip -o "$archive"
    echo "1109ced4e804026c73bb108c2a9b1ae1324d99a94b9d7f1725d7c1f191b37825  $archive" | shasum -a 256 -c -
    ditto -x -k "$archive" "$RUNNER_TEMP/blip-vendor"
    swiftc -swift-version 5 Mac/App/Sources/BlipMacEngine.swift Mac/Tests/BlipHostSmoke.swift -o "$RUNNER_TEMP/blip-host-test"
    "$RUNNER_TEMP/blip-host-test" "$RUNNER_TEMP/blip-vendor/$framework" "$fixture" "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/mydrive-core"
    ;;
  app)
    plist="$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Info.plist"
    test "$(/usr/libexec/PlistBuddy -c 'Print :NSServices:0:NSMessage' "$plist")" = sendWithMyDrive
    if [[ -n "$MYDRIVE_VERSION" ]]; then
      test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" = "$MYDRIVE_VERSION"
      test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")" = "$MYDRIVE_VERSION"
    fi
    codesign --verify --deep --strict "$MYDRIVE_BUILD_DIR/myDrive.app"
    test ! -e "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/project-root.txt"
    test -s "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/HANDOFF.md"
    "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/mydrive-core" --blip-engine handoff-check | grep -F '"handoff":true'
    test -s "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/ThirdPartyNotices.txt"
    node tests/automation-smoke.mjs "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/MacOS/mydrive-cli"
    node tests/syncthing-owner.mjs "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/mydrive-core"
    node tests/cloud-drives.mjs "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/mydrive-core"
    file "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/MacOS/myDrive"
    printf '%s\n' '{"action":"list"}' | "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/MacOS/mydrive-smb-host" | grep -Fx '{}'
    otool -L "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/mydrive-core"
    if otool -L "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Resources/mydrive-core" | tail -n +2 | grep -E '/opt/homebrew|/usr/local|/Users/runner'; then
      echo 'Unexpected machine-specific library dependency' >&2
      exit 1
    fi
    ;;
  dmg)
    hdiutil verify myDrive-macOS-AppleSilicon.dmg
    export MYDRIVE_UPDATE_FIXTURE_PACKAGE="$PWD/myDrive-macOS-AppleSilicon.dmg"
    export MYDRIVE_UPDATE_FIXTURE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MYDRIVE_BUILD_DIR/myDrive.app/Contents/Info.plist")"
    cargo test --release --locked --manifest-path Core/Cargo.toml stages_and_restores_the_packaged_update -- --ignored
    shasum -a 256 myDrive-macOS-AppleSilicon.dmg > myDrive-macOS-AppleSilicon.dmg.sha256
    ;;
  *) exit 2 ;;
esac
