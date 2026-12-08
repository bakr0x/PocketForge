# PocketForge bootstrap + Swift spike plan

Prepared 2026-12-08 (Africa/Cairo). Status: awaiting Mahmood's decision.
Nothing here has been uploaded or built.

## Why this exists

PocketForge cannot build its own first version: the first IPA must be
compiled externally once, then Mahmood signs and installs it with his own
method. After that, builds happen on-device and user code never leaves the
phone. The open question was only *where* that one external build happens.

## The connection that removes the blocker

- GitHub Actions is unavailable: Mahmood's GitHub account has a billing
  lock, and making a repo public did not bypass it.
- Codemagic is already set up for OpenLog Camera: the account was created,
  linked to GitHub, scoped to his repo, with no payment details, and an
  OpenLog build was started there on 2026-12-08. The free tier (500 macOS
  minutes/month, as reported in chat) is far more than a bootstrap build
  needs.
- So the same Codemagic setup can produce PocketForge's first IPA. No
  GitHub billing fix and no new service signup needed.

## Decision Mahmood needs to make (explicitly)

Bootstrap means PocketForge's *own source code* goes to Codemagic once.
That is different from the product rule he set — projects he builds with
PocketForge are never uploaded anywhere — but it is still an upload of
code he owns, so it needs his explicit OK, not an assumption.

Options:
1. **Codemagic bootstrap (recommended):** reuse the OpenLog setup, one
   build, unsigned IPA out, he signs/installs, done. Fastest path to the
   Swift spike on his actual iPhone 17.
2. **Wait for GitHub billing fix:** same upload, slower, no benefit.
3. **No external build at all:** PocketForge stays a design + prototype;
   the on-device Swift question cannot be answered without a first IPA.

## Spike sequence once bootstrap is approved

Goal: answer the project's hardest unknown first — can the Swift frontend
run in-process inside a third-party iOS app and emit an object file on
device? (Research status: linked by XForge, not yet run end-to-end;
see `docs/TOOLCHAIN_RESEARCH.md`.)

1. Bootstrap IPA of the current SwiftUI skeleton via Codemagic; verify the
   unsigned IPA structure before handing it over; Mahmood signs/installs.
2. Confirm first-launch SDK bundle flow on device (download once, SHA-256
   verify, then offline), per his 2026-12-08 decision.
3. Minimal Swift spike: embed `swift::performFrontend`, compile a tiny
   SwiftUI source file on-device to an object file, link with lld, package
   via the existing Packager logic, export unsigned IPA.
4. Success criteria: the exported IPA, signed by Mahmood's method,
   installs and launches on the iPhone 17. Failure criteria are equally
   valuable: a clear frontend/SDK version-lock or memory wall tells us to
   reorder phases (C/ObjC first, Swift later) before more UI work.
5. Keep version triple locked: Swift frontend, LLVM/Clang, and SDK bundle
   must match exactly or the frontend rejects the SDK.

## Guardrails

- No Nyxian code (AGPL); clean-room on LLVM/Swift only.
- No certificate, JIT, or microkernel inside PocketForge; build-only.
- User project code never leaves the device; only PocketForge's own
  source is involved in the one-time bootstrap, and only with approval.
- Replies to Mahmood in Egyptian Arabic; minimize approval prompts —
  batch decisions into one clear choice.
