#!/usr/bin/env python3
"""Generate ForgeSpike.xcodeproj/project.pbxproj deterministically.

Why a generator instead of a hand-maintained pbxproj: the file list is
the source of truth here, object IDs are derived from paths (stable
diffs), and the script refuses to emit a project referencing files that
do not exist. Run from the repo root:

    python3 ci/generate_project.py

The generated project is committed; CI regenerates it before building so
the two can never drift.
"""
import hashlib
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

SOURCES = [
    "ForgeSpike/ForgeSpikeApp.swift",
    "ForgeSpike/SpikeView.swift",
    "ForgeSpike/SpikeRunner.swift",
    "ForgeSpike/Bridge/ForgeBridge.mm",
    # Reused PocketForge core (real SDK flow + packager, plan §3):
    "PocketForge/Core/Models.swift",
    "PocketForge/Core/Diagnostics.swift",
    "PocketForge/Core/Packager.swift",
    "PocketForge/Core/SDKManager.swift",
    "PocketForge/Views/SDKSetupView.swift",
]
HEADERS = [
    "ForgeSpike/Bridge/ForgeBridge.h",
    "ForgeSpike/ForgeSpike-Bridging-Header.h",
    "ForgeSpike/Info.plist",
]
RESOURCES = [
    "ForgeSpike/HelloSources/Smoke.c.txt",
    "ForgeSpike/HelloSources/Trivial.swift.txt",
    "ForgeSpike/HelloSources/HelloForgeApp.swift.txt",
    "ForgeSpike/HelloSources/ContentView.swift.txt",
    "ForgeSpike/HelloSources/Broken.swift.txt",
]

FILE_TYPES = {
    ".swift": "sourcecode.swift",
    ".mm": "sourcecode.cpp.objcpp",
    ".h": "sourcecode.c.h",
    ".plist": "text.plist.xml",
    ".txt": "text",
}


def oid(kind: str, name: str) -> str:
    return hashlib.md5(f"{kind}:{name}".encode()).hexdigest()[:24].upper()


def main() -> int:
    missing = [p for p in SOURCES + HEADERS + RESOURCES
               if not (ROOT / p).exists()]
    if missing:
        print("missing files, refusing to generate:", *missing, sep="\n  ",
              file=sys.stderr)
        return 1

    objects = []

    def add(text: str) -> None:
        objects.append(text)

    def file_ref(path: str) -> str:
        ext = "." + path.rsplit(".", 1)[-1]
        return (f'\t\t{oid("fileref", path)} /* {path} */ = '
                f'{{isa = PBXFileReference; '
                f'lastKnownFileType = {FILE_TYPES[ext]}; '
                f'path = {path}; sourceTree = "<group>"; }};')

    def build_file(path: str) -> str:
        return (f'\t\t{oid("buildfile", path)} /* {path} */ = '
                f'{{isa = PBXBuildFile; '
                f'fileRef = {oid("fileref", path)} /* {path} */; }};')

    for path in SOURCES + HEADERS + RESOURCES:
        add(file_ref(path))
    for path in SOURCES + RESOURCES:
        add(build_file(path))

    app_ref = oid("fileref", "ForgeSpike.app")
    add(f'\t\t{app_ref} /* ForgeSpike.app */ = {{isa = PBXFileReference; '
        f'explicitFileType = wrapper.application; includeInIndex = 0; '
        f'path = ForgeSpike.app; sourceTree = BUILT_PRODUCTS_DIR; }};')

    def phase(kind: str, paths: list) -> str:
        files = ",\n".join(
            f'\t\t\t\t{oid("buildfile", p)} /* {p} */' for p in paths)
        return (f'\t\t{oid("phase", kind)} /* {kind} */ = {{\n'
                f'\t\t\tisa = PBX{kind}BuildPhase;\n'
                f'\t\t\tbuildActionMask = 2147483647;\n'
                f'\t\t\tfiles = (\n{files},\n\t\t\t);\n'
                f'\t\t\trunOnlyForDeploymentPostprocessing = 0;\n\t\t}};')

    add(phase("Sources", SOURCES))
    add(phase("Resources", RESOURCES))
    add(phase("Frameworks", []))

    children = ",\n".join(
        f'\t\t\t\t{oid("fileref", p)} /* {p} */'
        for p in SOURCES + HEADERS + RESOURCES)
    main_group = oid("group", "main")
    add(f'''\t\t{main_group} = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{children},
\t\t\t\t{app_ref} /* ForgeSpike.app */,
\t\t\t);
\t\t\tsourceTree = "<group>";
\t\t}};''')

    target = oid("target", "ForgeSpike")
    target_configs = oid("configlist", "target")
    project_configs = oid("configlist", "project")
    add(f'''\t\t{target} /* ForgeSpike */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {target_configs};
\t\t\tbuildPhases = (
\t\t\t\t{oid("phase", "Sources")} /* Sources */,
\t\t\t\t{oid("phase", "Frameworks")} /* Frameworks */,
\t\t\t\t{oid("phase", "Resources")} /* Resources */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = ForgeSpike;
\t\t\tproductName = ForgeSpike;
\t\t\tproductReference = {app_ref} /* ForgeSpike.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t}};''')

    project = oid("project", "ForgeSpike")
    add(f'''\t\t{project} /* Project object */ = {{
\t\t\tisa = PBXProject;
\t\t\tattributes = {{
\t\t\t\tBuildIndependentTargetsInParallel = 1;
\t\t\t\tLastSwiftUpdateCheck = 1600;
\t\t\t\tLastUpgradeCheck = 1600;
\t\t\t}};
\t\t\tbuildConfigurationList = {project_configs};
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = en;
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\ten,
\t\t\t\tBase,
\t\t\t);
\t\t\tmainGroup = {main_group};
\t\t\tproductRefGroup = {main_group};
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t{target} /* ForgeSpike */,
\t\t\t);
\t\t}};''')

    common = """\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_CXX_LANGUAGE_STANDARD = "gnu++17";
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCLANG_ENABLE_OBJC_ARC = YES;
\t\t\t\tCOPY_PHASE_STRIP = NO;
\t\t\t\tDEBUG_INFORMATION_FORMAT = dwarf;
\t\t\t\tENABLE_BITCODE = NO;
\t\t\t\tGCC_C_LANGUAGE_STANDARD = gnu11;
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 17.0;
\t\t\t\tMTL_ENABLE_DEBUG_INFO = NO;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";"""

    for name in ("Debug", "Release"):
        add(f'''\t\t{oid("config", "project-" + name)} /* {name} */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
{common}
\t\t\t}};
\t\t\tname = {name};
\t\t}};''')
        # PF_TOOLCHAIN_DIR is empty for UI-only builds; ci/package_ipa.sh
        # sets it (plus FORGE_TOOLCHAIN_AVAILABLE + force_load) when the
        # toolchain tarball is present. Header roots: include-generated
        # BEFORE include (swift/bridging collision, plan §2.4).
        add(f'''\t\t{oid("config", "target-" + name)} /* {name} */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
{common}
\t\t\t\tARCHS = arm64;
\t\t\t\tCODE_SIGNING_ALLOWED = NO;
\t\t\t\tCODE_SIGNING_REQUIRED = NO;
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tHEADER_SEARCH_PATHS = "$(inherited) $(SRCROOT)/ForgeSpike $(PF_TOOLCHAIN_DIR)/include-generated $(PF_TOOLCHAIN_DIR)/include";
\t\t\t\tINFOPLIST_FILE = ForgeSpike/Info.plist;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = "@executable_path/Frameworks";
\t\t\t\tONLY_ACTIVE_ARCH = NO;
\t\t\t\tPF_TOOLCHAIN_DIR = "";
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.pocketforge.forgespike;
\t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
\t\t\t\tSWIFT_OBJC_BRIDGING_HEADER = ForgeSpike/ForgeSpike-Bridging-Header.h;
\t\t\t\tVALID_ARCHS = arm64;
\t\t\t}};
\t\t\tname = {name};
\t\t}};''')

    for kind, lst in (("project", project_configs),
                      ("target", target_configs)):
        add(f'''\t\t{lst} = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{oid("config", kind + "-Debug")} /* Debug */,
\t\t\t\t{oid("config", kind + "-Release")} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};''')

    body = "\n".join(objects)
    pbxproj = f"""// !$*UTF8*$!
{{
\tarchiveVersion = 1;
\tclasses = {{
\t}};
\tobjectVersion = 56;
\tobjects = {{
{body}
\t}};
\trootObject = {project} /* Project object */;
}}
"""
    out = ROOT / "ForgeSpike.xcodeproj" / "project.pbxproj"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(pbxproj)
    print(f"wrote {out.relative_to(ROOT)} "
          f"({len(SOURCES)} sources, {len(RESOURCES)} resources)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
