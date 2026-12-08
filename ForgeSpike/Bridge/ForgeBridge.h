// ForgeBridge — C interface between the Swift spike runner and the embedded
// compiler toolchain (clang / Swift frontend / ld64.lld), all called
// in-process as libraries. See docs/SWIFT_SPIKE_PLAN.md §3.
//
// When FORGE_TOOLCHAIN_AVAILABLE is not defined the bridge compiles to an
// honest stub: every entry point fails with a clear diagnostic. That lets
// us ship a UI-only ForgeSpike IPA first (validate signing/install and the
// SDK download flow), then link libPocketForgeToolchain.a in a later build
// by defining the macro — no Swift-side changes needed.
#ifndef FORGE_BRIDGE_H
#define FORGE_BRIDGE_H

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// True when the real toolchain libraries are linked into this build.
bool pf_toolchain_available(void);

/// Human-readable toolchain identity for the log header
/// (e.g. "clang+swift-frontend+lld (FORGE_TOOLCHAIN_AVAILABLE)" or "stub").
/// Returns a static string; do not free.
const char *pf_toolchain_description(void);

/// Gate S0: compile one C source file to an arm64 iOS Mach-O object with
/// clang in-process (CompilerInstance + EmitObjAction).
/// Returns 0 on success. On return, *diagnosticsOut (if non-NULL) holds a
/// malloc'd, NUL-terminated string with captured compiler diagnostics
/// (possibly empty); free it with pf_free_string().
int pf_clang_compile_c(const char *sourcePath,
                       const char *sysrootPath,
                       const char *outputObjectPath,
                       char **diagnosticsOut);

/// Gates S1/S2: run the Swift frontend in-process via
/// swift::performFrontend. `args` are the arguments AFTER "-frontend"
/// (the program name and "-frontend" itself must NOT be included —
/// including them makes the frontend reject the invocation).
/// Returns the frontend exit code (0 = success).
int pf_swift_frontend(const char *const *args, int argCount,
                      char **diagnosticsOut);

/// Gate S3: link with ld64.lld in-process via lld::lldMain (Mach-O
/// driver). `args[0]` is the program name ("ld64.lld"), as lld expects.
/// Returns the lld exit code (0 = success).
int pf_lld_link(const char *const *args, int argCount,
                char **diagnosticsOut);

/// Frees a diagnostics string returned by the functions above.
void pf_free_string(char *s);

#ifdef __cplusplus
}
#endif

#endif // FORGE_BRIDGE_H
