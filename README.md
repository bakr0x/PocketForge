# PocketForge

**A fully on-device iOS builder.** You give PocketForge your code — a zip, a
folder, or pasted source files — and it compiles that code entirely on the
iPhone and hands you back an **unsigned `.ipa`**. You sign and install it
yourself, your own way.

No Mac. No cloud. No uploading your code anywhere. No certificate needed to
build.

Target: iPhone 17 / iOS 27, SwiftUI.

## Vision

Existing on-device IDEs (e.g. Nyxian) prove that a real compiler toolchain can
live inside a sideloaded iOS app. But they are built around *running* the
result on the device, which forces them to demand your developer certificate,
sign every binary they produce, and maintain a userspace microkernel just to
execute guest processes inside the sandbox.

PocketForge takes the opposite trade:

- **Build, don't run.** The output is an unsigned IPA file, not a running
  process. Compilation is ahead-of-time work done by libraries linked into
  PocketForge itself — no guest process execution, no JIT, no microkernel.
- **Unsigned by design.** Because the IPA is never executed by PocketForge,
  nothing in the pipeline needs a signing identity. Signing is the user's
  step, done afterwards with whatever method they already trust.
- **Offline by construction.** The toolchain ships inside the app; the
  pruned SDK bundle is downloaded once on first launch
  (see `docs/SDK_BUNDLE.md`). After that, PocketForge needs no network
  at all, and your source code never leaves the device.
- **Simple surface.** Import → detect → build → export IPA. Not a full IDE:
  no editor wars, no project-format lock-in. Bring code from wherever you
  wrote it.

## Constraints (non-negotiable)

1. **Fully on-device.** Compilation and packaging happen on the iPhone.
   No cloud builders, no remote Macs, no code upload — ever.
2. **Unsigned output.** The produced `.ipa` contains an unsigned (or
   ad-hoc placeholder) executable, ready to be re-signed by the user.
3. **No certificate required to build.** PocketForge itself is signed once
   by the user when they install it; building projects needs no cert,
   no provisioning profile, no Apple ID.
4. **Original code.** PocketForge is written from scratch. It may use
   upstream open-source toolchain components (LLVM/Clang, LLD, Swift) under
   their own licenses, but no code is copied from other on-device IDEs.
5. **Honest limits.** Anything the on-device toolchain cannot do yet
   (Metal shader compilation, asset catalogs, storyboards, Swift macros,
   arbitrary SPM resolution) is surfaced as a clear diagnostic, with a
   documented workaround where one exists — never silently faked.

## Architecture overview

```
Import ──► Detect ──► Plan ──► Compile (in-process toolchain) ──► Package ──► .ipa
  │           │          │                  │                          │
 zip /     loose files  ordered        clang / swiftc            Payload/<App>.app
 folder /  Xcode proj   build steps    as linked libraries       zipped, unsigned
 paste     SPM package  + flags        (no subprocesses)
```

Modules (see `docs/ARCHITECTURE.md` for detail):

| Module | Responsibility |
| --- | --- |
| `Importer` | Bring zip/folder/pasted files into the app sandbox |
| `ProjectDetector` | Classify the import: loose sources, Xcode project, SPM package |
| `BuildPlanner` | Turn a detected project into an ordered list of build steps |
| `Toolchain` | Protocol for in-process compilers (Clang/LLD, Swift) |
| `Packager` | Assemble `Payload/<App>.app`, generate `Info.plist`, zip to `.ipa` |
| `Diagnostics` | Structured errors/warnings and the build log |

## Roadmap

### Phase 0 — Import, detection, packaging (this skeleton)
- Import zip / folder / pasted files into the sandbox.
- Detect project kind and source languages.
- Generate `Info.plist`, assemble `Payload/<App>.app`, zip into an unsigned
  `.ipa` (packaging logic prototyped and tested in `prototype/`).
- Build log + diagnostics UI.

### Phase 1 — C / Objective-C / C++ via embedded Clang + LLD
- Link LLVM/Clang and LLD as static libraries; invoke the compiler driver
  in-process (no `exec`, no subprocesses — iOS forbids them anyway).
- Bundle a minimal iOS SDK surface: headers + `.tbd` stubs for system
  frameworks, so linking against UIKit/Foundation works offline.
- Produce a real arm64 Mach-O executable, place it in the `.app`, package.

### Phase 2 — Swift
- Embed the Swift compiler frontend/driver in-process the same way.
- Support mixed Swift + ObjC bridging, SwiftUI/UIKit apps written
  programmatically (no storyboards).
- Precompiled standard-library modules shipped in the app bundle.

### Phase 3 — The hard edges
- **Metal shim:** no Apple Metal shader compiler on device, so `.metal`
  sources are compiled at app runtime via `MTLDevice.makeLibrary(source:)`
  through a small injected helper, or precompiled `.metallib` files are
  passed through untouched.
- **Assets:** pass through loose assets; compile simple asset catalogs
  (app icon / image sets) with a minimal in-house `actool` replacement.
- **SPM vendored deps:** support dependencies already vendored in the
  project folder (no network resolution); build them as static libraries
  and link them in.
- Entitlements file passthrough so the user's signing step can apply them.

## Repository layout

```
pocketforge/
├── README.md                  ← this file
├── docs/
│   └── ARCHITECTURE.md        ← module design and rationale
├── PocketForge/               ← SwiftUI app skeleton
│   ├── PocketForgeApp.swift
│   ├── Views/                 ← Import / Project / Build log / Output
│   └── Core/                  ← Importer, Detector, Planner, Toolchain, Packager
└── prototype/                 ← runnable Python prototype of detect+package
    └── pocketforge_prototype.py
```

## Status

Skeleton. The Swift code defines the real types, protocols, and UI flow with
stub toolchain implementations; the Python prototype implements and tests the
detection + packaging logic end-to-end. The embedded compiler toolchain
(Phase 1) is the next milestone.
