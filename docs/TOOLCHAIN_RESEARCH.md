# PocketForge — Embedded Toolchain Research

Target: fully on-device iOS builder (standard iPhone 17, iOS 27). Code never
leaves the phone. Output: **unsigned** `.ipa`, signed later by the user.
Date: 2026-12-08.

## Headline conclusion

The unsigned-output constraint makes this *much* easier than Nyxian. Nyxian's
hard parts (userspace microkernel, certificate import, guest-process execution
via app extensions) exist because it **runs** the built app. PocketForge only
has to **compile + link + zip**, which needs no JIT, no entitlements, no
certificate, and no process spawning — every tool runs as a library call in
our own process. The one genuinely hard, unproven piece is embedding the
**Swift frontend** for an iOS host. Everything else (clang, lld, SDK handling,
packaging) is proven by shipping projects.

Prior art that matters most: **XForge** (on-device builder, in-process
clang/lld, unsigned IPA output — almost exactly our architecture; C/ObjC
working, Swift frontend linked but not yet run end-to-end on device),
**Nyxian/emexDE** (full on-device IDE incl. Swift, but via signed guest
binaries + microkernel), **a-Shell/LibTerm** (clang as an iOS framework,
App Store-approved, but targeting Wasm/IR, not Mach-O apps), **xtool**
(SDK extraction from Xcode.xip model), **rules_applecross** (clean-room
actool/ibtool/metal replacements for Linux).

---

## 1. Clang as a library (C / ObjC / C++ → arm64 iOS objects)

**Proven.** Clang is a library collection; the driver is optional. Two entry
points:

- `clang::CompilerInstance` + `EmitObjAction` (clangFrontend/clangCodeGen) —
  compile one TU directly to a Mach-O `.o`, no subprocess. This is what
  XForge does in-process, and it's the standard embedding pattern
  (MaskRay's clang-API writeup links `clangAST/Basic/CodeGen/Driver/Frontend/
  Lex/Parse/Sema`).
- `clang::driver::Driver::BuildCompilation` to *plan* jobs (arg translation),
  then execute the cc1 job ourselves instead of spawning it.

Skip libclang (the C API): it's for indexing/AST, not codegen.

Evidence on iOS specifically:

- **a-Shell** (App Store) ships clang/clang++ as native arm64 frameworks via
  ios_system; commands are frameworks whose entry points are called
  in-process (iOS has no fork/exec in the sandbox). It compiles C/C++ to
  WebAssembly with a bundled WASI SDK — proving a full clang runs fine as an
  iOS-host library, just with a different target/SDK than ours. App is
  ~2.2 GB total (includes TeX/Python; clang is a fraction).
- **LibTerm** similarly shipped clang+lli via ios_system (compile to LLVM IR,
  interpret). Same lesson: in-process clang on iOS is old, solved tech.
- **Nyxian** compiles C-family languages on-device against a full iOS SDK
  (26.1/26.5), offline, unjailbroken, through iOS 27.2 beta — but runs tools
  as signed guest binaries under its ksurface microkernel, which we don't
  need.
- **XForge** cross-builds Clang/LLD libraries for iPhoneOS in CI, merges them
  into one static archive, links into the app, and compiles C/ObjC/ObjC++
  in-process today. This is the exact recipe to copy.

Practical notes:

- Build LLVM/Clang from `swiftlang/llvm-project` (Apple's fork) so clang
  version matches the Swift frontend and SDK modules; upstream LLVM also
  works for pure C-family. Restrict targets: `AArch64` backend only,
  `LLVM_TARGETS_TO_BUILD=AArch64`, no X86/Wasm backends → big size saving.
- Estimated stripped size: clang+LLVM (AArch64 only) ≈ 60–120 MB in the app
  binary. Estimate, not measured.
- Watch memory: clang instances leak by design (`DisableFree`); set
  `DisableFree=false`, compile TUs sequentially or with a small pool
  (2–4 parallel on iPhone 17), and consider running each build in an app
  extension process so a crash/OOM doesn't kill the UI and globals reset
  between builds (see §7).
- Clang modules: use explicit modules / prebuilt PCMs for SDK frameworks, or
  disable modules (`-fno-modules`) and rely on textual headers — simpler,
  slower. Swift's ClangImporter needs module maps from the SDK either way.

## 2. Swift compiler embedding — the hard part

**Plausible and partially proven, but not proven end-to-end by a third party
on-device.** This is the project's main risk and main differentiator.

What exists:

- The frontend is a library: `swift::performFrontend(args, argv0, mainAddr)`
  in libswiftFrontendTool drives lex/parse/sema/SIL/IRGen to an object file.
  The `swiftc` driver normally splits work into `-frontend` child jobs; we
  bypass the driver and call `performFrontend` directly per module
  (whole-module optimization, one call per module — simplest correct model).
- **Swift Playgrounds** proves Apple embeds the full Swift compiler + SDK
  replica as libraries on iPad (no compiler binaries in the bundle; app
  ~1.5 GB, includes Swift 6 + iOS 26 SDK). Feasibility of size/perf on
  Apple silicon is not in question; only our ability to reproduce the build.
- **Nyxian** claims Swift support on-device (current README: Swift/C/ObjC/
  C++/ObjC++, iOS 18→27.2 beta, SDK downloaded once then offline). It runs
  the compiler as a guest binary, so it proves the frontend *builds and runs*
  for an iOS host, not the in-process embedding.
- **XForge** has the frontend libraries (`swiftFrontendTool`, swiftAST/Sema/
  IRGen/ClangImporter) built for iPhoneOS and linked into the app behind a
  bridge, but states plainly: no Swift build has been run on a device yet.
  That is precisely the step PocketForge must take first — a spike, before
  building UI around it.

Requirements / gotchas:

- Must build `swiftlang/swift` against `swiftlang/llvm-project` **for iOS as
  host** (`arm64-apple-ios`), as static libraries. This is a large, fragile
  cross-build (hours in CI, many patches likely). Budget real time; pin exact
  Swift/LLVM/SDK version triple — the frontend rejects SDKs built by a
  different Swift (`this SDK is not supported by the compiler`); the matching
  Swift is the one from the Xcode *before* the SDK's Xcode.
- Needs the Swift resource directory from the SDK bundle: `.swiftmodule` /
  `.swiftinterface` for stdlib + frameworks, static runtime libs
  (`libswiftCore.a` etc. or link the OS dylibs via `.tbd`), and
  `libclang_rt.ios.a` + compatibility libs for back-deployment.
- **Macros are the sharp edge.** Macro implementations normally run as
  separate plugin *executables* (`-load-plugin-executable`); we cannot spawn
  them. Options: (a) `-load-plugin-library` with macro plugins rebuilt as
  iOS frameworks linked into our app — works for a curated set (e.g.
  Observation's `@Observable`, SwiftData, `#Preview` is editor-only and can
  be stripped); (b) refuse projects using arbitrary third-party macros with a
  clear error; (c) source-level pre-expansion for known macros. Arbitrary
  SPM macro packages = out of scope for v1.
- SwiftSyntax is only a parser — useful for the editor, diagnostics, and
  source transforms (Metal shim injection, `#Preview` stripping), not a
  compiler substitute. There is no smaller "Swift-lite" compiler; alternatives
  if embedding fails: restrict v1 to C/ObjC/C++ (still useful, XForge-proven),
  or transpile — not realistic for SwiftUI. No good fallback; hence spike first.
- Estimated added size: Swift frontend libs ≈ 100–200 MB stripped. Total app
  binary plausibly 200–350 MB before SDK resources. Acceptable for sideload.

## 3. Linker: ld64.lld as a library

**Proven.** `lld::lldMain` with the Mach-O driver (`ld64.lld`) links objects
+ `.tbd` stubs + static archives into an arm64 iOS executable, in-process —
XForge does exactly this today; Linux/Windows toolchains (xtool,
rules_applecross, various clang+lld pipelines) prove ld64.lld + SDK `.tbd`
stubs produce valid, signable iOS binaries with no Apple binaries copied in.

Notes:

- Pass `-platform_version ios <min> <sdk>`, `-syslibroot <sdk>`,
  `-framework`/`-l` lists, `-rpath @executable_path/Frameworks`,
  `-dead_strip`. lld doesn't ad-hoc sign iOS binaries by default; for an
  unsigned IPA that's fine, but leaving header padding / an ad-hoc
  `LC_CODE_SIGNATURE` makes later re-signing smoother.
- lld is designed as a one-shot process: global state makes repeated
  in-process links risky. Mitigation: one link per build-worker extension
  process invocation, or accept one build per app launch in v1 and verify.
- Swift autolinking: object files carry autolink directives; ld64.lld reads
  them, but we should also pass explicit `-lswiftCore` etc. / framework list
  from our build plan rather than trusting directives alone.
- No dsymutil needed (skip dSYM for sideload builds); strip via lld flags.

## 4. The iOS SDK problem (headers, .tbd, .swiftmodule)

We need, on-device: framework headers, `.tbd` link stubs, Swift module
interfaces, static runtime/compiler-rt libs, module maps. Options, ranked:

1. **User imports `Xcode.xip` once; app extracts the SDK on-device**
   (cleanest licensing: user brings Apple's bits, we redistribute nothing).
   xtool established this model on Linux; XForge implemented on-device xip
   extraction (xar → pbzx/LZMA2 → cpio, streaming, extracting only
   `iPhoneOS.platform` + toolchain `usr/lib/{swift,swift_static,clang}`,
   minus multi-GB prebuilt modules). Cost: minutes of CPU, ~1.5 GB disk
   during extraction; resulting pruned bundle ≈ 460 MB in XForge's case.
   Downside: user must obtain a multi-GB Xcode.xip and get it onto the phone.
2. **Download a prebuilt SDK bundle on first launch** (Nyxian downloads SDK +
   resources from its server, then works offline; XForge hosts a
   `darwin.artifactbundle` release asset ~460 MB). Best UX, but
   redistributing Apple's SDK headers/stubs is a licensing gray area —
   Apple licenses the SDK for use on Apple hardware; theos/sdks and similar
   repos exist in the jailbreak scene, but provenance risk is real if this
   ever goes public. For a personal tool, pragmatic; keep option 1 as the
   documented path.
3. **Generate stubs ourselves**: `.tbd` files are text symbol lists; TAPI
   (open-sourced by Apple) generates them from dylibs/headers. In principle
   we could extract symbols from the device's own dyld shared cache — but
   headers and `.swiftinterface` files still can't be derived that way, and
   cache extraction on stock iOS 27 is its own research project. Not v1.
4. Prune aggressively whichever route: iPhoneOS only (no simulator/macOS/
   watchOS), headers + tbd + swiftmodule + static libs only. A framework
   allowlist subset could cut size further but breaks "build any code".

Also note: official swift.org iOS Swift SDKs exist but use triple
`aarch64-apple-ios` and a different bundle layout; xtool/XForge roll their
own `darwin` bundle from Xcode to match `arm64-apple-ios`. Follow them.

## 5. Metal shaders without Apple's metal compiler

**Proven workaround: runtime compilation.** `MTLDevice.makeLibrary(source:
options:)` compiles MSL on-device with the OS's own Metal compiler — the
same compiler, just invoked at app runtime instead of build time. (A
clean-room offline MSL→AIR compiler exists in rules_applecross using LLVM 15
typed-pointer AIR, but it's explicitly "relaxed"/not byte-identical; runtime
compilation is simpler and exact.)

Design: PocketForge bundles `.metal` sources as resources and auto-injects a
small shim:

- Source transform: rewrite `device.makeDefaultLibrary()` /
  `makeDefaultLibrary(bundle:)` call sites to `PocketForgeMetal.library(device)`,
  or swizzle — source rewrite is more predictable. Also handle
  `makeLibrary(URL:)` pointing at `default.metallib`.
- Shim concatenates all `.metal` files (flattening `#include`s of project
  headers), compiles once with `MTLCompileOptions` (language version,
  fast-math settings matched to project settings), caches the
  `MTLLibrary`, and optionally persists an `MTLBinaryArchive` in the app
  container so subsequent launches skip compilation.

Limitations to surface honestly:

- First-launch (or first-use) compile latency: tens of ms to seconds
  depending on shader count/size; binary-archive caching mostly hides it.
- Shader compile errors become runtime errors, not build errors — mitigate
  by optionally pre-validating shaders inside PocketForge itself at build
  time (we have a Metal device too: compile the same source during the
  build and report diagnostics then). This is a killer feature vs Nyxian,
  which simply lacks Metal.
- Function constants, stitching, and `[[visible]]` functions work via
  runtime API but need the shim to expose the right descriptors; projects
  using `MTLLibrary` reflection identically should be fine.
- `preserveInvariance` and math-mode options exist in `MTLCompileOptions`;
  match Xcode defaults (fast math on) unless project says otherwise.

## 6. Asset catalogs / storyboards without actool/ibtool

**No drop-in replacement; use subsets + transforms.** actool/ibtool are
macOS-only Xcode tools. State of play:

- XForge: copies `.xcassets` uncompiled with a warning (icon missing).
- rules_applecross: clean-room actool/ibtool/metal tools (Rust) whose output
  is byte-identical to Xcode's or the build fails — but with named gaps
  (vector images, texture sets, symbol sets, some xibs, Icon Composer).
  Porting these to run in-process on iOS is possible later; they're the
  long-term answer for full fidelity.
- RoboVM/WinObjC era: xib2nib existed, buggy, simple UIs only. Dead end.

PocketForge v1 approach (feasible subsets):

- **App icon**: extract icon PNGs from `.appiconset`, ship loose in bundle
  root, generate `CFBundleIcons`/`CFBundleIconFiles` Info.plist keys.
  Works fine for sideloaded apps.
- **Imagesets**: flatten to loose PNGs with `@2x/@3x` naming in bundle root;
  `UIImage(named:)` finds loose files. Dark/appearance variants and
  namespaced folders need a generated lookup shim or are refused with a
  clear message. PDF/SVG vector assets: rasterize on-device with
  CoreGraphics/PDFKit at build time (we're on iOS — we have the real
  frameworks).
- **Colorsets**: generate a Swift/ObjC constants file; rewrite
  `UIColor(named:)`/`Color("…")` call sites, or ship a shim. Simple cases
  only.
- **Storyboards/XIBs**: not supported in v1 — require programmatic UIKit or
  SwiftUI. LaunchScreen.storyboard → generate `UILaunchScreen` Info.plist
  dictionary (the modern replacement) automatically.
- **String catalogs (.xcstrings)**: compile to `.strings`/`.stringsdict`
  ourselves — format is documented JSON; feasible subset.
- Core Data models, ML models, App Intents metadata: refuse by name in v1
  (clean-room tools exist upstream if ever needed).

## 7. Recommended architecture

```
PocketForge.app (sideloaded; bootstrap build done once externally)
├─ UI (SwiftUI): projects, editor, build console, IPA export
├─ BuildPlanner: parse project (own manifest / Package.swift subset /
│   .xcodeproj subset) → explicit plan; refuse unsupported features by name
│   (SPM deps with macros, storyboards, extensions in v1…)
├─ SourceTransforms: Metal shim injection, #Preview strip, colorset codegen
├─ BuildWorker (app extension process, one build per invocation):
│   ├─ clang CompilerInstance+EmitObjAction   (C/ObjC/C++ TUs)
│   ├─ swift::performFrontend                 (Swift module, WMO)
│   ├─ ld64.lld via lld::lldMain              (link vs SDK .tbd + static rt)
│   └─ resource flattening (icons/images/strings), Info.plist gen
├─ SDKManager: import Xcode.xip → extract pruned iPhoneOS SDK bundle
│   (~460 MB) into app container; or download bundle on first launch
└─ Packager: Payload/<App>.app → zip → unsigned .ipa → Files/share sheet
```

Key decisions:

- **In-process libraries, no guest binaries, no microkernel, no cert.**
  Simpler and more robust than Nyxian for our output; the trade-off is we
  can't *run* the built app inside PocketForge (user signs + installs it).
- **Build in an extension process**: isolates compiler crashes/OOM from UI,
  resets clang/lld global state per build, gives a memory budget separate
  from the main app. (Nyxian's use of NSExtension for execution shows the
  mechanism is available to sideloaded apps.)
- **Whole-module Swift, sequential/small-pool C-family**, incremental cache
  keyed by source+flags hash in the container. Phone builds will be slower
  than a Mac; correctness first, then parallelism.
- **Refuse-by-name** unsupported features at plan time (XForge's model)
  rather than failing mid-build or silently dropping things.
- Bootstrap: PocketForge's own first IPA is built externally (CI/Mac) and
  sideloaded; afterwards it can rebuild itself on-device — the real proof.

## 8. Biggest risks

1. **Swift frontend iOS-host build** (highest): large cross-build of
   swift+llvm for `arm64-apple-ios`, version-locked to SDK; XForge linked it
   but hasn't run a Swift build on device. Mitigation: spike this first,
   before UI; fallback v1 = C-family only.
2. **Macro plugins**: arbitrary SPM macros can't run. Curated plugin
   libraries + refuse-by-name; `@Observable`/SwiftData need first-party
   plugin handling or source transforms.
3. **SDK licensing/distribution**: hosting a prebuilt SDK bundle is gray;
   Xcode.xip import is clean but heavy UX. Decide based on personal vs
   public distribution.
4. **Memory/thermals**: swift-frontend WMO on a large module + clang pool
   can OOM or throttle on iPhone 17; extension-process isolation, sequential
   defaults, and per-TU (non-WMO) fallback needed.
5. **lld/clang reentrancy** across repeated builds in one process —
   extension-per-build mitigates.
6. **"Any code" scope creep**: SPM dependency resolution (manifests are
   Swift programs — can't run them; parse textually / vendor sources),
   .xcodeproj complexity, extensions/widgets, entitlements. v1 = single app
   target, vendored sources, no storyboards.
7. **App size**: binary 200–350 MB + SDK ~460 MB + extraction headroom
   ~1.5 GB. Fine for sideload, impossible for App Store — acceptable.

## 9. Proven vs speculative

| Piece | Status |
|---|---|
| clang as iOS-host library compiling C-family | **Proven** (a-Shell, LibTerm, XForge, Nyxian) |
| clang → arm64 iOS Mach-O objects vs real SDK | **Proven** (XForge, Nyxian) |
| ld64.lld in-process link vs .tbd → signable executable | **Proven** (XForge; xtool/applecross off-device) |
| Unsigned IPA packaging on-device | **Proven** (XForge) |
| SDK extraction from Xcode.xip on-device | **Proven** (XForge); bundle download model proven (Nyxian) |
| Swift frontend builds/runs for iOS host | **Proven** (Nyxian guest; Playgrounds by Apple) |
| Swift frontend embedded in-process, third-party, end-to-end | **Speculative** — linked (XForge), not yet run |
| Macro plugins as in-process libraries | **Speculative** (`-load-plugin-library` exists; unproven on iOS) |
| Metal via runtime `makeLibrary(source:)` + shim | **Proven API**; auto-injection transform is our engineering |
| Asset catalog subset flattening (icon/images/colors) | **Feasible**, standard bundle mechanics |
| Full actool/ibtool fidelity on-device | **Speculative** (clean-room tools exist for Linux; iOS port unproven) |
| SPM deps / arbitrary Xcode projects | **Out of scope v1** by design |

## Sources

- Nyxian README (emexlab): https://github.com/emexlab/nyxian/blob/HEAD/README.md
- Nyxian review/architecture: https://hysenlabs.com/projects/emexlab-nyxian
- XForge design doc: https://github.com/r0gueee/xforge/blob/HEAD/Docs/DESIGN.md
- XForge README: https://github.com/r0gueee/xforge/blob/HEAD/README.md
- XForge Xcode-alternative analysis: https://github.com/r0gueee/xforge/blob/HEAD/Docs/XCODE-ALTERNATIVE.md
- a-Shell: https://github.com/holzschu/a-shell — App Store listing (clang→Wasm, size)
- LibTerm: https://apps.apple.com/ca/app/libterm/id1380911705
- Clang API embedding: https://maskray.me/blog/2025-03-09-compiling-c++-with-clang-api
- Swift frontend internals / performFrontend: https://modocache.io/the-swift-frontend-lexing-and-parsing
- Swift Playgrounds internals: https://exchangetuts.com/how-does-apples-swift-playgrounds-app-for-ipad-execute-code-1640154306583123 ; App Store listing (1.5 GB, Swift 6 + iOS 26 SDK): https://apps.apple.com/us/app/swift-playgrounds/id908519492
- xtool overview / SDK-from-xip model: https://spiralnet.io/blog/xtool.html ; https://techloghub.com/open-source/xtool-xcode-replacement
- rules_applecross (clean-room actool/ibtool/metal): https://github.com/apple-cross-toolchain/rules_applecross
- SDK licensing / .tbd stubs: https://github.com/daviey/mario/blob/HEAD/packaging/ios/README.md ; TAPI background: https://lists.llvm.org/pipermail/llvm-dev/attachments/20171025/1981f527/attachment.html
- Metal runtime compilation: https://developer.apple.com/videos/play/wwdc2020/10631
- Macro plugin loading flags: https://man.cgr.dev/help/usr/bin/swift-frontend ; https://forums.swift.org/t/how-to-import-macros-using-methods-other-than-swiftpm/66645?page=2
