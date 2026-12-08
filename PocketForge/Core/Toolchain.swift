import Foundation

enum ToolchainError: Error, LocalizedError {
    case notBundled(phase: String)
    case compilationFailed(file: String, diagnostics: [Diagnostic])
    case linkFailed(diagnostics: [Diagnostic])

    var errorDescription: String? {
        switch self {
        case .notBundled(let phase):
            return "Compiler toolchain is not bundled yet (\(phase))."
        case .compilationFailed(let file, _):
            return "Compilation failed: \(file)"
        case .linkFailed:
            return "Linking failed."
        }
    }
}

/// In-process compiler/linker abstraction.
///
/// iOS forbids subprocesses, so real implementations link the compiler as a
/// library and call its driver directly on a background thread. Compilation
/// is ahead-of-time: no JIT, no debugger attach, no signing identity.
protocol Toolchain {
    var supportedLanguages: Set<SourceLanguage> { get }
    /// Compile one source file; returns the object file URL.
    func compile(step: CompileStep, context: BuildContext) async throws -> URL
    /// Link object files into an unsigned arm64 Mach-O; returns its URL.
    func link(step: LinkStep, context: BuildContext) async throws -> URL
}

/// Phase 0 stub: lets the full pipeline/UI run and fail honestly.
struct StubToolchain: Toolchain {
    let supportedLanguages: Set<SourceLanguage> = []

    func compile(step: CompileStep, context: BuildContext) async throws -> URL {
        throw ToolchainError.notBundled(phase: "Phase 1: embedded Clang/LLD")
    }

    func link(step: LinkStep, context: BuildContext) async throws -> URL {
        throw ToolchainError.notBundled(phase: "Phase 1: embedded Clang/LLD")
    }
}

/// Phase 1: LLVM/Clang + LLD linked statically, driver invoked in-process.
/// SDK headers and .tbd framework stubs are read from the app bundle.
struct EmbeddedClangToolchain: Toolchain {
    let supportedLanguages: Set<SourceLanguage> = [.c, .objectiveC, .cPlusPlus, .objectiveCPlusPlus]

    func compile(step: CompileStep, context: BuildContext) async throws -> URL {
        // TODO(Phase 1): call clang driver in-process with step.flags,
        // -isysroot context.sdkURL, output to context.intermediatesURL.
        throw ToolchainError.notBundled(phase: "Phase 1: embedded Clang/LLD")
    }

    func link(step: LinkStep, context: BuildContext) async throws -> URL {
        // TODO(Phase 1): invoke LLD (Mach-O flavor) in-process.
        // Output is deliberately left UNSIGNED for the user to sign.
        throw ToolchainError.notBundled(phase: "Phase 1: embedded Clang/LLD")
    }
}

/// Phase 2: Swift compiler frontend/driver in-process, precompiled stdlib
/// modules shipped in the app bundle.
struct EmbeddedSwiftToolchain: Toolchain {
    let supportedLanguages: Set<SourceLanguage> = [.swift]

    func compile(step: CompileStep, context: BuildContext) async throws -> URL {
        // TODO(Phase 2): invoke Swift driver in-process.
        throw ToolchainError.notBundled(phase: "Phase 2: embedded Swift")
    }

    func link(step: LinkStep, context: BuildContext) async throws -> URL {
        throw ToolchainError.notBundled(phase: "Phase 2: embedded Swift")
    }
}

/// Routes each compile step to the toolchain that supports its language.
struct CompositeToolchain: Toolchain {
    let toolchains: [Toolchain]
    var supportedLanguages: Set<SourceLanguage> {
        toolchains.reduce(into: []) { $0.formUnion($1.supportedLanguages) }
    }

    func compile(step: CompileStep, context: BuildContext) async throws -> URL {
        guard let toolchain = toolchains.first(where: {
            $0.supportedLanguages.contains(step.language)
        }) else {
            throw ToolchainError.notBundled(phase: "no toolchain for \(step.language.rawValue)")
        }
        return try await toolchain.compile(step: step, context: context)
    }

    func link(step: LinkStep, context: BuildContext) async throws -> URL {
        guard let toolchain = toolchains.first else {
            throw ToolchainError.notBundled(phase: "Phase 1: embedded Clang/LLD")
        }
        return try await toolchain.link(step: step, context: context)
    }
}
