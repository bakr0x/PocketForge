#!/usr/bin/env bash
# Build ForgeSpike unsigned and package Payload/ForgeSpike.app into
# ForgeSpike.ipa (plan §4 Workflow B). The user signs/installs it.
#
#   PF_WITH_TOOLCHAIN=0 (default)  UI-only build, stub bridge. Validates
#                                  signing/install + SDK download flow.
#   PF_WITH_TOOLCHAIN=1            Link libPocketForgeToolchain.a from
#                                  $PF_TOOLCHAIN_DIR (extracted tarball
#                                  produced by ci/build_toolchain.sh).
set -euo pipefail

stage() { echo ""; echo "=== [spike-app] $* ==="; }

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARTIFACTS="${PF_ARTIFACTS:-$REPO_ROOT/artifacts}"
DERIVED="${PF_DERIVED:-$REPO_ROOT/derived-data}"
WITH_TOOLCHAIN="${PF_WITH_TOOLCHAIN:-0}"
mkdir -p "$ARTIFACTS"
cd "$REPO_ROOT"

stage "record runner identity"
xcodebuild -version
echo "SDK: $(xcrun --sdk iphoneos --show-sdk-version)  swiftc: $(xcrun swiftc --version | head -1)"
echo "PF_WITH_TOOLCHAIN=$WITH_TOOLCHAIN"

stage "Metal toolchain component (learned from OpenLog: missing component fails the build before any Swift compiles)"
# Tolerant: already-installed is success, and a failure here is a warning
# for ForgeSpike (no Metal sources) — but never a silent surprise later.
xcodebuild -downloadComponent MetalToolchain \
    || echo "WARN: MetalToolchain download failed or already present; continuing"

stage "regenerate Xcode project (generator is source of truth)"
python3 ci/generate_project.py

EXTRA_SETTINGS=()
if [ "$WITH_TOOLCHAIN" = "1" ]; then
    : "${PF_TOOLCHAIN_DIR:?PF_WITH_TOOLCHAIN=1 requires PF_TOOLCHAIN_DIR (extracted toolchain tarball)}"
    test -f "$PF_TOOLCHAIN_DIR/libPocketForgeToolchain.a"
    cat "$PF_TOOLCHAIN_DIR/manifest.txt" || true
    EXTRA_SETTINGS=(
        "PF_TOOLCHAIN_DIR=$PF_TOOLCHAIN_DIR"
        "GCC_PREPROCESSOR_DEFINITIONS=\$(inherited) FORGE_TOOLCHAIN_AVAILABLE=1"
        # force_load: frontend/lld registration is via static initializers
        # that dead-strip would otherwise drop.
        "OTHER_LDFLAGS=\$(inherited) -Wl,-force_load,$PF_TOOLCHAIN_DIR/libPocketForgeToolchain.a -lc++ -lz -lncurses"
    )
    stage "building WITH toolchain from $PF_TOOLCHAIN_DIR"
else
    stage "building UI-only (stub bridge)"
fi

stage "xcodebuild ForgeSpike (arm64, unsigned)"
xcodebuild \
    -project ForgeSpike.xcodeproj \
    -target ForgeSpike \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    SYMROOT="$DERIVED/Build/Products" \
    OBJROOT="$DERIVED/Build/Intermediates" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    ${EXTRA_SETTINGS[@]+"${EXTRA_SETTINGS[@]}"} \
    build

APP="$(find "$DERIVED/Build/Products" -name 'ForgeSpike.app' -maxdepth 3 | head -1)"
test -n "$APP" && test -d "$APP"
echo "app: $APP"
file "$APP/ForgeSpike"
ls -lh "$APP/ForgeSpike"

stage "package unsigned IPA"
STAGING="$(mktemp -d)"
mkdir -p "$STAGING/Payload"
cp -R "$APP" "$STAGING/Payload/"
# Unsigned by construction; assert no signature snuck in.
if [ -d "$STAGING/Payload/ForgeSpike.app/_CodeSignature" ]; then
    echo "ERROR: _CodeSignature present in supposedly unsigned build" >&2
    exit 1
fi
IPA="$ARTIFACTS/ForgeSpike.ipa"
rm -f "$IPA"
(cd "$STAGING" && zip -qr "$IPA" Payload)
rm -rf "$STAGING"
unzip -l "$IPA" | head -30
ls -lh "$IPA"
shasum -a 256 "$IPA"
echo "done: $IPA (unsigned — sign and install with your own method)"
