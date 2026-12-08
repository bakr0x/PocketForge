# Toolchain patches

Numbered patches applied by `ci/build_toolchain.sh` to pristine pinned
checkouts: `llvm/*.patch` against swiftlang/llvm-project,
`swift/*.patch` against swiftlang/swift.

Rules (docs/SWIFT_SPIKE_PLAN.md §2.4): every patch is ours, derived from
error messages or upstream code, with a one-line rationale in the patch
header. Nothing is copied from Nyxian (AGPL). Expected categories:
host-tool assumptions in CMake when host = iOS, the `swift/bridging`
header-root collision, plugin/macro spawning refusal, sandbox
filesystem assumptions.
