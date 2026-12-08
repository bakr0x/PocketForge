# ForgeSpike

Throwaway one-screen app that answers PocketForge's make-or-break
question: can the Swift compiler frontend run **in-process, as a
library, inside a third-party iOS app**, compile a SwiftUI app against
the downloaded SDK bundle, link with ld64.lld, and package an unsigned
IPA — all offline, no certificate, no subprocess, no JIT?
Full rationale and gates: `docs/SWIFT_SPIKE_PLAN.md`.

## Layout

- `ForgeSpikeApp.swift`, `SpikeView.swift` — one screen: SDK state,
  "Run spike build (S0–S3)", "Diagnostics test", share log / share IPA.
  Reuses the real `SDKManager` + `SDKSetupView` (first-launch SDK
  download) and `Packager` from `PocketForge/Core`.
- `SpikeRunner.swift` — gate runner S0 clang smoke → S1 trivial Swift →
  S2 SwiftUI hello (whole-module) → S3 link + package. Per-gate
  structured log lines (`SPIKE gate=S2 result=PASS seconds=… rssMB=…
  availableMB=… thermal=…`), append-only log file in Documents,
  fsync at gate boundaries so a crash leaves evidence.
- `Bridge/ForgeBridge.{h,mm}` — C bridge to clang
  (`CompilerInstance`/`EmitObjAction`), `swift::performFrontend`
  (args after `-frontend` only), and `lld::lldMain` (Mach-O driver),
  with stderr diagnostics capture. Guarded by
  `FORGE_TOOLCHAIN_AVAILABLE`: without it, the bridge is an honest stub
  and every gate fails with a named reason.
- `HelloSources/*.txt` — bundled sources (`.txt` so they are not
  compiled into ForgeSpike itself), copied to the container at run time:
  `Smoke.c`, `Trivial.swift`, `HelloForgeApp.swift`, `ContentView.swift`,
  `Broken.swift` (diagnostics test only).

## Xcode project: generated, not hand-maintained

`ForgeSpike.xcodeproj` is produced by `ci/generate_project.py`
(deterministic object IDs, refuses to reference missing files). The
generated project is committed, and CI regenerates it before every
build so they cannot drift. Single app target, arm64, deployment
iOS 17.0, `CODE_SIGNING_ALLOWED=NO` (output is unsigned by design).

Regenerate locally after adding/removing files:

```sh
python3 ci/generate_project.py
```

## Build commands

UI-only IPA (stub bridge — first ship, validates signing/install and
the SDK download flow):

```sh
PF_WITH_TOOLCHAIN=0 ./ci/package_ipa.sh
# -> artifacts/ForgeSpike.ipa (unsigned)
```

With the real toolchain (tarball from the Codemagic `toolchain`
workflow / GitHub Release, extracted):

```sh
PF_WITH_TOOLCHAIN=1 PF_TOOLCHAIN_DIR=/path/to/toolchain-extracted \
  ./ci/package_ipa.sh
```

That defines `FORGE_TOOLCHAIN_AVAILABLE`, points header search at the
tarball's `include-generated/` (first) and `include/` roots, and
force-loads `libPocketForgeToolchain.a`.

Toolchain itself (rare, ~70 min cold on CI):

```sh
./ci/build_toolchain.sh
# -> artifacts/PocketForgeToolchain-arm64-ios.tar.gz (+ .sha256)
# -> artifacts/pocketforge-sdk-<ver>-1.tar.gz (same Xcode = same triple)
```

On Codemagic these are the `spike-app` and `toolchain` workflows in
`codemagic.yaml`. Flip `PF_WITH_TOOLCHAIN` to `"1"` and pin
`PF_TOOLCHAIN_TAG` / `PF_GITHUB_REPO` once a toolchain release exists.

## User loop (per iteration)

1. Download `ForgeSpike.ipa` from Codemagic artifacts.
2. Sign and install with your own method (unchanged).
3. First launch: SDK bundle downloads once. Then enable **airplane
   mode** for the spike run (offline proof).
4. Tap **Run spike build**. Watch gates S0→S3 in the log.
5. **Share log** and send the full text back. If S3 produced
   `HelloForge.ipa`, **Share IPA**, sign/install it, and confirm the
   hello screen launches — that launch is the spike's success criterion.
6. Also tap **Diagnostics test** once (Broken.swift must produce a
   readable error), and run the spike a second time in the same launch
   (S4 reentrancy check).

Report back: full log, whether HelloForge launched, any crash (and
whether the log survived). One variable changes per iteration.
