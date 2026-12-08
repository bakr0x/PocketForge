# PocketForge SDK Bundle Specification

Status: decided 2026-12-08. On first launch PocketForge downloads a
ready-made, pruned iPhoneOS SDK bundle **once**, verifies and installs it
into its own container, and from then on works **fully offline**. This is
the only network operation PocketForge ever performs, and it only ever
*downloads* — user source code is never uploaded anywhere, at any point.

This document specifies the bundle contents, pruning rules, format,
install flow, update strategy, and failure handling. The bundle is
produced by `tools/make_sdk_bundle.py`; it is consumed on-device by
`PocketForge/Core/SDKManager.swift`.

---

## 1. Why a downloaded bundle (and not bundled-in-app or Xcode.xip import)

- **Not inside the IPA:** the pruned SDK is ~460 MB installed. Shipping it
  inside PocketForge would make every PocketForge update a ~half-gigabyte
  download and couple SDK updates to app updates.
- **Not Xcode.xip import:** cleanest legally (see §9), but it asks the user
  to obtain a multi-GB Xcode archive and move it onto the phone, then
  burns minutes of CPU and ~1.5 GB of transient disk extracting it
  on-device. That was the alternative; the user chose download-once UX.
- **Download once, offline forever:** after install, no network is needed
  or used. Builds, imports, and packaging are all local. The setup screen
  says exactly this, because it is the privacy promise of the app.

## 2. What the bundle contains

The bundle is a pruned copy of one `iPhoneOS.sdk` plus the Swift/clang
resource pieces the embedded toolchain needs, laid out as a normal SDK
sysroot so clang/swift-frontend/ld64.lld can consume it with
`-isysroot <installed path>`:

```
<installed SDK root>/
├── manifest.json                  ← bundle manifest (§5)
├── SDKSettings.plist              ← SDK version identity (kept verbatim)
├── SDKSettings.json               ← if present in source SDK
├── System/Library/Frameworks/
│   └── <Name>.framework/
│       ├── Headers/…              ← public headers
│       ├── Modules/
│       │   ├── module.modulemap
│       │   └── <Name>.swiftmodule/…   ← .swiftinterface (+ .swiftmodule)
│       └── <Name>.tbd             ← link stub (text symbol list)
└── usr/
    ├── include/…                  ← C/C++ headers, module maps
    └── lib/
        ├── *.tbd                  ← libSystem, libc++, libobjc, …
        ├── swift/…                ← .swiftinterface/.swiftmodule/.tbd
        ├── swift_static/…         ← static Swift runtime archives
        └── clang/<version>/
            ├── include/…          ← clang builtin headers
            └── lib/darwin/*.a     ← compiler-rt (libclang_rt.ios.a, …)
```

Kept, specifically:

| Piece | Why |
| --- | --- |
| Framework `Headers/` | Clang/ObjC compilation, Swift ClangImporter |
| Framework `Modules/` (modulemap + `.swiftinterface`/`.swiftmodule`) | Swift imports of system frameworks |
| Framework-root `*.tbd` | ld64.lld links against stubs; no real dylibs needed |
| `usr/include/**` | libc/libc++/POSIX headers |
| `usr/lib/*.tbd` | Linking libSystem, libc++, etc. |
| `usr/lib/swift/**` (interfaces, modules, tbds) | Swift stdlib + overlay modules |
| `usr/lib/swift_static/*.a` | Static Swift runtime / back-deployment libs |
| `usr/lib/clang/<v>/include`, `…/lib/darwin/*.a` | Clang builtin headers, compiler-rt |
| `SDKSettings.plist/.json` | Version identity the toolchain checks |

All public frameworks are kept (no framework allowlist): an allowlist
would be smaller but breaks "build any code" the first time a project
imports an unlisted framework.

## 3. What is stripped

Everything not needed to compile+link an arm64 iOS app:

- **Other platforms entirely** — the source is `iPhoneOS.sdk` only; no
  simulator, macOS, watchOS, tvOS, or Mac Catalyst slices.
- **`System/Library/PrivateFrameworks/`** — private API surface; out of
  scope for v1 (revisit only if sideload-only use ever demands it).
- **Real binaries** — `*.dylib` and framework executables. The SDK ships
  `.tbd` stubs for these; the real code lives in the device's dyld cache.
- **Docs and metadata** — `usr/share/**` (man pages, docsets), `*.docc`,
  `*.md`, `*.html`, `*.strings`, `*.nib`, `*.storyboardc`, asset catalogs
  shipped inside frameworks.
- **Host tools** — `usr/bin/**`, `Developer/**`: nothing in the bundle is
  ever executed; the toolchain is linked into PocketForge itself.
- **Debug payloads** — `*.dSYM`, `*.bcsymbolmap`, `*.swiftinterface`
  variants for other architectures are kept only where they are the
  arm64 device interface (the SDK is single-platform, so this is mostly
  automatic).
- **Prebuilt PCM/module caches** — regenerated on-device if needed;
  shipping them bloats the bundle and risks version skew.

These rules are implemented as an **allowlist** in
`tools/make_sdk_bundle.py` (`keep_file`): anything not explicitly kept is
dropped. Allowlist, not denylist — a new Xcode SDK adding junk directories
must not silently bloat or break the bundle.

## 4. Sizes (estimates)

Based on the pruned-bundle figures in `TOOLCHAIN_RESEARCH.md` §4
(XForge's comparable bundle ≈ 460 MB):

| Quantity | Estimate |
| --- | --- |
| Installed (extracted) size | ~400–500 MB |
| Download size (`.tar.gz`) | ~150–250 MB (headers/interfaces compress well) |
| Transient disk during install | download + extracted + staging ≈ 1.0–1.2 GB peak |
| Required free space gate | download size + 2× extracted size (checked before starting) |

The setup screen shows the real download size from the bundle descriptor
(§5) before the user taps Download — no surprise half-gigabyte.

## 5. Bundle format

One file: `pocketforge-sdk-<sdkVersion>-<bundleVersion>.tar.gz`
(e.g. `pocketforge-sdk-27.0-1.tar.gz`), a gzipped tar with deterministic
entries (sorted paths, zeroed mtime/uid/gid) so identical inputs produce
identical archives. Archive root contains `manifest.json` plus the SDK
tree from §2.

`manifest.json` schema (format version 1):

```json
{
  "formatVersion": 1,
  "bundleVersion": 1,
  "sdkVersion": "27.0",
  "platform": "iPhoneOS",
  "architecture": "arm64",
  "toolchain": {
    "swiftVersion": "6.x",
    "llvmVersion": "…",
    "clangVersion": "…"
  },
  "minAppVersion": "1.0",
  "createdAt": "2026-12-08T00:00:00Z",
  "fileCount": 12345,
  "totalBytes": 482344960,
  "files": [
    { "path": "usr/include/stdio.h", "size": 1234, "sha256": "…" }
  ]
}
```

- `files[]` lists **every** payload file (not `manifest.json` itself)
  with size and per-file SHA-256, sorted by path. Symlinks are recorded
  with `"type": "symlink"` and `"target"` instead of a hash.
- `totalBytes` is the uncompressed payload size; `fileCount` its count.
- The bundling tool also writes a **sidecar** `<bundle>.manifest.json`
  next to the archive: the same manifest plus `archiveBytes` and
  `archiveSha256`. The sidecar (or values baked into the app release) is
  what the app uses to show download size and verify the archive before
  extraction; the in-archive manifest is the authority for per-file
  verification after extraction.

### Version-locking triple

Swift frontend, LLVM/Clang, and SDK are version-locked: the Swift
frontend rejects SDKs whose `.swiftinterface` files were produced by an
incompatible Swift (`this SDK is not supported by the compiler`), and
clang module formats skew similarly. Therefore:

- A bundle is built for exactly one (Swift, LLVM, SDK) triple, recorded
  in `manifest.toolchain` + `sdkVersion`.
- Each PocketForge release declares the triple it was built against.
  `SDKManager` refuses a bundle whose triple doesn't match the app's
  expectation, and refuses if `minAppVersion` > running app version.
- Updating the SDK means shipping a new bundle **and**, if the triple
  changed, a new PocketForge build. There is no mix-and-match.

## 6. Download / verify / extract / install flow

State machine (`SDKManager.State`):
`notInstalled → downloading(progress) → verifying → extracting → ready`,
with `failed(reason)` reachable from any step and retry returning to
`notInstalled` (or resuming, below).

1. **Preflight.** Check free disk space (≥ archive size + 2× extracted
   size, from the descriptor). If insufficient, fail before downloading
   a byte, with the numbers in the message.
2. **Download.** `URLSession` **background** download task, so locking
   the phone or switching apps doesn't kill a 200 MB transfer. Progress
   is published to the setup view. On interruption (network loss, user
   cancel), resume data is persisted in the container; the next attempt
   resumes instead of restarting. The partial file is never treated as
   installed.
3. **Verify archive.** SHA-256 of the downloaded archive must match the
   expected `archiveSha256` from the release descriptor. Mismatch →
   delete archive + resume data, `failed(.checksumMismatch)`, offer
   re-download. (Transport is HTTPS; the hash guards against truncated
   or substituted payloads regardless of host.)
4. **Extract to staging.** Extract into
   `…/SDK/.staging-<bundleVersion>/`, never directly over a live SDK.
   Extraction sits behind the `SDKArchiveExtractor` protocol; the archive
   reader implementation is a stub for now (throws `notImplemented`
   honestly) — a tar/gzip reader is a Phase 1 deliverable. Extraction
   must refuse absolute paths and `../` traversal entries.
5. **Verify payload.** Parse `manifest.json`; check format version,
   version-locking triple, and `minAppVersion`; then SHA-256 every file
   in `files[]` and confirm sizes. Any mismatch → delete staging,
   `failed(.manifestMismatch)`. The previously installed SDK, if any,
   is untouched throughout.
6. **Atomic install.** Rename staging to `…/SDK/<sdkVersion>-<bundleVersion>/`
   (same volume → atomic rename), then flip the "current" pointer
   (`…/SDK/current.json` written via write-to-temp + rename, recording
   the installed directory + manifest summary). Only now is state
   `ready`. A crash anywhere before the pointer flip leaves the old SDK
   (or no SDK) fully intact.
7. **Cleanup.** Delete the downloaded archive and resume data; mark the
   SDK directory excluded from iCloud/computer backup (it is
   re-downloadable; backing up half a gigabyte helps no one).

### Storage location

```
<Application Support>/PocketForge/SDK/
├── current.json                  ← pointer to installed bundle
├── 27.0-1/                       ← installed SDK (sysroot)
│   ├── manifest.json
│   └── System/… usr/…
├── .staging-2/                   ← transient, during install/update
└── .download/                    ← transient archive + resume data
```

Application Support (not Documents: it's not user content; not Caches:
the OS must not purge it under storage pressure and silently break
offline builds).

## 7. Update strategy

- PocketForge checks for a newer bundle **only when the user asks**
  (Settings → SDK → Check for updates) or when a new app version declares
  a new required triple. No background polling: offline means offline.
- An update downloads and installs side-by-side into a new versioned
  directory, verifies fully, then flips `current.json`. The previous
  version is kept until the new one has completed one successful build,
  then deleted (rollback = flip the pointer back).
- If an app update changes the required triple and the installed bundle
  no longer matches, the app returns to the setup flow on next launch
  with an explanation, rather than failing builds mysteriously.

## 8. Failure handling

| Failure | Behaviour |
| --- | --- |
| No network on first launch | Setup screen explains one-time download; retry button. Rest of app (import/detect/package) remains usable via "Continue without SDK" — builds fail honestly until SDK is ready. |
| Download interrupted | Resume data persisted; next attempt resumes. |
| Archive checksum mismatch | Delete archive, fail loudly, offer re-download. Never extract unverified bytes. |
| Insufficient disk | Fail at preflight with required vs available numbers. |
| Extraction error / traversal entry | Delete staging, keep old SDK, report. |
| Manifest/triple/version mismatch | Delete staging, keep old SDK, report expected vs found. |
| Per-file hash mismatch | Delete staging, keep old SDK, name the file. |
| Crash/power loss mid-install | Staging dir is orphaned and cleaned on next launch; `current.json` still points at the intact old SDK (or nothing). |
| Corrupted installed SDK (detected at build time) | Offer re-download/reinstall from Settings; builds refuse to run against a manifest that doesn't verify. |

## 9. Licensing note — read this before hosting a bundle

Apple does **not** license redistribution of the iOS SDK. The SDK is
provided under the Xcode/Apple Developer license for use on Apple
hardware in developing software for Apple platforms; re-hosting its
headers, `.tbd` stubs, and `.swiftinterface` files as a downloadable
bundle is a **gray area** — common in the sideloading/jailbreak scene
(Nyxian and XForge both download SDK resources on first launch, and
public SDK mirrors have existed for years), but common is not the same
as licensed. If Apple ever objected, the bundle host would be the
target. Mitigations, in order of importance:

1. **Hosting choice is the user's.** PocketForge ships with a
   configurable bundle URL; where the bundle lives (personal server,
   private release asset, LAN) is the operator's decision and risk.
   For a personal tool this is a pragmatic posture; for public
   distribution it would need rethinking.
2. **Build the bundle only from a legitimately obtained Xcode** (your
   own download from Apple), using `tools/make_sdk_bundle.py`. Never
   scrape or re-host someone else's bundle of unknown provenance.
3. **No Apple branding.** The bundle and setup UI must not use Apple
   logos, "Xcode" or "iOS SDK" as product names, or imply endorsement.
   Descriptive references ("iPhoneOS 27.0 SDK components") only.
4. **Prune to the minimum** (§3): distribute only what compilation
   strictly needs, nothing more.
5. **Keep the clean path available.** The architecture (manifest,
   verify, atomic install) is identical if the bundle source later
   becomes "user imports Xcode.xip and we extract on-device" — that
   route redistributes nothing and remains the documented fallback if
   hosting ever becomes a problem.

This is a risk note, not legal advice.

## 10. Tooling

`tools/make_sdk_bundle.py` builds a bundle from a local SDK directory:

```
python3 tools/make_sdk_bundle.py /path/to/iPhoneOS27.0.sdk \
    --sdk-version 27.0 --swift-version 6.x --llvm-version … \
    --bundle-version 1 --min-app-version 1.0 \
    -o pocketforge-sdk-27.0-1.tar.gz
```

It applies the §3 allowlist, writes `manifest.json` with per-file
SHA-256, produces the deterministic `.tar.gz`, writes the sidecar
manifest with archive size/hash, and prints a summary. `--self-test`
builds a fake SDK tree and verifies pruning + hashes end-to-end.
