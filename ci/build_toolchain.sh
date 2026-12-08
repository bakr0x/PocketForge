#!/usr/bin/env bash
# Cross-build clang + Swift frontend + ld64.lld as static libraries for
# arm64 iPhoneOS (host = iPhone), merge into libPocketForgeToolchain.a,
# and package a toolchain tarball + SDK bundle from the same Xcode.
# See docs/SWIFT_SPIKE_PLAN.md §2 and §4 (Workflow A).
#
# HONEST STATUS: never run yet. This is the long pole of the spike;
# expect days of CI iteration, mostly waiting on ~70-minute cold builds.
# TODO(ci-iteration) marks the spots most likely to need fixes against
# the pinned refs. Change one variable per iteration.
set -euo pipefail

stage() { echo ""; echo "=== [toolchain] $* ==="; }

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${PF_WORK:-$REPO_ROOT/toolchain-work}"
ARTIFACTS="${PF_ARTIFACTS:-$REPO_ROOT/artifacts}"
SRC="$WORK/src"
DEPLOYMENT_TARGET="${PF_DEPLOYMENT_TARGET:-17.0}"
# Version-locking triple (plan §2.1): refs are pinned, never floating
# main. Defaults match SDKManager's expected Swift 6.2 / LLVM 21; if the
# runner Xcode ships a different Swift, S1 will say so and these move.
SWIFT_REPO="${PF_SWIFT_REPO:-https://github.com/swiftlang/swift.git}"
SWIFT_REF="${PF_SWIFT_REF:-release/6.2}"
LLVM_REPO="${PF_LLVM_REPO:-https://github.com/swiftlang/llvm-project.git}"
# Empty = read the paired branch from Swift's update-checkout-config.json.
LLVM_REF="${PF_LLVM_REF:-}"

mkdir -p "$SRC" "$ARTIFACTS"

stage "record runner toolchain identity (triple evidence)"
xcodebuild -version
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk iphoneos --show-sdk-version)"
SWIFTC_VERSION="$(xcrun swiftc --version | head -1)"
echo "SDK: $SDK_PATH ($SDK_VERSION)"
echo "swiftc: $SWIFTC_VERSION"
echo "swift ref: $SWIFT_REF"

clone_pinned() { # repo ref dest
    if [ -d "$3/.git" ]; then
        echo "already cloned: $3"
    else
        git clone --depth 1 --branch "$2" "$1" "$3"
    fi
    git -C "$3" rev-parse HEAD
}

stage "clone pinned swiftlang/swift"
SWIFT_COMMIT="$(clone_pinned "$SWIFT_REPO" "$SWIFT_REF" "$SRC/swift")"
echo "swift commit: $SWIFT_COMMIT"

if [ -z "$LLVM_REF" ]; then
    stage "resolve paired llvm-project ref from update-checkout-config.json"
    # TODO(ci-iteration): config schema keys vary by release; this reads
    # the branch-schemes entry for our Swift ref and falls back loudly.
    LLVM_REF="$(python3 - "$SRC/swift/utils/update-checkout-config.json" "$SWIFT_REF" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
want = sys.argv[2]
for scheme in cfg.get("branch-schemes", {}).values():
    repos = scheme.get("repos", {})
    if repos.get("swift", {}).get("branch") == want:
        print(repos["llvm-project"]["branch"]); break
else:
    print("swift/release/6.2")  # fallback; recorded in manifest
PY
)"
    echo "llvm ref: $LLVM_REF"
fi

stage "clone pinned llvm-project + frontend companions"
LLVM_COMMIT="$(clone_pinned "$LLVM_REPO" "$LLVM_REF" "$SRC/llvm-project")"
echo "llvm commit: $LLVM_COMMIT"
# Companions the frontend build needs (refs from the same config in
# principle; branch names follow the swift release branch convention).
# TODO(ci-iteration): pin exact companion refs from update-checkout-config.
for repo in swift-cmark swift-syntax swift-experimental-string-processing; do
    clone_pinned "https://github.com/swiftlang/$repo.git" "$SWIFT_REF" \
        "$SRC/$repo" || echo "WARN: $repo@$SWIFT_REF clone failed; Swift stage may need it"
done

stage "apply numbered patches (toolchain/patches/{llvm,swift}/*.patch)"
# Clean-room rule: patches are ours, written from error messages/upstream
# code; nothing copied from Nyxian (AGPL). See plan §2.4.
for pair in "llvm:$SRC/llvm-project" "swift:$SRC/swift"; do
    name="${pair%%:*}"; dir="${pair#*:}"
    shopt -s nullglob
    for patch in "$REPO_ROOT/toolchain/patches/$name"/*.patch; do
        echo "applying $patch"
        git -C "$dir" apply --check "$patch" && git -C "$dir" apply "$patch"
    done
    shopt -u nullglob
done

JOBS="$(sysctl -n hw.ncpu)"
echo "parallel jobs: $JOBS"

stage "Stage A: host tools (llvm-tblgen, clang-tblgen, llvm-ar)"
cmake -S "$SRC/llvm-project/llvm" -B "$WORK/build-host" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DLLVM_ENABLE_PROJECTS="clang" \
    -DLLVM_TARGETS_TO_BUILD="AArch64" \
    -DLLVM_BUILD_TESTS=OFF -DLLVM_INCLUDE_TESTS=OFF
cmake --build "$WORK/build-host" --target llvm-tblgen clang-tblgen llvm-ar -j "$JOBS"
HOST_BIN="$WORK/build-host/bin"

stage "Stage B1: cross LLVM/Clang/LLD libraries (arm64 iPhoneOS)"
cmake -S "$SRC/llvm-project/llvm" -B "$WORK/build-llvm-ios" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DLLVM_TARGETS_TO_BUILD="AArch64" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_BUILD_TOOLS=OFF -DLLVM_BUILD_EXAMPLES=OFF \
    -DLLVM_BUILD_TESTS=OFF -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_ENABLE_ASSERTIONS=OFF \
    -DLLVM_TABLEGEN="$HOST_BIN/llvm-tblgen" \
    -DCLANG_TABLEGEN="$HOST_BIN/clang-tblgen" \
    -DBUILD_SHARED_LIBS=OFF
# Library closure the bridge calls (plan §2.2). clangDependencyScanning
# and LLVMOrcJIT are the omit-and-regret ones.
cmake --build "$WORK/build-llvm-ios" -j "$JOBS" --target \
    clangCodeGen clangFrontend clangFrontendTool clangDriver \
    clangSerialization clangSema clangParse clangAST clangLex clangBasic \
    clangDependencyScanning lldMachO lldCommon LLVMOrcJIT

stage "Stage B2: cross Swift frontend libraries (arm64 iPhoneOS)"
# TODO(ci-iteration): this configure is the fragile part. Swift's CMake
# assumes a runnable host in places; expect to disable features via
# options/patches as errors name them. No stdlib (SDK bundle supplies
# it), no SourceKit/SwiftPM/REPL/tests/swift-driver (plan §2.5).
cmake -S "$SRC/swift" -B "$WORK/build-swift-ios" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$SDK_PATH" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET" \
    -DLLVM_DIR="$WORK/build-llvm-ios/lib/cmake/llvm" \
    -DClang_DIR="$WORK/build-llvm-ios/lib/cmake/clang" \
    -DSWIFT_PATH_TO_LLVM_SOURCE="$SRC/llvm-project" \
    -DSWIFT_PATH_TO_LLVM_BUILD="$WORK/build-llvm-ios" \
    -DSWIFT_PATH_TO_CMARK_SOURCE="$SRC/swift-cmark" \
    -DSWIFT_PATH_TO_SWIFT_SYNTAX_SOURCE="$SRC/swift-syntax" \
    -DSWIFT_PATH_TO_STRING_PROCESSING_SOURCE="$SRC/swift-experimental-string-processing" \
    -DSWIFT_BUILD_STDLIB=OFF \
    -DSWIFT_BUILD_SDK_OVERLAY=OFF \
    -DSWIFT_INCLUDE_TESTS=OFF \
    -DSWIFT_BUILD_SOURCEKIT=OFF \
    -DSWIFT_ENABLE_EXPERIMENTAL_CONCURRENCY=ON \
    -DLLVM_TABLEGEN="$HOST_BIN/llvm-tblgen" \
    -DCLANG_TABLEGEN="$HOST_BIN/clang-tblgen"
# Take the closure Ninja computes from swiftFrontendTool rather than a
# hand list that rots (plan §2.2). Building the tool target also links an
# iOS swift-frontend executable we never run; if that link is the thing
# that fails, switch to the library targets it depends on.
cmake --build "$WORK/build-swift-ios" -j "$JOBS" --target swiftFrontendTool

stage "merge static archives into libPocketForgeToolchain.a (llvm-ar MRI)"
# Do NOT use libtool -static: it de-duplicates members by name and
# silently drops objects (plan §2.3).
TOOLCHAIN_OUT="$WORK/toolchain-out"
mkdir -p "$TOOLCHAIN_OUT/include-generated" "$TOOLCHAIN_OUT/include"
MRI="$WORK/merge.mri"
{
    echo "CREATE $TOOLCHAIN_OUT/libPocketForgeToolchain.a"
    find "$WORK/build-llvm-ios/lib" "$WORK/build-swift-ios/lib" \
        -name '*.a' | sort | while read -r archive; do
        echo "ADDLIB $archive"
    done
    echo "SAVE"
    echo "END"
} > "$MRI"
INPUT_MEMBERS=0
while read -r archive; do
    n="$("$HOST_BIN/llvm-ar" t "$archive" | wc -l | tr -d ' ')"
    INPUT_MEMBERS=$((INPUT_MEMBERS + n))
done <<EOF
$(find "$WORK/build-llvm-ios/lib" "$WORK/build-swift-ios/lib" -name '*.a' | sort)
EOF
"$HOST_BIN/llvm-ar" -M < "$MRI"
MERGED_MEMBERS="$("$HOST_BIN/llvm-ar" t "$TOOLCHAIN_OUT/libPocketForgeToolchain.a" | wc -l | tr -d ' ')"
echo "archive members: inputs=$INPUT_MEMBERS merged=$MERGED_MEMBERS"
if [ "$MERGED_MEMBERS" -lt "$INPUT_MEMBERS" ]; then
    echo "ERROR: merged archive lost members" >&2; exit 1
fi
ls -lh "$TOOLCHAIN_OUT/libPocketForgeToolchain.a"

stage "stage headers (two roots; include-generated searched first)"
# swift/bridging collision (plan §2.4): generated headers and source
# headers must never merge into one tree on a case-insensitive fs.
cp -R "$WORK/build-llvm-ios/include/." "$TOOLCHAIN_OUT/include-generated/" 2>/dev/null || true
cp -R "$WORK/build-swift-ios/include/." "$TOOLCHAIN_OUT/include-generated/" 2>/dev/null || true
for src in "$SRC/llvm-project/llvm/include" \
           "$SRC/llvm-project/clang/include" \
           "$SRC/llvm-project/lld/include" \
           "$SRC/swift/include"; do
    cp -R "$src/." "$TOOLCHAIN_OUT/include/"
done

stage "force-load link check (cheapest missing-library detector)"
# Link the real bridge object against the merged archive, force-loaded,
# for arm64 iOS. Undefined symbols print in full on failure.
xcrun clang++ -target "arm64-apple-ios$DEPLOYMENT_TARGET" \
    -isysroot "$SDK_PATH" -std=gnu++17 \
    -DFORGE_TOOLCHAIN_AVAILABLE \
    -I"$REPO_ROOT/ForgeSpike" \
    -I"$TOOLCHAIN_OUT/include-generated" -I"$TOOLCHAIN_OUT/include" \
    -c "$REPO_ROOT/ForgeSpike/Bridge/ForgeBridge.mm" \
    -o "$WORK/ForgeBridge.o"
cat > "$WORK/linkcheck.cpp" <<'EOF'
#include "Bridge/ForgeBridge.h"
int main() {
    return (pf_toolchain_available() && pf_clang_compile_c &&
            pf_swift_frontend && pf_lld_link) ? 0 : 1;
}
EOF
xcrun clang++ -target "arm64-apple-ios$DEPLOYMENT_TARGET" \
    -isysroot "$SDK_PATH" -std=gnu++17 -I"$REPO_ROOT/ForgeSpike" \
    "$WORK/linkcheck.cpp" "$WORK/ForgeBridge.o" \
    -Wl,-force_load,"$TOOLCHAIN_OUT/libPocketForgeToolchain.a" \
    -framework Foundation -framework CoreFoundation \
    -lc++ -lz -lncurses -o "$WORK/linkcheck"
file "$WORK/linkcheck"

stage "manifest + tarball"
cat > "$TOOLCHAIN_OUT/manifest.txt" <<EOF
llvm_commit=$LLVM_COMMIT
llvm_ref=$LLVM_REF
swift_commit=$SWIFT_COMMIT
swift_ref=$SWIFT_REF
xcode=$(xcodebuild -version | head -1)
sdk_version=$SDK_VERSION
swiftc=$SWIFTC_VERSION
deployment_target=$DEPLOYMENT_TARGET
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
cat "$TOOLCHAIN_OUT/manifest.txt"
TARBALL="$ARTIFACTS/PocketForgeToolchain-arm64-ios.tar.gz"
tar -czf "$TARBALL" -C "$TOOLCHAIN_OUT" .
shasum -a 256 "$TARBALL" | tee "$TARBALL.sha256"
ls -lh "$TARBALL"

stage "SDK bundle from the same Xcode (triple consistency by construction)"
python3 "$REPO_ROOT/tools/make_sdk_bundle.py" "$SDK_PATH" \
    --sdk-version "$SDK_VERSION" \
    --swift-version "${PF_SWIFT_VERSION:-6.2}" \
    --llvm-version "${PF_LLVM_VERSION:-21}" \
    --bundle-version 1 --min-app-version 1.0 \
    -o "$ARTIFACTS/pocketforge-sdk-$SDK_VERSION-1.tar.gz"
ls -lh "$ARTIFACTS"

stage "done — publish artifacts as a GitHub Release (plan §4 Workflow A step 7-8)"
echo "Artifacts in $ARTIFACTS. Publishing is a separate, deliberate step;"
echo "this script never uploads anything by itself."
