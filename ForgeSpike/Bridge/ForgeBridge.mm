// ForgeBridge implementation. Two shapes, selected at compile time:
//
//   FORGE_TOOLCHAIN_AVAILABLE defined
//     Real calls into statically linked clang / Swift frontend / lld
//     libraries (libPocketForgeToolchain.a, produced by the Codemagic
//     `toolchain` workflow — see ci/build_toolchain.sh). Header search
//     paths must include the toolchain tarball's two header roots
//     (include-generated/ BEFORE include/; docs/SWIFT_SPIKE_PLAN.md §2.4).
//
//   not defined (default)
//     Honest stub. The app builds, installs, downloads the SDK and runs
//     the UI; every gate fails with a named reason. This is deliberate:
//     validate signing/install first, link the toolchain second.
//
// Diagnostics: compiler frontends write to stderr. Around every real call
// we dup2() stderr onto a temp file (serial queue on the Swift side
// guarantees no concurrent capture), restore it afterwards, and hand the
// captured text back. The spike log file itself is separate and
// append-only, so a crash mid-compile leaves the log intact.

#import "ForgeBridge.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <unistd.h>
#include <fcntl.h>

namespace {

char *dupCString(const std::string &s) {
    char *copy = static_cast<char *>(std::malloc(s.size() + 1));
    if (copy) {
        std::memcpy(copy, s.data(), s.size());
        copy[s.size()] = '\0';
    }
    return copy;
}

void setDiagnostics(char **out, const std::string &text) {
    if (out) *out = dupCString(text);
}

/// RAII stderr capture to a temp file. Not thread-safe by design: the
/// spike runner serializes all bridge calls on one queue.
struct StderrCapture {
    int savedFd = -1;
    int tempFd = -1;
    std::string path;

    bool captureFailed = false;

    StderrCapture() {
        const char *tmp = std::getenv("TMPDIR");
        std::string tmplStr = std::string(tmp ? tmp : "/tmp") +
                              "/pf-diagnostics-XXXXXX";
        std::vector<char> tmpl(tmplStr.begin(), tmplStr.end());
        tmpl.push_back('\0');
        tempFd = mkstemp(tmpl.data());
        if (tempFd < 0) captureFailed = true;
        if (tempFd >= 0) {
            path = tmpl.data();
            std::fflush(stderr);
            savedFd = dup(STDERR_FILENO);
            dup2(tempFd, STDERR_FILENO);
        }
    }

    std::string finish() {
        std::string text;
        if (savedFd >= 0) {
            std::fflush(stderr);
            dup2(savedFd, STDERR_FILENO);
            close(savedFd);
            savedFd = -1;
        }
        if (tempFd >= 0) {
            lseek(tempFd, 0, SEEK_SET);
            char buf[4096];
            ssize_t n;
            while ((n = read(tempFd, buf, sizeof(buf))) > 0) {
                text.append(buf, static_cast<size_t>(n));
            }
            close(tempFd);
            tempFd = -1;
            unlink(path.c_str());
        }
        if (captureFailed)
            text += "pf: stderr capture unavailable (mkstemp failed)\n";
        return text;
    }

    ~StderrCapture() {
        if (savedFd >= 0 || tempFd >= 0) (void)finish();
    }
};

#ifndef FORGE_TOOLCHAIN_AVAILABLE
const char *kStubMessage =
    "FORGE_TOOLCHAIN_AVAILABLE is not defined in this build: the embedded "
    "clang/Swift-frontend/lld libraries are not linked yet. This is the "
    "UI-only spike build — signing/install and the SDK download flow can "
    "be validated, but no gate can pass. Build with the toolchain "
    "tarball (ci/build_toolchain.sh) and PF_WITH_TOOLCHAIN=1.";
#endif

} // namespace

extern "C" {

bool pf_toolchain_available(void) {
#ifdef FORGE_TOOLCHAIN_AVAILABLE
    return true;
#else
    return false;
#endif
}

const char *pf_toolchain_description(void) {
#ifdef FORGE_TOOLCHAIN_AVAILABLE
    return "clang + swift-frontend + ld64.lld, in-process "
           "(FORGE_TOOLCHAIN_AVAILABLE)";
#else
    return "stub (no toolchain libraries linked)";
#endif
}

void pf_free_string(char *s) { std::free(s); }

} // extern "C"

#ifdef FORGE_TOOLCHAIN_AVAILABLE

// ---------------------------------------------------------------------------
// Real toolchain calls. Header/API details are version-sensitive across
// Swift/LLVM releases; TODO(ci-iteration) marks the spots most likely to
// need adjustment against the pinned refs (docs/SWIFT_SPIKE_PLAN.md §2.1).
// ---------------------------------------------------------------------------

// ObjC++ predefines IBAction/IBOutlet macros that collide with clang's
// generated AttrList.inc/Attrs.inc identifiers.
#undef IBAction
#undef IBOutlet
#undef IBInspectable
#include "clang/CodeGen/CodeGenAction.h"
#include "clang/Frontend/CompilerInstance.h"
#include "clang/Frontend/CompilerInvocation.h"
#include "clang/Basic/Diagnostic.h"
#include "clang/Basic/DiagnosticOptions.h"
#include "clang/Frontend/TextDiagnosticPrinter.h"
#include "llvm/Support/raw_ostream.h"

#include "lld/Common/Driver.h"
LLD_HAS_DRIVER(macho)

// TODO(ci-iteration): performFrontend's declaration header has moved
// between releases (swift/Frontend/Frontend.h in recent Swift). Confirm
// against the pinned swiftlang/swift checkout; signature is
//   int performFrontend(llvm::ArrayRef<const char *> Args,
//                       const char *Argv0, void *MainAddr,
//                       llvm::raw_ostream &PrintStats,
//                       llvm::raw_ostream &PrintDiags, ...)
// in namespace swift, with trailing parameters varying by release.
#undef IBAction
#undef IBOutlet
#undef IBInspectable
#include "swift/FrontendTool/FrontendTool.h"
#include "swift/Basic/LLVMInitialize.h"
#include <mutex>

namespace {
void pfInitializeLLVMOnce() {
    static std::once_flag flag;
    std::call_once(flag, [] { INITIALIZE_LLVM(); });
}
} // namespace

#include <vector>

extern "C" int pf_clang_compile_c(const char *sourcePath,
                                  const char *sysrootPath,
                                  const char *outputObjectPath,
                                  char **diagnosticsOut) {
    pfInitializeLLVMOnce();
    StderrCapture capture;
    int result = 1;
    std::string diagText;
    {
        using namespace clang;
        auto invocation = std::make_shared<CompilerInvocation>();
        clang::DiagnosticOptions diagOpts;
        auto diagIDs = llvm::makeIntrusiveRefCnt<clang::DiagnosticIDs>();
        llvm::raw_string_ostream diagOS(diagText);
        clang::TextDiagnosticPrinter printer(diagOS, diagOpts);
        clang::DiagnosticsEngine diags(diagIDs, diagOpts, &printer, false);
        // cc1 args: CreateFromArgs takes the driver's CCArgs verbatim,
        // whose first element is "-cc1" (no program name).
        std::vector<const char *> args = {
            "-cc1",
            "-triple", "arm64e-apple-ios17.0",
            "-emit-obj",
            "-o", outputObjectPath,
            "-isysroot", sysrootPath,
            sourcePath,
        };
        // TODO(ci-iteration): CreateFromArgs signature (ArrayRef<const
        // char*> + DiagnosticsEngine&) is stable in recent clang; older
        // refs want (CompilerInvocation&, ArrayRef, DiagnosticsEngine&).
        if (clang::CompilerInvocation::CreateFromArgs(*invocation, args, diags)) {
            clang::CompilerInstance instance(std::move(invocation));
            instance.createDiagnostics(&printer, false);
            clang::EmitObjAction action;
            result = instance.ExecuteAction(action) ? 0 : 1;
        }
        diagOS.flush();
    }
    setDiagnostics(diagnosticsOut, capture.finish() + diagText);
    return result;
}

extern "C" int pf_swift_frontend(const char *const *args, int argCount,
                                 char **diagnosticsOut) {
    if (!args || argCount <= 0) {
        setDiagnostics(diagnosticsOut, "pf_swift_frontend: empty argv");
        return 1;
    }
    // args exclude the program name and "-frontend" (see header comment).
    pfInitializeLLVMOnce();
    StderrCapture capture;
    std::vector<const char *> argv(args, args + argCount);
    // TODO(ci-iteration): trailing performFrontend parameters
    // (stats/diagnostics streams, LLVM context setup) differ by Swift
    // release; adjust to the pinned ref. MainAddr is used for symbol
    // lookup of the host binary — pass this function's address.
    int result = swift::performFrontend(
        argv, "swift-frontend",
        reinterpret_cast<void *>(&pf_swift_frontend), nullptr);
    setDiagnostics(diagnosticsOut, capture.finish());
    return result;
}

extern "C" int pf_lld_link(const char *const *args, int argCount,
                           char **diagnosticsOut) {
    if (!args || argCount <= 0) {
        setDiagnostics(diagnosticsOut, "pf_lld_link: empty argv");
        return 1;
    }
    // args[0] is "ld64.lld", as lld expects.
    pfInitializeLLVMOnce();
    StderrCapture capture;
    std::vector<const char *> argv(args, args + argCount);
    // TODO(ci-iteration): lldMain gained a DriverDef list parameter in
    // newer LLVM; older refs take (args, stdout, stderr, drivers) with
    // a different driver-list type. Confirm against pinned llvm-project.
    // Mach-O driver only: the toolchain build does not build the ELF/COFF
    // lld drivers (AArch64 + Darwin only, plan §2.2).
    lld::Result r = lld::lldMain(argv, llvm::outs(), llvm::errs(),
                                 {{lld::Darwin, &lld::macho::link}});
    setDiagnostics(diagnosticsOut, capture.finish());
    return r.retCode;
}

#else // stub

extern "C" int pf_clang_compile_c(const char *, const char *, const char *,
                                  char **diagnosticsOut) {
    setDiagnostics(diagnosticsOut, kStubMessage);
    return 1;
}

extern "C" int pf_swift_frontend(const char *const *, int,
                                 char **diagnosticsOut) {
    setDiagnostics(diagnosticsOut, kStubMessage);
    return 1;
}

extern "C" int pf_lld_link(const char *const *, int,
                           char **diagnosticsOut) {
    setDiagnostics(diagnosticsOut, kStubMessage);
    return 1;
}

#endif // FORGE_TOOLCHAIN_AVAILABLE
