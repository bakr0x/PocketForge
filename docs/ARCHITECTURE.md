# PocketForge Architecture

PocketForge compiles iOS projects entirely on the iPhone and emits an
**unsigned `.ipa`**. This document describes the module breakdown, the
in-process toolchain design, and why unsigned output removes the certificate
requirement that on-device IDEs like Nyxian carry.

## Design principles

1. **Build, don't run.** PocketForge never executes the code it compiles.
   That single decision deletes most of the hard machinery other on-device
   tools need (see "Why unsigned output changes everything" below).
2. **In-process everything.** iOS apps cannot spawn subprocesses. The
   compiler and linker are therefore linked into PocketForge as libraries
   and called as functions, on background threads, with all file I/O going
   through the app sandbox.
3. **Offline and private.** The toolchain ships inside the app; the SDK
   bundle is downloaded once on first launch (`docs/SDK_BUNDLE.md`,
   `Core/SDKManager.swift`), then installed in the app container.
   No network calls in the build path; source code never leaves the device.
4. **Fail loudly, specifically.** Every unsupported construct produces a
   structured diagnostic naming the file and the reason.

## Module breakdown

### Importer (`Core/Importer.swift`)
Brings user code into PocketForge's sandbox and normalizes it to a plain
directory tree the rest of the pipeline can treat uniformly.

- Inputs: `.zip` archive (Files / share sheet), a folder
  (security-scoped bookmark), or pasted source files (name + text).
- Copies into `Documents/Projects/<uuid>/`, stripping `__MACOSX` and other
  archive noise, and refusing path traversal (`../`) entries.
- Output: `ImportedProject { rootURL, displayName, importedAt }`.

### ProjectDetector (`Core/ProjectDetector.swift`)
Classifies an imported tree so the planner knows what it's dealing with.

Detected kinds (`ProjectKind`):
- `.looseSources` — a pile of `.swift` / `.m` / `.c` / `.cpp` files, no
  project file. The "just build my code" case.
- `.xcodeProject` — contains a `.xcodeproj` (parsed minimally: source file
  list, bundle id, deployment target; no attempt to emulate all of Xcode).
- `.spmPackage` — contains `Package.swift` with an executable/app target;
  dependencies must be vendored in-tree (no network resolution).

Also reports: source files grouped by language, resource files, an existing
`Info.plist` if present, entitlements file if present, and red flags
(storyboards, `.xcassets`, `.metal` files, Swift macro usage) that later
phases handle or diagnose.

### BuildPlanner (`Core/BuildPlanner.swift`)
Turns a `DetectedProject` + `BuildSettings` (app name, bundle ID, minimum
iOS version, optimization level) into a `BuildPlan`: an ordered list of
`BuildStep`s.

- One compile step per source file (with the right language mode and flags),
  module/bridging steps for mixed Swift+ObjC, one link step producing the
  arm64 Mach-O, then resource-copy and packaging steps.
- The plan is a pure value type: it can be shown to the user, logged, and
  unit-tested without running a compiler.
- Unsupported inputs become `.diagnostic` steps up front, so the user learns
  about problems before compilation starts, not halfway through.

### Toolchain (`Core/Toolchain.swift`)
The compiler/linker abstraction. Everything above this layer is
toolchain-agnostic.

```swift
protocol Toolchain {
    var supportedLanguages: Set<SourceLanguage> { get }
    func compile(step: CompileStep, context: BuildContext) async throws -> URL // .o
    func link(step: LinkStep, context: BuildContext) async throws -> URL       // Mach-O
}
```

Implementations by phase:
- `StubToolchain` (Phase 0) — throws `ToolchainError.notBundled`, so the
  full UI/pipeline runs and fails honestly.
- `EmbeddedClangToolchain` (Phase 1) — LLVM/Clang + LLD linked statically,
  driver invoked in-process; SDK headers + `.tbd` framework stubs read from
  the SDK bundle installed by `SDKManager` (sysroot =
  `SDKManager.installedSDKURL`).
- `EmbeddedSwiftToolchain` (Phase 2) — Swift frontend/driver in-process,
  precompiled stdlib modules from the installed SDK bundle.

In-process design notes:
- Compilers run on a dedicated serial queue; each invocation gets a fresh
  in-memory driver state so builds can't leak flags into each other.
- All intermediate files (`.o`, `.swiftmodule`, the linked Mach-O) live in
  a per-build directory inside the sandbox.
- No JIT anywhere: compilation is ahead-of-time, so PocketForge needs no
  debugger attach, no `get-task-allow`, no StikDebug-style helper. The
  compiler code itself is ordinary signed code inside PocketForge's binary,
  signed once when the user installs PocketForge.

### Packager (`Core/Packager.swift`)
Assembles the final artifact — the part that already works today (see the
Python prototype, which mirrors this logic).

1. Create `Payload/<AppName>.app/`.
2. Place the linked executable, copy resources, pass through any
   precompiled `.metallib` / frameworks.
3. Generate `Info.plist` (bundle ID, executable name, minimum OS, scene
   manifest defaults) or merge with the project's own.
4. Zip `Payload/` into `<AppName>.ipa` using a minimal stored-entry ZIP
   writer (no external dependency; IPA is just a zip with a fixed layout).
5. **No signing step.** The executable is left unsigned for the user to
   sign with their own method.

### Diagnostics / Log (`Core/Diagnostics.swift`)
- `Diagnostic { severity, message, file?, line? }` — structured, so the UI
  can group errors vs warnings and jump to files.
- `BuildLog` — append-only, timestamped entries streamed to the Build tab
  while a build runs; exportable as plain text for bug reports.

### App shell (`PocketForgeApp.swift`, `Views/`)
SwiftUI, four tabs mirroring the pipeline: **Import → Project → Build →
Output**. A single `BuildSession` observable object carries state between
tabs (imported project → detection → plan → log → produced IPA URL for
sharing/export via the system share sheet).

## Why unsigned output changes everything

Nyxian's headline feature is *running* the app you just built, inside
Nyxian, on a jailed device. iOS only executes code signed by a trusted
identity, so Nyxian must:

- require your developer certificate and import it into the app,
- sign every binary it produces with that certificate,
- run guest code through app extensions plus a userspace microkernel that
  fakes process semantics the sandbox doesn't provide.

PocketForge skips all of that by not running the output at all:

| Concern | Run-on-device IDE | PocketForge |
| --- | --- | --- |
| Certificate to build | Required, imported into app | **None** |
| Signing produced binaries | Every build, in-app | **Never — output is unsigned** |
| Guest process execution | Microkernel + extensions | **Not needed** |
| JIT / debugger attach | Needed for some workflows | **Not needed (AOT compile)** |
| Install step | In-app | User's own signing/install method |

The user already has a signing method they trust; PocketForge's job ends at
producing a clean, standard, unsigned IPA. That keeps the app smaller, the
attack surface near zero (no cert material ever enters PocketForge), and the
build pipeline a straightforward compiler-driver problem instead of an
operating-systems problem.

## Known hard edges (and the plan for each)

- **Metal shaders** — Apple's shader compiler isn't available on device.
  Phase 3: runtime-compilation shim (`makeLibrary(source:)`) or passthrough
  of precompiled `.metallib`.
- **Asset catalogs / storyboards** — no `actool`/`ibtool`. Phase 3: minimal
  catalog compiler for icons/images; storyboards diagnosed with a
  "use programmatic UI" message.
- **Swift macros / SPM resolution** — macros need plugin executables;
  resolution needs network. Phase 3: vendored dependencies only, macros
  diagnosed clearly.
- **App size** — an embedded LLVM+Swift toolchain is large (hundreds of MB).
  Accepted trade-off; resources are compressed in the IPA and extracted on
  first launch if needed.
- **Build speed** — a phone SoC compiles slower than a Mac, but modern
  iPhone silicon is fast; per-file parallelism across cores and incremental
  rebuilds (hash-based) keep iteration usable.
