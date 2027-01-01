#!/usr/bin/env bash
# Build Cyanide with nothing but an `xcodebuild`-compatible compiler, python3
# and zip. Same product as scripts/build.sh, minus the parts of that script that
# only exist on macOS: /usr/libexec/PlistBuddy, ditto and ldid.
#
# Why this exists: scripts/build.sh shells out to PlistBuddy to read the
# version and to stamp the build date, so it only runs on a Mac. Any tool that
# ships an xcodebuild-compatible CLI on Windows/Linux/on-device can build this
# project if those three calls are replaced -- that is all this script does.
#
# Usage:
#   ./scripts/build_portable.sh
#   XCODEBUILD=kxapp ./scripts/build_portable.sh      # a compatible compiler
#   SDK=iphonesimulator ./scripts/build_portable.sh
#
# Result: build/Cyanide-<version>.ipa (unsigned; sideload it and let the
# installer sign it, exactly like build.sh output).

set -euo pipefail

cd "$(dirname "$0")/.."

XCODEBUILD="${XCODEBUILD:-xcodebuild}"
SCHEME="${SCHEME:-Cyanide}"
CONFIG="${CONFIG:-Release}"
SDK="${SDK:-iphoneos}"
ARCHS="${ARCHS:-arm64e}"
IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
DERIVED="$PWD/build/DerivedData"

need() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "error: '$1' not found. $2" >&2
        exit 1
    }
}
need "$XCODEBUILD" "This build needs an xcodebuild-compatible compiler (Xcode, or a cross-platform toolchain that provides one)."
need python3 "python3 is used instead of macOS-only PlistBuddy to read/stamp Info.plist."
need zip "zip is used to package the .ipa instead of ditto."

case "$SDK" in
    iphoneos) SDK_PLATFORM="iphoneos" ;;
    iphonesimulator) SDK_PLATFORM="iphonesimulator" ;;
    *) echo "error: unsupported SDK '$SDK'" >&2; exit 1 ;;
esac

# Changelog: scripts/build.sh regenerates it from git tags. Keep it optional here
# -- a source drop without .git must still build.
if [ -x scripts/gen-changelog.sh ] && command -v git >/dev/null 2>&1 && [ -d .git ]; then
    echo "==> generating Cyanide/Changelog.plist"
    ./scripts/gen-changelog.sh || echo "==> changelog generation failed; building without it"
else
    echo "==> no git history: skipping Changelog.plist (Settings -> What's New stays empty)"
fi

# Native plugin bundles are sources until a build compiles them in: this
# rewrites Cyanide/tweaks/PluginNativeGenerated.m from plugins/native/ so
# xcodebuild picks them up like any other file in the folder.
echo "==> integrating native plugin bundles (plugins/native)"
python3 scripts/plugin_native_gen.py

mkdir -p build

echo "==> $XCODEBUILD ($SCHEME / $CONFIG / $SDK / $ARCHS)"
"$XCODEBUILD" \
    -project Cyanide.xcodeproj \
    -scheme "$SCHEME" \
    -sdk "$SDK" \
    -configuration "$CONFIG" \
    -destination "generic/platform=iOS" \
    -derivedDataPath "$DERIVED" \
    CODE_SIGNING_ALLOWED=NO \
    "ARCHS=$ARCHS" \
    "IPHONEOS_DEPLOYMENT_TARGET=$IPHONEOS_DEPLOYMENT_TARGET" \
    build

APP_PATH="$DERIVED/Build/Products/${CONFIG}-${SDK_PLATFORM}/Cyanide.app"
[ -d "$APP_PATH" ] || { echo "error: $APP_PATH not found after build" >&2; exit 1; }

if [ "$SDK_PLATFORM" = "iphonesimulator" ]; then
    echo "==> simulator app $APP_PATH"
    exit 0
fi

# Version + build-date stamp, without PlistBuddy.
VERSION="$(python3 - "$APP_PATH/Info.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    plist = plistlib.load(f)
print(plist.get("CFBundleShortVersionString", ""))
PY
)"
[ -n "$VERSION" ] || { echo "error: no CFBundleShortVersionString in $APP_PATH/Info.plist" >&2; exit 1; }

python3 - "$APP_PATH/Info.plist" <<'PY'
import datetime, plistlib, sys
path = sys.argv[1]
with open(path, "rb") as f:
    plist = plistlib.load(f)
plist["CyanideBuildDate"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
with open(path, "wb") as f:
    plistlib.dump(plist, f, fmt=plistlib.FMT_BINARY)
PY

# Never ship panic dumps or chain logs (see scripts/build.sh for why).
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Payload"
cp -R "$APP_PATH" "$STAGE/Payload/"
find "$STAGE/Payload" -type f \( -name '*.ips' -o -name 'chain-*.log' \) -delete

IPA_OUT="$PWD/build/Cyanide-${VERSION}.ipa"
rm -f "$IPA_OUT"
( cd "$STAGE" && zip -qry "$IPA_OUT" Payload )
rm -f "$PWD/build/Cyanide.ipa"
ln -sf "Cyanide-${VERSION}.ipa" "$PWD/build/Cyanide.ipa"

echo "==> wrote $IPA_OUT ($(du -h "$IPA_OUT" | cut -f1))"
echo "==> install it with TrollStore / AltStore / Sideloadly, then open Cyanide"
