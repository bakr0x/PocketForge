#!/usr/bin/env python3
"""Build a pruned PocketForge SDK bundle from a local iPhoneOS SDK directory.

Implements docs/SDK_BUNDLE.md: allowlist pruning, manifest.json with
per-file SHA-256, deterministic .tar.gz, and a sidecar manifest carrying
the archive size/hash for the app's download descriptor.

Usage:
    python3 make_sdk_bundle.py /path/to/iPhoneOS27.0.sdk \
        --sdk-version 27.0 --swift-version 6.2 --llvm-version 21 \
        --bundle-version 1 --min-app-version 1.0 \
        -o pocketforge-sdk-27.0-1.tar.gz

    python3 make_sdk_bundle.py --self-test
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
import sys
import tarfile
import tempfile
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath

MANIFEST_NAME = "manifest.json"
FORMAT_VERSION = 1


# --------------------------------------------------------------------------
# Pruning rules (docs/SDK_BUNDLE.md sections 2-3). Allowlist: anything not
# explicitly kept is dropped.
# --------------------------------------------------------------------------

def keep_file(rel: PurePosixPath) -> bool:
    """Decide whether SDK-relative path `rel` belongs in the bundle."""
    parts = rel.parts
    name = rel.name
    suffix = rel.suffix.lower()

    # Never ship real binaries, docs, or debug payloads, wherever they hide.
    if suffix in {".dylib", ".docc", ".md", ".html", ".htm", ".strings",
                  ".nib", ".storyboardc", ".dsym", ".bcsymbolmap", ".1",
                  ".3", ".7"}:
        return False
    if any("simulator" in p.lower() for p in parts):
        return False

    # SDK identity files at the root.
    if len(parts) == 1 and name in {"SDKSettings.plist", "SDKSettings.json"}:
        return True

    # Public frameworks: headers, module maps / Swift interfaces, .tbd stub.
    # System/Library/Frameworks/<Name>.framework/...
    if parts[:3] == ("System", "Library", "Frameworks") and len(parts) >= 5:
        if not parts[3].endswith(".framework"):
            return False
        inner = parts[4:]
        if inner[0] == "Headers":
            # Some framework headers are extensionless; keep those too.
            return suffix in {".h", ".hpp", ".hh", ".def", ".modulemap", ""} \
                or name == "module.modulemap"
        if inner[0] == "Modules":
            return suffix in {".modulemap", ".swiftinterface",
                              ".swiftmodule", ".swiftdoc", ".json"} \
                or name == "module.modulemap"
        # Framework root: only the link stub.
        return len(inner) == 1 and suffix == ".tbd"

    # PrivateFrameworks, Developer/, everything else under System/: dropped.
    if parts and parts[0] in {"System", "Developer"}:
        return False

    # usr/include/** — C/C++ headers and module maps. libc++ headers under
    # usr/include/c++/ are extensionless (<vector>, <string>, ...).
    if parts[:2] == ("usr", "include"):
        if parts[2:3] == ("c++",):
            return True
        return suffix in {".h", ".hpp", ".hh", ".def", ".modulemap",
                          ".apinotes"} or name == "module.modulemap"

    # usr/lib/...
    if parts[:2] == ("usr", "lib") and len(parts) >= 3:
        # Top-level link stubs: libSystem.tbd, libc++.tbd, ...
        if len(parts) == 3:
            return suffix == ".tbd"
        area = parts[2]
        if area in {"swift", "swift_static"}:
            if parts[3:4] == ("shims",):
                return True
            return suffix in {".tbd", ".swiftinterface", ".swiftmodule",
                              ".swiftdoc", ".a", ".json", ".modulemap"} \
                or name == "module.modulemap"
        if area == "clang":
            # usr/lib/clang/<version>/include/** and .../lib/darwin/*.a
            if len(parts) >= 6 and parts[4] == "include":
                return suffix in {".h", ".hpp", ".modulemap"} \
                    or name == "module.modulemap"
            if len(parts) >= 7 and parts[4:6] == ("lib", "darwin"):
                return suffix == ".a"
            return False
        return False

    # usr/share (man pages, docsets), usr/bin (host tools), anything else.
    return False


# --------------------------------------------------------------------------
# Bundle construction
# --------------------------------------------------------------------------

def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def collect(sdk_root: Path) -> list[dict]:
    """Walk the SDK, apply pruning, return manifest entries (sorted)."""
    entries: list[dict] = []
    for dirpath, dirnames, filenames in os.walk(sdk_root, followlinks=False):
        dirnames.sort()
        # Symlinked directories: record as symlink entries, don't descend.
        for d in list(dirnames):
            full = Path(dirpath) / d
            if full.is_symlink():
                rel = PurePosixPath(full.relative_to(sdk_root).as_posix())
                dirnames.remove(d)
                # Keep dir symlinks only if a file under that prefix would
                # be kept; probe with a representative header name.
                if keep_file(rel / "probe.h") or keep_file(rel / "probe.tbd"):
                    entries.append({
                        "path": str(rel), "type": "symlink",
                        "target": os.readlink(full), "size": 0,
                    })
        for fname in sorted(filenames):
            full = Path(dirpath) / fname
            rel = PurePosixPath(full.relative_to(sdk_root).as_posix())
            if not keep_file(rel):
                continue
            if full.is_symlink():
                entries.append({
                    "path": str(rel), "type": "symlink",
                    "target": os.readlink(full), "size": 0,
                })
            else:
                data = full.read_bytes()
                entries.append({
                    "path": str(rel), "type": "file",
                    "size": len(data), "sha256": sha256_bytes(data),
                    "_data": data,
                })
    entries.sort(key=lambda e: e["path"])
    return entries


def build_manifest(entries: list[dict], meta: dict) -> dict:
    files = []
    for e in entries:
        item = {"path": e["path"], "size": e["size"]}
        if e["type"] == "symlink":
            item["type"] = "symlink"
            item["target"] = e["target"]
        else:
            item["sha256"] = e["sha256"]
        files.append(item)
    return {
        "formatVersion": FORMAT_VERSION,
        "bundleVersion": meta["bundle_version"],
        "sdkVersion": meta["sdk_version"],
        "platform": "iPhoneOS",
        "architecture": "arm64",
        "toolchain": {
            "swiftVersion": meta["swift_version"],
            "llvmVersion": meta["llvm_version"],
            "clangVersion": meta["clang_version"],
        },
        "minAppVersion": meta["min_app_version"],
        "createdAt": meta.get("created_at") or datetime.now(timezone.utc)
            .strftime("%Y-%m-%dT%H:%M:%SZ"),
        "fileCount": len(files),
        "totalBytes": sum(e["size"] for e in entries),
        "files": files,
    }


def write_bundle(entries: list[dict], manifest: dict, out_path: Path) -> dict:
    """Write deterministic .tar.gz + sidecar manifest. Returns sidecar."""
    manifest_bytes = json.dumps(manifest, indent=2, sort_keys=True).encode() + b"\n"

    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as tar:
        def add_bytes(name: str, data: bytes) -> None:
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mtime = 0
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mode = 0o644
            tar.addfile(info, io.BytesIO(data))

        add_bytes(MANIFEST_NAME, manifest_bytes)
        for e in entries:
            if e["type"] == "symlink":
                info = tarfile.TarInfo(e["path"])
                info.type = tarfile.SYMTYPE
                info.linkname = e["target"]
                info.mtime = 0
                info.uid = info.gid = 0
                info.uname = info.gname = ""
                tar.addfile(info)
            else:
                add_bytes(e["path"], e["_data"])

    out_path.parent.mkdir(parents=True, exist_ok=True)
    with open(out_path, "wb") as fh:
        with gzip.GzipFile(filename="", mode="wb", fileobj=fh, mtime=0) as gz:
            gz.write(raw.getvalue())

    archive = out_path.read_bytes()
    sidecar = dict(manifest)
    sidecar["archiveBytes"] = len(archive)
    sidecar["archiveSha256"] = sha256_bytes(archive)
    sidecar_path = out_path.with_name(out_path.name + ".manifest.json")
    sidecar_path.write_text(json.dumps(sidecar, indent=2, sort_keys=True) + "\n")
    return sidecar


def make_bundle(sdk_root: Path, out_path: Path, meta: dict) -> dict:
    if not sdk_root.is_dir():
        raise SystemExit(f"SDK directory not found: {sdk_root}")
    entries = collect(sdk_root)
    if not entries:
        raise SystemExit("Nothing kept after pruning — is this an iPhoneOS SDK?")
    manifest = build_manifest(entries, meta)
    return write_bundle(entries, manifest, out_path)


# --------------------------------------------------------------------------
# Self-test: fake SDK tree -> bundle -> verify pruning + hashes
# --------------------------------------------------------------------------

def self_test() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        sdk = Path(tmp) / "iPhoneOS27.0.sdk"
        files = {
            # Kept
            "SDKSettings.plist": b"<plist/>",
            "System/Library/Frameworks/UIKit.framework/Headers/UIKit.h": b"// UIKit",
            "System/Library/Frameworks/UIKit.framework/Modules/module.modulemap": b"module UIKit {}",
            "System/Library/Frameworks/UIKit.framework/Modules/UIKit.swiftmodule/arm64-apple-ios.swiftinterface": b"// interface",
            "System/Library/Frameworks/UIKit.framework/UIKit.tbd": b"--- !tapi-tbd",
            "usr/include/stdio.h": b"// stdio",
            "usr/include/c++/v1/vector": b"// vector (extensionless libc++)",
            "usr/lib/libSystem.tbd": b"--- !tapi-tbd",
            "usr/lib/swift/arm64-apple-ios.swiftinterface": b"// stdlib",
            "usr/lib/swift_static/libswiftCore.a": b"!<arch>",
            "usr/lib/clang/21/include/stddef.h": b"// stddef",
            "usr/lib/clang/21/lib/darwin/libclang_rt.ios.a": b"!<arch>",
            # Stripped
            "System/Library/PrivateFrameworks/Secret.framework/Headers/Secret.h": b"// private",
            "System/Library/Frameworks/UIKit.framework/UIKit": b"\xcf\xfa\xed\xfe binary",
            "System/Library/Frameworks/UIKit.framework/libUIKit.dylib": b"\xcf\xfa\xed\xfe",
            "usr/share/man/man3/printf.3": b"man page",
            "usr/bin/clang": b"host tool",
            "Developer/Library/thing.txt": b"dev",
            "usr/lib/libSystem.dylib": b"\xcf\xfa\xed\xfe",
            "System/Library/Frameworks/UIKit.framework/Documentation/guide.md": b"docs",
        }
        for rel, data in files.items():
            p = sdk / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(data)
        # A kept symlink (framework header alias).
        link = sdk / "System/Library/Frameworks/UIKit.framework/Headers/UIKitAlias.h"
        os.symlink("UIKit.h", link)

        out = Path(tmp) / "pocketforge-sdk-27.0-1.tar.gz"
        meta = {"bundle_version": 1, "sdk_version": "27.0",
                "swift_version": "6.2", "llvm_version": "21",
                "clang_version": "21", "min_app_version": "1.0",
                "created_at": "2026-12-08T00:00:00Z"}
        sidecar = make_bundle(sdk, out, meta)

        # Reopen the archive and verify against the manifest.
        with tarfile.open(out, "r:gz") as tar:
            names = tar.getnames()
            manifest = json.loads(tar.extractfile(MANIFEST_NAME).read())
            assert manifest["sdkVersion"] == "27.0"
            assert manifest["toolchain"]["swiftVersion"] == "6.2"
            assert manifest["fileCount"] == len(manifest["files"])
            assert manifest["totalBytes"] == sum(
                f["size"] for f in manifest["files"])
            for entry in manifest["files"]:
                assert entry["path"] in names, f"missing {entry['path']}"
                if entry.get("type") == "symlink":
                    member = tar.getmember(entry["path"])
                    assert member.issym() and member.linkname == entry["target"]
                else:
                    data = tar.extractfile(entry["path"]).read()
                    assert len(data) == entry["size"]
                    assert sha256_bytes(data) == entry["sha256"], entry["path"]

        kept = {f["path"] for f in manifest["files"]}
        for expected in [
            "SDKSettings.plist",
            "System/Library/Frameworks/UIKit.framework/Headers/UIKit.h",
            "System/Library/Frameworks/UIKit.framework/UIKit.tbd",
            "usr/include/stdio.h", "usr/lib/libSystem.tbd",
            "usr/lib/swift_static/libswiftCore.a",
            "usr/lib/clang/21/lib/darwin/libclang_rt.ios.a",
        ]:
            assert expected in kept, f"should keep {expected}"
        for banned in kept:
            assert "PrivateFrameworks" not in banned
            assert not banned.endswith((".dylib", ".md", ".3"))
            assert not banned.startswith(("usr/share", "usr/bin", "Developer"))
        assert "usr/include/c++/v1/vector" in kept  # extensionless libc++ kept

        # Sidecar archive hash/size must match the file on disk.
        archive = out.read_bytes()
        assert sidecar["archiveBytes"] == len(archive)
        assert sidecar["archiveSha256"] == sha256_bytes(archive)
        assert (Path(str(out) + ".manifest.json")).exists()

        # Determinism: rebuilding yields identical archive bytes.
        out2 = Path(tmp) / "again.tar.gz"
        make_bundle(sdk, out2, meta)
        assert out2.read_bytes() == archive, "bundle is not deterministic"

        print(f"self-test: kept {manifest['fileCount']} files, "
              f"{manifest['totalBytes']} bytes payload, "
              f"{sidecar['archiveBytes']} bytes archive")
        print("PASS")
        return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("sdk", nargs="?", help="path to iPhoneOS*.sdk directory")
    ap.add_argument("-o", "--output", help="output .tar.gz path")
    ap.add_argument("--sdk-version", default="27.0")
    ap.add_argument("--swift-version", default="unknown")
    ap.add_argument("--llvm-version", default="unknown")
    ap.add_argument("--clang-version", default=None,
                    help="defaults to --llvm-version")
    ap.add_argument("--bundle-version", type=int, default=1)
    ap.add_argument("--min-app-version", default="1.0")
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args(argv)

    if args.self_test:
        return self_test()
    if not args.sdk or not args.output:
        ap.error("sdk path and -o/--output are required (or use --self-test)")

    meta = {"bundle_version": args.bundle_version,
            "sdk_version": args.sdk_version,
            "swift_version": args.swift_version,
            "llvm_version": args.llvm_version,
            "clang_version": args.clang_version or args.llvm_version,
            "min_app_version": args.min_app_version}
    sidecar = make_bundle(Path(args.sdk), Path(args.output), meta)
    print(f"bundle:  {args.output}")
    print(f"files:   {sidecar['fileCount']} "
          f"({sidecar['totalBytes'] / 1e6:.1f} MB payload)")
    print(f"archive: {sidecar['archiveBytes'] / 1e6:.1f} MB")
    print(f"sha256:  {sidecar['archiveSha256']}")
    print(f"sidecar: {args.output}.manifest.json")
    return 0


if __name__ == "__main__":
    sys.exit(main())
