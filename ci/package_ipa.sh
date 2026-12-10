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

if [ "${PF_EMBED_SDK:-0}" = "1" ]; then
    stage "embed SDK bundle into app"
    SDK_TARBALL="$(ls "$ARTIFACTS"/pocketforge-sdk-*.tar.gz | head -1)"
    echo "sdk tarball: $SDK_TARBALL"
    tar -tzf "$SDK_TARBALL" | head -20
    SDK_STAGE="$(mktemp -d)"
    tar -xzf "$SDK_TARBALL" -C "$SDK_STAGE"
    SDK_SRC="$(find "$SDK_STAGE" -type d -path '*/usr/lib/swift' | head -1)"
    SDK_SRC="${SDK_SRC%/usr/lib/swift}"
    test -n "$SDK_SRC" && test -d "$SDK_SRC/usr/lib/swift"
    echo "sdk root: $SDK_SRC"
    rm -rf "$APP/SDK"
    cp -R "$SDK_SRC" "$APP/SDK"
    # Clang builtin headers (stdarg.h etc.): the SDK bundle has none,
    # and Foundation/Darwin imports need them. Copy from the CI
    # machine's clang resource dir, keeping its version directory.
    CLANG_RESOURCE_DIR="$(xcrun clang -print-resource-dir)"
    CLANG_VERSION="$(basename "$CLANG_RESOURCE_DIR")"
    echo "clang resource dir: $CLANG_RESOURCE_DIR (version $CLANG_VERSION)"
    mkdir -p "$APP/SDK/usr/lib/swift/clang/$CLANG_VERSION"
    cp -R "$CLANG_RESOURCE_DIR/include" \
        "$APP/SDK/usr/lib/swift/clang/$CLANG_VERSION/include"
    ls "$APP/SDK/usr/lib/swift/clang/$CLANG_VERSION/include" | head
    # Swift shims: bundle only has module.modulemap, none of its headers.
    SDK_SHIMS="$(xcrun --sdk iphoneos --show-sdk-path)/usr/lib/swift/shims"
    test -d "$SDK_SHIMS"
    mkdir -p "$APP/SDK/usr/lib/swift/shims"
    cp -R "$SDK_SHIMS/." "$APP/SDK/usr/lib/swift/shims/"
    ls "$APP/SDK/usr/lib/swift/shims" | head
    du -sh "$APP/SDK"
    rm -rf "$SDK_STAGE"
fi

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
unzip -l "$IPA" | head -30 || true
ls -lh "$IPA"
shasum -a 256 "$IPA"
echo "done: $IPA (unsigned — sign and install with your own method)"
