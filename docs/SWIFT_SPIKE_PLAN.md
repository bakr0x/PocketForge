# PocketForge — Swift Frontend Spike Plan

Status: plan, 2026-12-08. This is the make-or-break experiment for
PocketForge. Everything else in the design (clang in-process, ld64.lld
in-process, SDK bundle download-once, unsigned IPA packaging) is proven by
shipping projects. Running the **Swift compiler frontend in-process, as a
library, inside a third-party iOS app, end-to-end on a device** is not:
XForge cross-built and linked the frontend libraries for iPhoneOS but states
plainly that no Swift build has been run on a device yet; Nyxian runs Swift
on-device only as a signed guest binary under its microkernel. This spike
exists to close exactly that gap — or to fail fast and cheaply before UI is
built around an assumption.

Constraints carried in from the product decisions:

- Fully on-device build; user code is never uploaded anywhere.
- Output is an **unsigned** `.ipa`; the user signs/installs it himself.
- SDK bundle is downloaded once on first launch, then fully offline
  (`docs/SDK_BUNDLE.md`).
- No certificate, JIT, microkernel, or guest-process execution in the design.
- Clean-room: no Nyxian code (AGPL). Public docs of XForge/Nyxian may be
  *read* for facts (library lists, failure modes); implementation is ours,
  on upstream LLVM/Swift (Apache-2.0 + exceptions).
- Bootstrap: the first PocketForge/spike IPA is built externally once on
  Codemagic macOS (connected to the user's GitHub), signed and installed by
  the user. After the spike succeeds, PocketForge should eventually rebuild
  itself on-device; that is the long-term proof, not a spike criterion.

Target device: standard iPhone 17, iOS 27.

---

## 1. Spike goal and success criteria

**Goal.** Prove (or disprove) that a sideloaded iOS app can, in its own
process, with no subprocess, JIT, debugger, or certificate:

1. call `swift::performFrontend` from statically linked Swift frontend
   libraries,
2. compile a small SwiftUI app's Swift sources against the downloaded,
   pruned SDK bundle in the app container,
3. link the resulting object(s) with `ld64.lld` (`lld::lldMain`, Mach-O
   driver) against the SDK's `.tbd` stubs + static Swift runtime,
4. package `Payload/HelloForge.app` into an unsigned `HelloForge.ipa`,
5. and do all of it within time/memory/thermal budgets a phone can sustain.

### Staged gates (each gate must pass before the next is attempted)

| Gate | Test | Pass condition |
| --- | --- | --- |
| S0 | Clang smoke: compile `int pf_smoke(void){return 42;}` in-process against installed SDK | `.o` produced, arm64 Mach-O object, no crash |
| S1 | Swift trivial: one file, `import Foundation`, a function, no UI | `performFrontend` returns success, `.o` produced, diagnostics empty |
| S2 | SwiftUI hello: `@main` App + one `View`, 2–3 files, whole-module | `.o` + `.swiftmodule` produced, no unresolved macro/plugin demand |
| S3 | Link + package S2 with ld64.lld → unsigned IPA | IPA structure valid; user signs/installs it; app launches and shows the hello screen |
| S4 | Repeat S2+S3 a second time **in the same app process** | Second build succeeds (frontend/lld global-state reentrancy check) |
| S5 | Stress: ~20 Swift files incl. Observation (`@Observable`) if plugin story allows, else plain SwiftUI | Completes; time/memory recorded; failure mode, if any, is named precisely |

S3 is the spike's definition of success. S4–S5 determine whether the result
is a product foundation or a demo.

### Exact success criteria (S3)

- **Correctness:** the produced IPA, after the user's own signing, installs
  on the iPhone 17 / iOS 27 and the hello app launches to its SwiftUI screen.
  This is the only criterion that cannot be faked by logs.
- **Unsigned:** IPA contains no `_CodeSignature` directory; executable is
  arm64 Mach-O with `LC_BUILD_VERSION` platform iOS, min OS ≤ 17.0 (spike
  deployment target), SDK version matching the bundle.
- **In-process:** no `fork`/`exec`/`posix_spawn` anywhere in the build path;
  the build runs with airplane mode on after SDK install (offline proof).
- **Time:** S2 frontend compile ≤ 60 s wall clock on device (expect
  single-digit seconds for 2–3 files; 60 s is the "something is wrong"
  tripwire, not a target). Full S3 pipeline ≤ 120 s.
- **Memory:** peak resident memory during compile+link ≤ 2 GB, and no jetsam
  kill; record `os_proc_available_memory()` before/after and peak via
  `mach_task_basic_info`. (iPhone 17 has headroom, but the frontend's
  whole-module mode is the known memory hog; the number decides WMO vs
  per-file compilation for v1.)
- **Thermals:** `ProcessInfo.thermalState` recorded at start/end; a single
  spike build must not push the device to `.serious`/`.critical`. Repeated
  builds (S4/S5) are where throttling would show.
- **Diagnostics:** a deliberately broken source file (separate test button)
  produces a readable compiler diagnostic in the log — file, line, message —
  not a crash or silence. A compiler we cannot get errors out of is not
  shippable.

### Explicitly out of scope for the spike

Macros beyond what SwiftUI itself needs, SPM resolution, `.xcodeproj`
parsing, asset catalogs, storyboards, Metal, app extensions, incremental
builds, mixed Swift+ObjC bridging (Phase 2 proper), building PocketForge
itself. The spike answers one question only.

---

## 2. Cross-building swift-frontend + LLVM/Clang for arm64 iPhoneOS host

### 2.1 Version locking — decide this first, it decides everything else

The Swift frontend rejects SDKs whose `.swiftinterface` files were produced
by an incompatible Swift. Therefore the triple must be chosen as a set:

- **Xcode on the Codemagic macOS image** determines the iPhoneOS SDK version
  (must contain the iOS 27 SDK, or the newest available; record
  `xcodebuild -version` and `xcrun --sdk iphoneos --show-sdk-version` in
  every build log) and the Swift version Apple ships with it
  (`xcrun swiftc --version`).
- **swiftlang/swift** is checked out at the release tag/branch matching that
  Swift version (e.g. `swift-6.x-RELEASE` / `release/6.x` — exact ref pinned
  in the workflow, never floating `main`).
- **swiftlang/llvm-project** at the branch paired with that Swift release
  (the `swift/release/6.x` style branch named in Swift's
  `utils/update-checkout-config.json` for that tag — read the config from
  the pinned Swift checkout rather than guessing).
- Companion repos at the refs the same config names: `swift-cmark`,
  `swift-syntax`, `swift-experimental-string-processing` (frontend
  dependencies), and `swift-argument-parser` only if a needed target pulls
  it in.
- The **SDK bundle** given to the spike app is produced from that same
  Xcode's `iPhoneOS.sdk` by `tools/make_sdk_bundle.py`, with the triple
  recorded in its manifest (`docs/SDK_BUNDLE.md` §5). Mismatch = refuse.

Known subtlety from research: the Swift that can *read* an SDK is typically
the one from the Xcode *before* the SDK's Xcode for `.swiftinterface`
stability reasons; in practice XForge pins LLVM/Swift refs "to the pair the
Xcode in use ships" and warns when bundle and runner Xcode disagree. We do
the same and let S1 be the empirical check: if S1 fails with "this SDK is
not supported by the compiler", the first knob is shifting the Swift ref
one release, not debugging anything else.

### 2.2 Build shape: two stages, host tools then cross libraries

A single `utils/build-script` run is **not** the plan: it builds host tools
and stdlibs for many targets, assumes it can run what it builds, and does
not produce a tidy static-library set for embedding. The proven shape
(XForge's CI, read as reference) is direct CMake/Ninja in two stages:

**Stage A — host tools (macOS arm64, native):**
`llvm-tblgen`, `clang-tblgen`, `llvm-ar`, `llvm-nm`, and a native `cmark`
binary if the Swift build needs one at build time. These run on the CI
machine during Stage B; they are never shipped.

**Stage B — cross libraries (arm64-apple-ios, deployment target 17.0):**

LLVM/Clang/LLD configure (sketch — exact flags to be pinned in the
workflow and recorded with the artifact):

```cmake
-DCMAKE_SYSTEM_NAME=iOS
-DCMAKE_OSX_SYSROOT=<iPhoneOS.sdk path>
-DCMAKE_OSX_ARCHITECTURES=arm64
-DCMAKE_OSX_DEPLOYMENT_TARGET=17.0
-DLLVM_TARGETS_TO_BUILD=AArch64          # no X86/Wasm backends
-DLLVM_ENABLE_PROJECTS="clang;lld"
-DLLVM_BUILD_TOOLS=OFF -DLLVM_BUILD_EXAMPLES=OFF -DLLVM_BUILD_TESTS=OFF
-DLLVM_ENABLE_ASSERTIONS=OFF
-DCMAKE_BUILD_TYPE=Release               # consider MinSizeRel for size
-DLLVM_TABLEGEN=<stage A llvm-tblgen>
-DCLANG_TABLEGEN=<stage A clang-tblgen>
-DBUILD_SHARED_LIBS=OFF
```

Library targets to build (the closure the bridge actually calls, per public
XForge docs — a fact list, not copied code):

- Clang: `clangCodeGen clangFrontend clangFrontendTool clangDriver
  clangSerialization clangSema clangParse clangAST clangLex clangBasic`
  plus `clangDependencyScanning` (pulled in by Swift's ClangImporter;
  omitting it links fine and fails later).
- LLD: `lldMachO lldCommon`.
- `LLVMOrcJIT` (Swift's materialization unit references it; same
  omit-and-regret pattern).
- Swift frontend set: `swiftFrontendTool` and its closure
  (`swiftAST swiftSema swiftIRGen swiftClangImporter swiftFrontend
  swiftSerialization swiftSILGen swiftSILOptimizer …` — take the closure
  Ninja computes from the `swiftFrontendTool` target rather than hand-listing;
  hand lists rot).

Swift configure notes (the fragile part):

- Build `swiftlang/swift` against the Stage B LLVM build tree
  (`-DLLVM_DIR=… -DClang_DIR=…` style wiring / Swift's CMake options for an
  external LLVM), host = iOS arm64, same sysroot/deployment target.
- Only frontend/compiler library targets; no stdlib build (the SDK bundle
  supplies stdlib interfaces/runtime), no SourceKit, no SwiftPM, no REPL,
  no tests, no `swift-driver`.
- Expect to disable, via CMake options, anything that assumes a runnable
  host binary or a desktop filesystem layout. Each such disable is a
  recorded patch (see §2.4), not a silent hack.

### 2.3 Stripping, merging, size expectations

- Merge all Stage B static archives into **one** `libPocketForgeToolchain.a`
  with `llvm-ar -M` MRI `addlib` script. Do **not** use `libtool -static`:
  it de-duplicates members by name and silently drops objects (publicly
  documented failure mode). Assert merged member count ≥ sum of inputs.
- **Force-load link check in CI:** link a tiny program that references the
  bridge entry points against the merged archive with every archive
  force-loaded; fail the workflow unless it produces a real arm64 Mach-O
  and print *all* undefined symbols on failure. This is the cheapest place
  to discover a missing library in the closure.
- Strip: `strip -S` on the final app binary (keep symbolication possible
  via a separately archived dSYM/unstripped copy in CI artifacts).
- Expected sizes (estimates from research, to be replaced by measurements):
  clang+LLVM AArch64-only ≈ 60–120 MB, Swift frontend ≈ +100–200 MB,
  total spike app binary plausibly **200–350 MB** before SDK resources.
  Acceptable for sideload; would be impossible for the App Store — fine.
  If the binary lands far above this, the first suspects are assertions
  left on, extra LLVM backends, or debug info not stripped.

### 2.4 Patches: what to expect, and the rules

Known categories from public work (reference only — we write our own):

1. **Host-tool assumptions** in Swift/LLVM CMake when host = iOS
   (try-run checks, `find_program` for tools that must come from Stage A).
2. **`swift/bridging` header-root collision**: the build tree generates a
   file `swift/bridging` while Swift sources have a directory
   `include/swift/Bridging/`; on a case-insensitive filesystem these
   collide. Stage headers into two roots (`include-generated/` searched
   before `include/`) and never merge them.
3. **Argument convention**: `performFrontend` receives everything *after*
   `-frontend`; including the program name or `-frontend` itself makes
   argument parsing reject the whole invocation.
4. **Plugin/macro loading**: frontend paths that try to spawn
   `-load-plugin-executable` helpers must be disabled/refused by name in
   the spike; curated `-load-plugin-library` frameworks are a later phase.
5. **Filesystem/process calls** in frontend code paths we exercise
   (temp files, `realpath`, home-directory lookups) that behave differently
   in the iOS sandbox — sandbox-container paths only.

Rules: every patch lives in our repo as a numbered patch file applied by
the workflow to a pristine pinned checkout, with a one-line rationale.
No patch is copied from Nyxian (AGPL). If a fix is only known from AGPL
sources, we re-derive it from the error message or upstream code.

### 2.5 What we deliberately do not build

Swift stdlib (SDK bundle provides it), SourceKit/indexing, SwiftPM,
`swift-driver`, REPL/JIT execution of user code, documentation tools,
any non-AArch64 backend, simulator slices. Each exclusion is size and
build-time we cannot afford on CI.

---

## 3. Minimal spike app design

A throwaway app, `ForgeSpike`, separate from the PocketForge UI skeleton.
One screen, no navigation, no settings. Its only job is to produce
trustworthy measurements and logs.

### Contents

- **Bundled hello sources** (in the app bundle, copied to container on
  first run so the compiler reads real files):
  - `HelloForgeApp.swift` — `@main struct HelloForgeApp: App` with a
    `WindowGroup`.
  - `ContentView.swift` — SwiftUI `Text("Hello from PocketForge")` plus a
    button and `@State` counter (proves property wrappers / result
    builders compile, not just trivial code).
  - `Broken.swift` — not part of the hello build; used by the diagnostics
    test button only.
  - `Smoke.c` — for gate S0.
- **SDK install**: reuse `SDKManager` + first-launch download flow as-is.
  The spike does not get its own SDK path; it must exercise the real one.
  (For the very first run, the bundle URL may point at a release asset on
  the user's GitHub — hosting decision per `docs/SDK_BUNDLE.md` §9.)
- **One primary button**: "Run spike build" → runs S0→S3 in sequence,
  streaming a timestamped log to screen and to a file in the container.
- **Secondary buttons**: "Diagnostics test" (compile `Broken.swift`,
  expect a clean error), "Run again" (S4 reentrancy), "Share log",
  "Share IPA" (system share sheet once S3 produces one).

### Build pipeline inside the spike

1. Resolve sysroot = `SDKManager.installedSDKURL`; refuse if not ready.
2. **S0 clang**: `CompilerInvocation` + `EmitObjAction` via a small
   Objective-C++ bridge (`ForgeBridge.mm`), `-target arm64-apple-ios17.0
   -isysroot <sdk>`, output `Smoke.o`. Verify Mach-O magic + arch by
   reading the file header in Swift.
3. **S1/S2 Swift**: bridge call `pf_perform_frontend(args)` →
   `swift::performFrontend`. Argument list (whole-module, one call;
   exact list pinned in code as a pure function so it is unit-testable
   off-device):
   - `-frontend -c -whole-module-optimization -parse-as-library`
   - `-module-name HelloForge -target arm64-apple-ios17.0`
   - `-sdk <sysroot> -resource-dir <sysroot>/usr/lib/swift`
   - `-emit-module-path <build>/HelloForge.swiftmodule`
   - `-serialize-diagnostics-path <build>/diagnostics.dia`
   - `-o <build>/HelloForge.o` + source paths
   - No `-load-plugin-executable` ever; if the frontend demands a plugin
     for SwiftUI/Observation basics, that is a spike finding, recorded
     verbatim, not worked around silently.
4. **Diagnostics capture**: frontend writes diagnostics to stderr;
   temporarily `dup2` stderr to a log file around the bridge call
   (serial queue, restored after), plus parse the serialized diagnostics
   if present. Bridge returns exit code; Swift side logs code + captured
   text. A crash must leave the log file intact up to the last flushed
   line — log is append-only with `fsync` at gate boundaries.
5. **S3 link**: bridge `pf_lld_link(args)` → `lld::lldMain` Mach-O driver:
   object(s), `-syslibroot <sdk>`, `-platform_version ios 17.0 <sdkVer>`,
   `-framework SwiftUI -framework UIKit -framework Foundation …`,
   explicit Swift runtime libs (`-lswiftCore` etc. / static runtime from
   `usr/lib/swift_static` per SDK bundle layout), `-rpath
   @executable_path/Frameworks`, `-dead_strip`, `-o HelloForge`.
   Do not trust autolink directives alone; pass the framework/lib list
   explicitly.
6. **Package**: reuse the existing `Packager` logic — `Payload/
   HelloForge.app/` + generated `Info.plist` (bundle id
   `com.pocketforge.helloforge`, `UILaunchScreen` dict, scene manifest)
   → stored-entry zip → `HelloForge.ipa`, unsigned.
7. **Measure**: around each gate record wall time, peak RSS
   (`mach_task_basic_info`), `os_proc_available_memory()`,
   `thermalState`, output file sizes. Log as structured lines
   (`SPIKE gate=S2 seconds=… peakMB=… thermal=nominal`) so results can be
   pasted back verbatim.

### Threading / isolation choices for the spike

- All compiler calls on one serial background queue; UI only observes log.
- **Main app process for the spike** (not an app extension): fewer moving
  parts, and a crash/OOM is itself a data point with the log preserved.
  Extension-per-build isolation is a product-phase decision informed by
  S4/S5 results, not a spike prerequisite.
- One build at a time; buttons disabled while running.

---

## 4. Execution sequence on Codemagic

Two workflows, deliberately separated so the expensive toolchain build is
not repeated for every spike-app iteration. (Codemagic specifics — cache
behavior, build time limits on the current plan, artifact retention — must
be verified against the connected account before the first run; cold
toolchain build is ~70 minutes by XForge's public numbers, ~37 min
LLVM/Clang/LLD + ~34 min Swift frontend, which may exceed a single
workflow's limit and force the split below.)

### Workflow A — `toolchain` (rare, manually triggered)

1. macOS instance, pinned Xcode version (record it; see §2.1).
2. Checkout our repo; clone pinned `swiftlang/swift`,
   `swiftlang/llvm-project`, `swift-cmark`, `swift-syntax`,
   `swift-experimental-string-processing` at the recorded refs.
3. Apply numbered patches from `toolchain/patches/`.
4. Stage A host tools → Stage B cross libraries (§2.2).
5. Merge archives (`llvm-ar` MRI), force-load link check (§2.3).
6. Emit `PocketForgeToolchain-arm64-ios.tar.gz` containing merged `.a`,
   the two header roots, and `manifest.txt` (llvm commit, swift ref,
   xcode version, sdk version, deployment target, built_at) + SHA-256.
7. Publish as a **GitHub Release asset** on the user's repo (tag
   `toolchain-<llvm-short>-swift-<ref>-ios17-sdk<ver>`), so Workflow B
   downloads a known artifact instead of rebuilding. Also keep as
   Codemagic artifact for the run.
8. In the same run, produce the **SDK bundle** from the runner's Xcode
   with `tools/make_sdk_bundle.py` and publish it as a release asset too
   (hosting per user's decision, `docs/SDK_BUNDLE.md` §9). Toolchain and
   SDK bundle from the same Xcode = triple consistency by construction.

### Workflow B — `spike-app` (every iteration)

1. macOS instance, same pinned Xcode.
2. Download toolchain tarball from the release tag pinned in the repo
   (never "latest" implicitly; bumping the pin is a commit).
3. Generate xcconfig pointing at the toolchain headers/archive
   (bridge compiled with `PF_HAS_TOOLCHAIN=1`; without the bundle the
   bridge compiles to an honest stub so the app still builds).
4. Build `ForgeSpike` for arm64 iPhoneOS, **unsigned**
   (`CODE_SIGNING_ALLOWED=NO`), package `Payload/ForgeSpike.app` →
   `ForgeSpike.ipa`.
5. Artifacts to download: `ForgeSpike.ipa`, build log, toolchain
   `manifest.txt` used, and the unstripped binary/dSYM if produced
   (for crash symbolication later).

### User loop (per iteration)

1. Download `ForgeSpike.ipa` from Codemagic artifacts.
2. Sign and install with his own method (unchanged from his normal flow).
3. First launch: SDK bundle downloads once; then enable airplane mode
   for the actual spike run (offline proof).
4. Tap "Run spike build"; screenshot or share the log; if S3 produces
   `HelloForge.ipa`, share it out, sign/install it, confirm the hello
   screen launches.
5. Report back: full log text (Share log), whether HelloForge launched,
   any crash (and whether the log survived), device thermal feel is
   optional — the log has the numbers.

### Iteration loop for failures

- **CI build failures** (Workflow A/B): fix from logs; patch files updated;
  toolchain re-published only when toolchain inputs change.
- **On-device failures**: the log's last `SPIKE gate=…` line localizes the
  failure. Triage order: (a) SDK/triple mismatch messages → §2.1 knob;
  (b) missing symbol / plugin demand → closure or plugin finding, recorded;
  (c) crash/OOM → check peak MB line, consider per-file (non-WMO) compile
  as the immediate variant; (d) link errors → explicit lib/framework list.
- Each iteration changes **one** variable. The spike is an experiment;
  shotgun fixes destroy its evidentiary value.
- Timebox: if S1 has not passed after ~3 toolchain iterations, stop and
  reassess under §5 rather than sinking open-ended CI time.

---

## 5. Fallbacks if the spike fails

Ordered by preference; each preserves "code never uploaded, unsigned IPA".

1. **C-family-only v1 (proven path).** Ship PocketForge with clang+lld
   in-process (XForge-proven today): C/ObjC/ObjC++ apps build on-device;
   Swift projects refused by name with the reason. Still a real product
   for ObjC/UIKit codebases and mixed projects' C-family parts, and it
   keeps the architecture ready to drop the frontend in later. Timeline
   impact: v1 becomes *shorter* (Phase 1 only); Swift becomes an open-ended
   research track instead of a gate.
2. **Swift subset via source constraints.** If the frontend runs but only
   for constrained inputs (e.g. no SwiftUI, or WMO OOMs but per-file
   works, or macros unavailable), ship that subset honestly:
   refuse-by-name diagnostics for the rest. A frontend that compiles
   Foundation/UIKit Swift but not SwiftUI is still most of the value.
3. **Curated macro/plugin libraries.** If failure is specifically plugin
   spawning, rebuild the needed first-party macro implementations as iOS
   frameworks and load via `-load-plugin-library`. Speculative (unproven
   on iOS) but bounded; arbitrary SPM macros remain refused.
4. **Guest-binary execution with certificate (Nyxian model) — rejected
   unless everything else fails.** Running `swift-frontend` as a signed
   guest binary under an extension/microkernel is proven to work, but it
   breaks the core design: user's certificate imported into the app,
   signing machinery, process-semantics fakery, LiveContainer
   incompatibility, AGPL-adjacent territory if derived from Nyxian rather
   than clean-room. Adopting it means re-deciding the product, with the
   user, explicitly — not a silent pivot.
5. **Transpilation / Swift-lite — not realistic.** SwiftSyntax is a parser,
   not a compiler; no credible SwiftUI-capable transpiler exists. Listed
   only to close the question.
6. **Cloud build — already rejected by the user** (2026-12-08). Not a
   fallback; do not re-propose.

Timeline framing (honest ranges, CI-time dominated): Workflow A first
success is the long pole — days of iteration is normal for a cross-build
of this size, mostly waiting on ~70-minute cold builds. Mitigate by
splitting LLVM and Swift halves into separately cached/published
artifacts, and by validating the clang/lld half (S0) before the Swift
half exists.

---

## 6. Risks

| # | Risk | Likelihood | Impact | Mitigation |
| --- | --- | --- | --- | --- |
| 1 | Swift frontend cross-build for iOS host fails to configure/link (host-tool assumptions, missing closure libs) | High | Blocks spike | Two-stage build; closure from Ninja target graph; force-load link check in CI; numbered patches; timebox §4 |
| 2 | Frontend links but crashes/OOMs on device (WMO memory, sandbox filesystem assumptions) | Medium | Blocks S2/S3 | Gate staging S1→S2; per-file compile variant ready; memory instrumentation from day one; extension-process isolation as product fix |
| 3 | SDK/triple mismatch ("SDK not supported by compiler") | Medium | Blocks S1 | Triple chosen as a set (§2.1); SDK bundle built from same Xcode as toolchain; one-release shift as first knob |
| 4 | SwiftUI/Observation requires macro plugin executables we cannot spawn | Medium | Blocks S2/S5 | Hello app avoids `@Observable` initially; plugin demand recorded as finding; curated `-load-plugin-library` as fallback 3 |
| 5 | Codemagic build-time/cache limits vs ~70 min cold toolchain build | Medium | Slows iteration, possible hard block | Split workflows; publish toolchain as release asset; cache build trees if plan allows; verify limits before first run |
| 6 | lld/frontend global state breaks second build in same process | Medium | Product-shape impact | S4 gate explicitly tests it; fallback: one build per launch, or extension-per-build |
| 7 | App binary size 200–350 MB + SDK ~460 MB installed | Certain | UX/storage only | Accepted for sideload; strip, AArch64-only, MinSizeRel if needed; setup screen states sizes up front |
| 8 | Thermals throttling during repeated builds | Low–Medium | Iteration speed on device | Thermal logging per gate; sequential compile default; small parallelism only after measurements |
| 9 | SDK bundle hosting licensing (Apple SDK redistribution gray area) | Certain (known) | Distribution risk | User-hosted bundle, configurable URL, prune-to-minimum, xip-import clean path kept (`docs/SDK_BUNDLE.md` §9) |
| 10 | Scope creep: spike quietly becomes the product | Medium | Delays the answer | Spike app is throwaway, one screen; out-of-scope list §1; S3 is the only success definition |

## 7. Decision points after the spike

- **S3 pass:** proceed to Phase 1+2 product build (clang + Swift
  in-process), extension-isolation decision from S4/S5 data, macro
  strategy from S5 findings.
- **S1 pass, S2/S3 fail:** fallback 2/3 scoping with the user — what
  Swift subset is worth shipping.
- **S1 fail after timebox:** fallback 1 (C-family v1) vs fallback 4
  (re-decide product) — user's call, with spike logs as evidence.
