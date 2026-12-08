#!/usr/bin/env python3
"""PocketForge prototype: project detection + unsigned IPA packaging.

Mirrors the Swift Core logic (ProjectDetector + Packager) so the packaging
pipeline can be exercised and tested anywhere, including this Linux box.

Usage:
    pocketforge_prototype.py detect <folder-or-zip>
    pocketforge_prototype.py package <project-dir> --executable <file> \
        --app-name MyApp --bundle-id com.example.myapp --out MyApp.ipa
    pocketforge_prototype.py --self-test
"""

from __future__ import annotations

import argparse
import plistlib
import sys
import tempfile
import zipfile
from dataclasses import dataclass, field
from pathlib import Path

SOURCE_LANGUAGES = {
    ".swift": "swift",
    ".m": "objectiveC",
    ".c": "c",
    ".cpp": "cPlusPlus",
    ".cc": "cPlusPlus",
    ".cxx": "cPlusPlus",
    ".mm": "objectiveCPlusPlus",
    ".metal": "metal",
}
RESOURCE_EXTENSIONS = {
    ".png", ".jpg", ".jpeg", ".pdf", ".json", ".strings", ".metallib",
    ".ttf", ".otf", ".mp3", ".wav", ".mp4", ".mov", ".cube",
}


@dataclass
class DetectedProject:
    kind: str  # looseSources | xcodeProject | spmPackage
    sources_by_language: dict[str, list[str]] = field(default_factory=dict)
    resources: list[str] = field(default_factory=list)
    info_plist: str | None = None
    entitlements: str | None = None
    red_flags: list[str] = field(default_factory=list)

    @property
    def source_count(self) -> int:
        return sum(len(v) for v in self.sources_by_language.values())


def detect_paths(paths: list[str]) -> DetectedProject:
    """Classify a project from a list of relative file paths."""
    result = DetectedProject(kind="looseSources")
    for rel in sorted(paths):
        name = Path(rel).name
        ext = Path(rel).suffix.lower()
        parts = Path(rel).parts
        if any(p.endswith(".xcodeproj") for p in parts):
            result.kind = "xcodeProject"
            continue
        if name == "Package.swift":
            result.kind = "spmPackage"
            continue
        if name == "Info.plist":
            result.info_plist = rel
            continue
        if ext == ".entitlements":
            result.entitlements = rel
            continue
        if ext in (".storyboard", ".xib"):
            result.red_flags.append(f"{name}: storyboards/XIBs need programmatic UI")
            continue
        if any(p.endswith(".xcassets") for p in parts):
            flag = "asset catalogs pass through uncompiled until Phase 3"
            if flag not in result.red_flags:
                result.red_flags.append(flag)
            continue
        language = SOURCE_LANGUAGES.get(ext)
        if language:
            if language == "metal":
                result.red_flags.append(f"{name}: .metal uses the Phase 3 runtime shim")
            result.sources_by_language.setdefault(language, []).append(rel)
        elif ext in RESOURCE_EXTENSIONS:
            result.resources.append(rel)
    if result.source_count == 0:
        result.red_flags.append("ERROR: no compilable source files found")
    return result


def detect(path: Path) -> DetectedProject:
    if path.is_dir():
        paths = [str(p.relative_to(path)) for p in path.rglob("*") if p.is_file()]
    elif zipfile.is_zipfile(path):
        with zipfile.ZipFile(path) as zf:
            paths = [n for n in zf.namelist() if not n.endswith("/")]
    else:
        raise ValueError(f"not a folder or zip: {path}")
    return detect_paths(paths)


def make_info_plist(app_name: str, bundle_id: str, minimum_os: str = "17.0",
                    existing: dict | None = None) -> dict:
    plist = {
        "CFBundleName": app_name,
        "CFBundleDisplayName": app_name,
        "CFBundleExecutable": app_name,
        "CFBundleIdentifier": bundle_id,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "LSRequiresIPhoneOS": True,
        "MinimumOSVersion": minimum_os,
        "UIDeviceFamily": [1, 2],
        "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"],
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False},
    }
    if existing:
        plist.update(existing)
        plist["CFBundleExecutable"] = app_name
        plist["CFBundleIdentifier"] = bundle_id
    return plist


def package_ipa(executable: Path, app_name: str, bundle_id: str, out_ipa: Path,
                resources: list[Path] | None = None,
                existing_info_plist: Path | None = None,
                minimum_os: str = "17.0") -> Path:
    """Assemble Payload/<App>.app and zip it into an unsigned .ipa."""
    existing = None
    if existing_info_plist and existing_info_plist.exists():
        existing = plistlib.loads(existing_info_plist.read_bytes())
    plist_bytes = plistlib.dumps(
        make_info_plist(app_name, bundle_id, minimum_os, existing), fmt=plistlib.FMT_XML)

    app_prefix = f"Payload/{app_name}.app"
    out_ipa.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(out_ipa, "w", zipfile.ZIP_DEFLATED) as zf:
        # Executable, deliberately unsigned: the user signs it themselves.
        zf.write(executable, f"{app_prefix}/{app_name}")
        zf.writestr(f"{app_prefix}/Info.plist", plist_bytes)
        for resource in resources or []:
            zf.write(resource, f"{app_prefix}/{resource.name}")
    return out_ipa


def self_test() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        project = root / "HelloForge"
        (project / "Assets.xcassets" / "AppIcon.appiconset").mkdir(parents=True)
        (project / "ContentView.swift").write_text(
            "import SwiftUI\nstruct ContentView: View { var body: some View { Text(\"hi\") } }\n")
        (project / "Helper.m").write_text("#import <Foundation/Foundation.h>\n")
        (project / "Shaders.metal").write_text("kernel void noop() {}\n")
        (project / "logo.png").write_bytes(b"\x89PNG\r\n\x1a\nfake")
        (project / "Assets.xcassets" / "AppIcon.appiconset" / "Contents.json").write_text("{}")

        # 1. Detection from a folder.
        detected = detect(project)
        assert detected.kind == "looseSources", detected
        assert detected.sources_by_language["swift"] == ["ContentView.swift"]
        assert detected.sources_by_language["objectiveC"] == ["Helper.m"]
        assert detected.resources == ["logo.png"]
        assert any("metal" in f for f in detected.red_flags)
        assert any("asset catalog" in f for f in detected.red_flags)
        print(f"detect(folder): kind={detected.kind} sources={detected.source_count} "
              f"resources={len(detected.resources)} red_flags={len(detected.red_flags)}")

        # 2. Detection from a zip of the same project.
        archive = root / "HelloForge.zip"
        with zipfile.ZipFile(archive, "w") as zf:
            for p in project.rglob("*"):
                if p.is_file():
                    zf.write(p, p.relative_to(project))
        detected_zip = detect(archive)
        assert detected_zip.kind == detected.kind
        assert detected_zip.source_count == detected.source_count
        print(f"detect(zip):    kind={detected_zip.kind} sources={detected_zip.source_count}")

        # 3. Xcode project / SPM classification.
        assert detect_paths(["App.xcodeproj/project.pbxproj", "main.swift"]).kind == "xcodeProject"
        assert detect_paths(["Package.swift", "Sources/App/main.swift"]).kind == "spmPackage"
        print("detect(kinds):  xcodeProject + spmPackage classified correctly")

        # 4. Package a fake .app payload into an IPA and verify structure.
        fake_executable = root / "HelloForge.bin"
        fake_executable.write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 60)  # Mach-O 64 magic + padding
        ipa = package_ipa(fake_executable, "HelloForge", "com.example.helloforge",
                          root / "HelloForge.ipa",
                          resources=[project / "logo.png"])
        with zipfile.ZipFile(ipa) as zf:
            names = zf.namelist()
            print("ipa contents:")
            for info in zf.infolist():
                print(f"  {info.filename}  ({info.file_size} bytes)")
            assert "Payload/HelloForge.app/HelloForge" in names
            assert "Payload/HelloForge.app/Info.plist" in names
            assert "Payload/HelloForge.app/logo.png" in names
            assert zf.testzip() is None
            plist = plistlib.loads(zf.read("Payload/HelloForge.app/Info.plist"))
            assert plist["CFBundleExecutable"] == "HelloForge"
            assert plist["CFBundleIdentifier"] == "com.example.helloforge"
            assert plist["MinimumOSVersion"] == "17.0"
            # Unsigned: no code-signature directory was added.
            assert not any("_CodeSignature" in n for n in names)

    print("PASS")
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    sub = parser.add_subparsers(dest="command")

    p_detect = sub.add_parser("detect")
    p_detect.add_argument("path", type=Path)

    p_package = sub.add_parser("package")
    p_package.add_argument("project", type=Path)
    p_package.add_argument("--executable", type=Path, required=True)
    p_package.add_argument("--app-name", required=True)
    p_package.add_argument("--bundle-id", required=True)
    p_package.add_argument("--out", type=Path, required=True)

    args = parser.parse_args(argv)
    if args.self_test:
        return self_test()
    if args.command == "detect":
        d = detect(args.path)
        print(f"kind={d.kind} sources={d.source_count} resources={len(d.resources)}")
        for language, files in sorted(d.sources_by_language.items()):
            print(f"  {language}: {', '.join(files)}")
        for flag in d.red_flags:
            print(f"  ! {flag}")
        return 0
    if args.command == "package":
        d = detect(args.project)
        resources = [args.project / r for r in d.resources]
        existing = args.project / d.info_plist if d.info_plist else None
        out = package_ipa(args.executable, args.app_name, args.bundle_id,
                          args.out, resources, existing)
        print(f"wrote unsigned IPA: {out}")
        return 0
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
