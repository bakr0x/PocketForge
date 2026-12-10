#!/usr/bin/env bash
# Cross-build clang + Swift frontend + ld64.lld as static libraries for
# arm64 iPhoneOS (host = iPhone), merge into libPocketForgeToolchain.a,
# and package a toolchain tarball + SDK bundle from the same Xcode.
# See docs/SWIFT_SPIKE_PLAN.md §2 and §4 (Workflow A).
#
# Product path (settled): direct-CMake static libraries, in-process
# performFrontend. NOT build-script cross-hosts (compile-proof only).
#
# HONEST STATUS: first Codemagic run died resolving the paired LLVM ref
# (wrong update-checkout-config.json path). Audited + fixed 2026-12-08:
# config path, companion refs from the same scheme, cmark pre-build
# (Swift's CMake does find_package(cmark-gfm), it does not build cmark
# from SWIFT_PATH_TO_CMARK_SOURCE), CMARK_TESTS=OFF, real stdlib/overlay
# option names, BOOTSTRAPPING_MODE (not SWIFT_*), host bootstrapping
# archives excluded from the merge. Still never run end-to-end;
# TODO(ci-iteration) marks remaining unknowns.
set -euo pipefail

stage() { echo ""; echo "=== [toolchain] $* ==="; }
die() { echo "ERROR: $*" >&2; exit 1; }

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${PF_WORK:-$REPO_ROOT/toolchain-work}"
ARTIFACTS="${PF_ARTIFACTS:-$REPO_ROOT/artifacts}"
SRC="$WORK/src"
DEPLOYMENT_TARGET="${PF_DEPLOYMENT_TARGET:-17.0}"
# Version-locking triple (plan §2.1): refs are pinned, never floating
# main. Defaults match SDKManager's expected Swift 6.2 / LLVM 21; if the
# runner Xcode ships a different Swift, S1 will say so and these move.
SWIFT_REPO="${PF_SWIFT_REPO:-https://github.com/swiftlang/swift.git}"
SWIFT_REF="${PF_SWIFT_REF:-release/6.4.x}"
LLVM_REPO="${PF_LLVM_REPO:-https://github.com/swiftlang/llvm-project.git}"
# Empty = read the paired branch from Swift's update-checkout-config.json.
LLVM_REF="${PF_LLVM_REF:-}"

mkdir -p "$SRC" "$ARTIFACTS"

stage "ensure build tools (Codemagic macOS image has no ninja)"
if ! command -v ninja >/dev/null 2>&1; then
    brew install ninja || die "brew install ninja failed"
fi
command -v cmake >/dev/null 2>&1 || brew install cmake || die "cmake unavailable"

stage "record runner toolchain identity (triple evidence)"
uname -a
xcodebuild -version
SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk iphoneos --show-sdk-version)"
SWIFTC_PATH="$(xcrun -f swiftc)"
SWIFTC_VERSION="$(xcrun swiftc --version | head -1)"
echo "SDK: $SDK_PATH ($SDK_VERSION)"
echo "swiftc: $SWIFTC_PATH"
echo "swiftc version: $SWIFTC_VERSION"
echo "swift ref: $SWIFT_REF"
echo "cmake: $(cmake --version | head -1)"
echo "ninja: $(ninja --version)"
echo "python3: $(python3 --version 2>&1)"
echo "git: $(git --version)"
df -h "$WORK" | tail -1
[ -d "$SDK_PATH" ] || die "iPhoneOS SDK not found at $SDK_PATH"

clone_pinned() { # repo ref dest -> prints commit on stdout, logs to stderr
    if [ -d "$3/.git" ]; then
        echo "already cloned: $3 (want ref $2)" >&2
        git -C "$3" remote -v | head -2 >&2
    else
        git clone --depth 1 --single-branch --branch "$2" "$1" "$3" >&2 \
            || die "clone failed: $1 @ $2 -> $3"
    fi
    git -C "$3" rev-parse HEAD
}

stage "clone pinned swiftlang/swift"
SWIFT_COMMIT="$(clone_pinned "$SWIFT_REPO" "$SWIFT_REF" "$SRC/swift")"
echo "swift commit: $SWIFT_COMMIT"

stage "resolve paired refs from update-checkout-config.json"
# Real location in release/6.2: utils/update_checkout/update-checkout-config.json
# (underscore dir). Search candidates so a future move fails with a
# listing instead of a bare FileNotFoundError. Resolves llvm-project
# AND the companion repos from the same branch scheme; env vars
# PF_LLVM_REF / PF_CMARK_REF / PF_SWIFT_SYNTAX_REF /
# PF_STRING_PROCESSING_REF override individual refs.
REFS_ENV="$WORK/refs.env"
python3 - "$SRC/swift" "$SWIFT_REF" > "$REFS_ENV" <<'PY'
import json, os, sys
swift_dir, want = sys.argv[1], sys.argv[2]
candidates = [
    "utils/update_checkout/update-checkout-config.json",
    "utils/update-checkout-config.json",
    "utils/update_checkout/update_checkout_config.json",
]
path = next((os.path.join(swift_dir, c) for c in candidates
             if os.path.isfile(os.path.join(swift_dir, c))), None)
if path is None:
    print("ERROR: update-checkout-config.json not found. Tried:", file=sys.stderr)
    for c in candidates:
        print("  " + os.path.join(swift_dir, c), file=sys.stderr)
    print("utils/ listing:", file=sys.stderr)
    for root, dirs, files in os.walk(os.path.join(swift_dir, "utils")):
        depth = root[len(swift_dir):].count(os.sep)
        if depth > 3:
            dirs[:] = []
            continue
        for f in sorted(files):
            if "checkout" in f or f.endswith(".json"):
                print("  " + os.path.relpath(os.path.join(root, f), swift_dir),
                      file=sys.stderr)
    sys.exit(1)
print(f"# config: {path}", file=sys.stderr)
cfg = json.load(open(path))
schemes = cfg.get("branch-schemes", {})
print(f"# schemes: {sorted(schemes)}", file=sys.stderr)

def ref_of(entry):
    if isinstance(entry, str):
        return entry
    if isinstance(entry, dict):
        return entry.get("branch") or entry.get("tag")
    return None

scheme = schemes.get(want)
if scheme is None:  # match by the swift repo's branch inside the scheme
    for name, s in schemes.items():
        if ref_of(s.get("repos", {}).get("swift")) == want:
            scheme, want = s, name
            break
if scheme is None:
    print(f"ERROR: no branch scheme for {want!r}; schemes={sorted(schemes)}",
          file=sys.stderr)
    sys.exit(1)
repos = scheme.get("repos", {})
print(f"# scheme {want}: repos={sorted(repos)}", file=sys.stderr)
# Fallbacks follow the documented conventions (Branches.md:
# release/x.y -> swift/release/x.y for llvm-project; companions use
# release/x.y or swift/release/x.y) and are recorded in the manifest.
fallbacks = {
    "llvm-project": "swift/" + want,
    "swift-cmark": want,
    "swift-syntax": want,
    "swift-experimental-string-processing": "swift/" + want,
}
for repo, var in [("llvm-project", "CFG_LLVM_REF"),
                  ("swift-cmark", "CFG_CMARK_REF"),
                  ("swift-syntax", "CFG_SWIFT_SYNTAX_REF"),
                  ("swift-experimental-string-processing",
                   "CFG_STRING_PROCESSING_REF")]:
    ref = ref_of(repos.get(repo)) or fallbacks[repo]
    src = "config" if ref_of(repos.get(repo)) else "FALLBACK"
    print(f"# {repo}: {ref} ({src})", file=sys.stderr)
    print(f"{var}='{ref}'")
PY
cat "$REFS_ENV"
# shellcheck disable=SC1090
. "$REFS_ENV"
LLVM_REF="${LLVM_REF:-$CFG_LLVM_REF}"
CMARK_REF="${PF_CMARK_REF:-$CFG_CMARK_REF}"
SWIFT_SYNTAX_REF="${PF_SWIFT_SYNTAX_REF:-$CFG_SWIFT_SYNTAX_REF}"
STRING_PROCESSING_REF="${PF_STRING_PROCESSING_REF:-$CFG_STRING_PROCESSING_REF}"
echo "llvm ref: $LLVM_REF"
echo "swift-cmark ref: $CMARK_REF"
echo "swift-syntax ref: $SWIFT_SYNTAX_REF"
echo "swift-experimental-string-processing ref: $STRING_PROCESSING_REF"

stage "clone pinned llvm-project + frontend companions"
LLVM_COMMIT="$(clone_pinned "$LLVM_REPO" "$LLVM_REF" "$SRC/llvm-project")"
echo "llvm commit: $LLVM_COMMIT"
# Companions are required inputs (paths are passed to Swift's CMake);
# a failed clone must die here with its name, not inside configure.
CMARK_COMMIT="$(clone_pinned https://github.com/swiftlang/swift-cmark.git \
    "$CMARK_REF" "$SRC/swift-cmark")"
echo "swift-cmark commit: $CMARK_COMMIT"
SYNTAX_COMMIT="$(clone_pinned https://github.com/swiftlang/swift-syntax.git \
    "$SWIFT_SYNTAX_REF" "$SRC/swift-syntax")"
echo "swift-syntax commit: $SYNTAX_COMMIT"
STRING_PROC_COMMIT="$(clone_pinned \
    https://github.com/swiftlang/swift-experimental-string-processing.git \
    "$STRING_PROCESSING_REF" "$SRC/swift-experimental-string-processing")"
echo "string-processing commit: $STRING_PROC_COMMIT"
for d in llvm-project swift-cmark swift-syntax \
         swift-experimental-string-processing; do
    [ -f "$SRC/$d/CMakeLists.txt" ] || \
        echo "WARN: $SRC/$d has no top-level CMakeLists.txt"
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
# Cap parallelism: linking swiftFrontendTool on a small CI VM OOMs long
# before it runs out of cores.
if [ "$JOBS" -gt 6 ]; then JOBS=6; fi
echo "parallel jobs: $JOBS"
HOST_ARCH="$(uname -m)"
echo "host arch: $HOST_ARCH"

stage "Stage A: host tools (llvm-tblgen, clang-tblgen, llvm-ar, llvm-config)"
cmake -S "$SRC/llvm-project/llvm" -B "$WORK/build-host" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES="$HOST_ARCH" \
    -DLLVM_ENABLE_PROJECTS="clang" \
    -DLLVM_TARGETS_TO_BUILD="AArch64" \
    -DLLVM_BUILD_TESTS=OFF -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF
cmake --build "$WORK/build-host" -j "$JOBS" --target \
    llvm-tblgen clang-tblgen llvm-ar llvm-nm llvm-config
HOST_BIN="$WORK/build-host/bin"
ls -lh "$HOST_BIN/llvm-tblgen" "$HOST_BIN/clang-tblgen" "$HOST_BIN/llvm-ar"

# Common cross settings for every arm64-iPhoneOS configure below.
CROSS_CMAKE=(
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_SYSTEM_NAME=iOS
    -DCMAKE_OSX_SYSROOT="$SDK_PATH"
    -DCMAKE_OSX_ARCHITECTURES=arm64
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
    # iOS sysroot makes CMake default executables to MACOSX_BUNDLE,
    # which breaks install() rules for every clang/llvm tool target.
    -DCMAKE_MACOSX_BUNDLE=OFF
)

stage "Stage B1: cross LLVM/Clang/LLD libraries (arm64 iPhoneOS)"
cmake -S "$SRC/llvm-project/llvm" -B "$WORK/build-llvm-ios" -G Ninja \
    "${CROSS_CMAKE[@]}" \
    -DLLVM_TARGETS_TO_BUILD="AArch64" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_BUILD_TOOLS=OFF \
    -DLLVM_BUILD_EXAMPLES=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_UTILS=OFF \
    -DLLVM_BUILD_TESTS=OFF -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF \
    -DCLANG_INCLUDE_TESTS=OFF \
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
echo "llvm/clang/lld archives:"
find "$WORK/build-llvm-ios" -name '*.a' -not -path '*/CMakeFiles/*' | sort

stage "Stage B1.5: cross swift-cmark (static, tests OFF) + install"
# Swift's CMake does find_package(cmark-gfm CONFIG REQUIRED) unless cmark
# is an LLVM external project; it does NOT build cmark from source via
# SWIFT_PATH_TO_CMARK_SOURCE (that option does not exist). So pre-build
# and install it, then point CMAKE_PREFIX_PATH at the install tree.
# CMARK_TESTS=OFF is load-bearing: api_test is an executable and cannot
# cross-build for iOS (option(CMARK_TESTS ... ON) upstream).
CMARK_INSTALL="$WORK/cmark-install"
cmake -S "$SRC/swift-cmark" -B "$WORK/build-cmark-ios" -G Ninja \
    "${CROSS_CMAKE[@]}" \
    -DCMAKE_INSTALL_PREFIX="$CMARK_INSTALL" \
    -DBUILD_SHARED_LIBS=OFF \
    -DBUILD_TESTING=OFF \
    -DCMARK_TESTS=OFF \
    -DCMARK_SHARED=OFF \
    -DCMARK_STATIC=ON
echo "cmark cache check (CMARK_TESTS must be OFF):"
grep -E '^CMARK_(TESTS|STATIC|SHARED):' \
    "$WORK/build-cmark-ios/CMakeCache.txt" || true
cmake --build "$WORK/build-cmark-ios" -j "$JOBS"
cmake --install "$WORK/build-cmark-ios"
echo "cmark install tree:"
find "$CMARK_INSTALL" -name '*.a' -o -name '*cmark*config*.cmake' | sort
find "$CMARK_INSTALL" -name '*.a' | grep -q . \
    || die "cmark install produced no static archives"

CSS="$SRC/swift/lib/CompilerSwiftSyntax/CMakeLists.txt"
if [ -f "$CSS" ]; then
    sed -i '' 's/set(BUILD_SHARED_LIBS ON)/set(BUILD_SHARED_LIBS OFF)/' "$CSS"
    grep -n BUILD_SHARED_LIBS "$CSS" || true
fi
stage "Stage B2: cross Swift frontend libraries (arm64 iPhoneOS)"
# Bootstrapping: Swift-in-Swift modules are cross-compiled by a host
# swiftc. HOSTTOOLS needs the Xcode Swift to match the checkout;
# BOOTSTRAPPING-WITH-HOSTLIBS is the safe macOS default when it does
# not. CMake variable is BOOTSTRAPPING_MODE (uppercase values), not
# SWIFT_BOOTSTRAPPING_MODE. Override with PF_BOOTSTRAPPING_MODE.
if [ -n "${PF_BOOTSTRAPPING_MODE:-}" ]; then
    BOOTSTRAPPING_MODE="$PF_BOOTSTRAPPING_MODE"
elif echo "$SWIFTC_VERSION" | grep -q "Swift version $(echo "${SWIFT_REF#release/}" | sed 's/\.x$//')"; then
    BOOTSTRAPPING_MODE="HOSTTOOLS"
else
    BOOTSTRAPPING_MODE="BOOTSTRAPPING-WITH-HOSTLIBS"
fi
echo "BOOTSTRAPPING_MODE=$BOOTSTRAPPING_MODE (host swiftc: $SWIFTC_VERSION)"
# TODO(ci-iteration): this configure is the fragile part. Swift's CMake
# assumes a runnable host in places; expect to disable features via
# options/patches as errors name them. No stdlib (SDK bundle supplies
# it), no SourceKit/SwiftPM/REPL/tests/swift-driver (plan §2.5).
# NOTE: SWIFT_BUILD_STDLIB / SWIFT_BUILD_SDK_OVERLAY are derived
# variables, not options; the real switches are the DYNAMIC/STATIC
# pairs below. String-processing source var is
# EXPERIMENTAL_STRING_PROCESSING_SOURCE_DIR (no SWIFT_PATH_TO_ prefix).
# SwiftScan configure hard-fails when no early SwiftDriver build exists
# (we call performFrontend in-process; no driver/symlinks needed).
# Downgrade that one fatal to a status message in the cloned tree.
SWIFTSCAN_CMAKE="$(grep -rl "early SwiftDriver build found" "$SRC/swift" --include='CMakeLists.txt' | head -1)"
echo "SwiftScan cmake: ${SWIFTSCAN_CMAKE:-NOT FOUND}"
[ -n "$SWIFTSCAN_CMAKE" ] || die "SwiftScan CMakeLists not found under $SRC/swift"
grep -n -B3 -A3 "early SwiftDriver" "$SWIFTSCAN_CMAKE" || true
python3 - "$SWIFTSCAN_CMAKE" <<'PYEOF'
import re, sys
p = sys.argv[1]
s = open(p).read()
s2 = re.sub(r'message\(FATAL_ERROR([^)]*early SwiftDriver)',
            r'message(STATUS\1', s)
print("SwiftScan fatal downgraded:", s != s2)
open(p, 'w').write(s2)
PYEOF

echo "cmark install tree before Swift configure:"
find "$CMARK_INSTALL" | sort | head -50
CMARK_CONFIG_DIR="$(dirname "$(find "$CMARK_INSTALL" -name 'cmark-gfm-config.cmake' -o -name 'cmark-gfmConfig.cmake' | head -1)")"
[ -n "$CMARK_CONFIG_DIR" ] && [ "$CMARK_CONFIG_DIR" != "." ] \
    || die "cmark-gfm cmake config not found under $CMARK_INSTALL"
echo "cmark-gfm_DIR=$CMARK_CONFIG_DIR"
cmake -S "$SRC/swift" -B "$WORK/build-swift-ios" -G Ninja \
    "${CROSS_CMAKE[@]}" \
    -DCMAKE_Swift_COMPILER="$SWIFTC_PATH" \
    -DCMAKE_Swift_COMPILER_TARGET="arm64-apple-ios${DEPLOYMENT_TARGET}" \
    -DCMAKE_PREFIX_PATH="$CMARK_INSTALL" \
    -Dcmark-gfm_DIR="$CMARK_CONFIG_DIR" \
    -DSWIFT_PATH_TO_CMARK_BUILD="$WORK/build-cmark-ios" \
    -DCMAKE_FIND_ROOT_PATH="$CMARK_INSTALL" \
    -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH \
    -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH \
    -DSWIFT_ENABLE_DISPATCH=OFF \
    -DUUID_LIBRARY="$SDK_PATH/usr/lib/libSystem.tbd" \
    -DCMARK_TESTS=OFF \
    -DLLVM_DIR="$WORK/build-llvm-ios/lib/cmake/llvm" \
    -DClang_DIR="$WORK/build-llvm-ios/lib/cmake/clang" \
    -DSWIFT_PATH_TO_LLVM_SOURCE="$SRC/llvm-project" \
    -DSWIFT_PATH_TO_LLVM_BUILD="$WORK/build-llvm-ios" \
    -DSWIFT_PATH_TO_SWIFT_SYNTAX_SOURCE="$SRC/swift-syntax" \
    -DSWIFT_PATH_TO_STRING_PROCESSING_SOURCE="$SRC/swift-experimental-string-processing" \
    -DSWIFT_BUILD_REGEX_PARSER_IN_COMPILER=ON \
    -DSWIFT_DARWIN_DEPLOYMENT_VERSION_IOS="$DEPLOYMENT_TARGET" \
    -DSWIFT_DEPLOYMENT_VERSION_IOS="$DEPLOYMENT_TARGET" \
    -DSWIFT_HOST_VARIANT_SDK=IOS \
    -DSWIFT_HOST_VARIANT_ARCH=arm64 \
    -DBOOTSTRAPPING_MODE="$BOOTSTRAPPING_MODE" \
    -DSWIFT_NATIVE_SWIFT_TOOLS_PATH="$(dirname "$SWIFTC_PATH")" \
    -DSWIFT_NATIVE_LLVM_TOOLS_PATH="$HOST_BIN" \
    -DSWIFT_NATIVE_CLANG_TOOLS_PATH="$HOST_BIN" \
    -DSWIFT_BUILD_DYNAMIC_STDLIB=OFF \
    -DSWIFT_BUILD_STATIC_STDLIB=OFF \
    -DSWIFT_BUILD_DYNAMIC_SDK_OVERLAY=OFF \
    -DSWIFT_BUILD_STATIC_SDK_OVERLAY=OFF \
    -DSWIFT_INCLUDE_TESTS=OFF \
    -DSWIFT_INCLUDE_TEST_BINARIES=OFF \
    -DSWIFT_INCLUDE_DOCS=OFF \
    -DSWIFT_BUILD_SOURCEKIT=OFF \
    -DSWIFT_BUILD_SWIFT_SYNTAX=ON \
    -DSWIFT_ENABLE_EXPERIMENTAL_STRING_PROCESSING=ON \
    -DLLVM_TABLEGEN="$HOST_BIN/llvm-tblgen" \
    -DCLANG_TABLEGEN="$HOST_BIN/clang-tblgen" \
    -DBUILD_SHARED_LIBS=OFF
echo "swift configure done; cache spot-checks:"
grep -E '^(BOOTSTRAPPING_MODE|SWIFT_HOST_VARIANT_SDK|CMARK_TESTS):' \
    "$WORK/build-swift-ios/CMakeCache.txt" || true
# Take the closure Ninja computes from swiftFrontendTool rather than a
# hand list that rots (plan §2.2). Building the tool target also links an
# iOS swift-frontend executable we never run; if that link is the thing
# that fails, switch to the library targets it depends on.
cmake --build "$WORK/build-swift-ios" -j "$JOBS" --target swiftFrontendTool swiftDependencyScan
echo "swift archives (excluding host bootstrapping dirs):"
find "$WORK/build-swift-ios/lib" -name '*.a' \
    -not -path '*/bootstrapping*' | sort

stage "merge static archives into libPocketForgeToolchain.a (llvm-ar MRI)"
# Do NOT use libtool -static: it de-duplicates members by name and
# silently drops objects (plan §2.3). Exclude host bootstrapping
# archives (macOS objects) and test archives from the iOS merge.
TOOLCHAIN_OUT="$WORK/toolchain-out"
mkdir -p "$TOOLCHAIN_OUT/include-generated" "$TOOLCHAIN_OUT/include"
ARCHIVE_LIST="$WORK/archives.txt"
{
    find "$WORK/build-llvm-ios" -name '*.a' -not -path '*/CMakeFiles/*'
    find "$CMARK_INSTALL/lib" -name '*.a' 2>/dev/null || true
    find "$WORK/build-swift-ios" -name '*.a' \
        -not -path '*/bootstrapping*'
} | grep -v -i 'test' | sort -u > "$ARCHIVE_LIST"
echo "all swift dylibs (should be none needed):"
find "$WORK/build-swift-ios" -name '*.dylib' | head -30
echo "archives to merge ($(wc -l < "$ARCHIVE_LIST" | tr -d ' ')):"
cat "$ARCHIVE_LIST"
[ -s "$ARCHIVE_LIST" ] || die "no archives found to merge"
MRI="$WORK/merge.mri"
{
    echo "CREATE $TOOLCHAIN_OUT/libPocketForgeToolchain.a"
    while read -r archive; do echo "ADDLIB $archive"; done < "$ARCHIVE_LIST"
    echo "SAVE"
    echo "END"
} > "$MRI"
INPUT_MEMBERS=0
while read -r archive; do
    n="$("$HOST_BIN/llvm-ar" t "$archive" | wc -l | tr -d ' ')"
    INPUT_MEMBERS=$((INPUT_MEMBERS + n))
done < "$ARCHIVE_LIST"
rm -f "$TOOLCHAIN_OUT/libPocketForgeToolchain.a"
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
for gen in "$WORK/build-llvm-ios/include" \
           "$WORK/build-llvm-ios/tools/clang/include" \
           "$WORK/build-llvm-ios/tools/lld/include" \
           "$WORK/build-swift-ios/include"; do
    if [ -d "$gen" ]; then
        cp -R "$gen/." "$TOOLCHAIN_OUT/include-generated/"
    else
        echo "WARN: generated include dir missing: $gen"
    fi
done
for src in "$SRC/llvm-project/llvm/include" \
           "$SRC/llvm-project/clang/include" \
           "$SRC/llvm-project/lld/include" \
           "$SRC/swift/include" \
           "$CMARK_INSTALL/include"; do
    if [ -d "$src" ]; then
        cp -R "$src/." "$TOOLCHAIN_OUT/include/"
    else
        echo "WARN: header source dir missing: $src"
    fi
done
# Swift shims headers live outside swift/include in the source tree.
if [ -d "$SRC/swift/stdlib/public/SwiftShims/swift/shims" ]; then
    mkdir -p "$TOOLCHAIN_OUT/include/swift/shims"
    cp -R "$SRC/swift/stdlib/public/SwiftShims/swift/shims/." \
        "$TOOLCHAIN_OUT/include/swift/shims/"
else
    echo "WARN: SwiftShims headers missing"
fi
echo "staged headers: generated=$(find "$TOOLCHAIN_OUT/include-generated" -type f | wc -l | tr -d ' ') source=$(find "$TOOLCHAIN_OUT/include" -type f | wc -l | tr -d ' ')"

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
cmark_commit=$CMARK_COMMIT
cmark_ref=$CMARK_REF
swift_syntax_commit=$SYNTAX_COMMIT
swift_syntax_ref=$SWIFT_SYNTAX_REF
string_processing_commit=$STRING_PROC_COMMIT
string_processing_ref=$STRING_PROCESSING_REF
bootstrapping_mode=$BOOTSTRAPPING_MODE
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
echo "NOTE: bundle swift-version=${PF_SWIFT_VERSION:-6.2} vs runner swiftc: $SWIFTC_VERSION"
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
