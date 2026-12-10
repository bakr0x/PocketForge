import Foundation
import Darwin

/// Runs gates S0–S3 from docs/SWIFT_SPIKE_PLAN.md §1/§3 in sequence,
/// streaming a timestamped, append-only log to screen and to a file in
/// the container. All bridge calls happen on one serial queue (the
/// bridge's stderr capture is not thread-safe, and the frontend/lld
/// global-state question is exactly what gate S4 measures).
@MainActor
final class SpikeRunner: ObservableObject {
    @Published private(set) var logText = ""
    @Published private(set) var isRunning = false
    @Published private(set) var producedIPA: URL?
    @Published private(set) var lastGateSummary = "not run yet"

    private let queue = DispatchQueue(label: "com.pocketforge.spike",
                                      qos: .userInitiated)
    nonisolated(unsafe) private var logHandle: FileHandle?

    /// Log lives in Documents so it survives crashes and is shareable.
    nonisolated var logFileURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask)[0]
        return docs.appendingPathComponent("spike-log.txt")
    }

    nonisolated private var workDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory,
                                            in: .userDomainMask)[0]
        return docs.appendingPathComponent("SpikeWork", isDirectory: true)
    }

    // MARK: - Public actions

    /// Full S0→S3 sequence. Stops at the first failed gate: each gate is
    /// a precondition for the next, and the log's last SPIKE line is the
    /// triage signal.
    func runSpike(sdkURL: URL?) {
        guard !isRunning else { return }
        isRunning = true
        producedIPA = nil
        queue.async { [weak self] in
            guard let self else { return }
            let ok = self.runGates(sdkURL: sdkURL)
            Task { @MainActor in
                self.isRunning = false
                self.lastGateSummary = ok ? "S3 passed — IPA produced"
                                          : "stopped at a failed gate (see log)"
            }
        }
    }

    /// Diagnostics test: compile Broken.swift, expect a clean error.
    func runDiagnosticsTest(sdkURL: URL?) {
        guard !isRunning else { return }
        isRunning = true
        queue.async { [weak self] in
            guard let self else { return }
            self.beginLog()
            self.log("Diagnostics test: compiling Broken.swift (must fail cleanly)")
            if let sdkURL, let src = self.prepareSources() {
                let broken = src.appendingPathComponent("Broken.swift")
                let out = self.workDir.appendingPathComponent("Broken.o")
                let args = Self.swiftFrontendArgs(
                    moduleName: "Broken", sdkURL: sdkURL,
                    sources: [broken], objectOutput: out,
                    moduleOutput: nil)
                let (code, diags) = Self.callSwiftFrontend(args)
                self.log("gate=diagnostics exit=\(code) diagBytes=\(diags.utf8.count)")
                self.log("frontend exit=\(code) (non-zero expected)")
                self.logDiagnostics(diags)
                self.log(code != 0 && !diags.isEmpty
                         ? "SPIKE diagnostics=PASS"
                         : "SPIKE diagnostics=FAIL (crash or silence is a finding)")
            } else {
                self.log("SPIKE diagnostics=SKIPPED (SDK not ready or sources missing)")
            }
            self.endLog()
            Task { @MainActor in self.isRunning = false }
        }
    }

    // MARK: - Gate sequence (serial queue)

    private nonisolated func runGates(sdkURL: URL?) -> Bool {
        beginLog()
        defer { endLog() }
        log("ForgeSpike run \(Self.timestamp())")
        log("toolchain: \(String(cString: pf_toolchain_description()))")
        log("device thermal=\(Self.thermalName()) "
            + "availableMB=\(Self.availableMemoryMB())")

        guard pf_toolchain_available() else {
            log("SPIKE gate=S0 result=FAIL reason=toolchain-not-linked "
                + "(UI-only build; see ForgeBridge.h)")
            return false
        }
        guard let sdkURL else {
            log("SPIKE gate=S0 result=FAIL reason=sdk-not-ready "
                + "(finish the one-time SDK download first)")
            return false
        }
        log("sysroot: \(sdkURL.path)")
        guard let srcDir = prepareSources() else {
            log("SPIKE gate=S0 result=FAIL reason=bundled-sources-missing")
            return false
        }
        let buildDir = workDir.appendingPathComponent("build", isDirectory: true)
        try? FileManager.default.createDirectory(at: buildDir,
                                                 withIntermediateDirectories: true)

        // S0 — clang smoke.
        let smokeO = buildDir.appendingPathComponent("Smoke.o")
        guard runGate("S0", {
            let (code, diags) = Self.callClang(
                source: srcDir.appendingPathComponent("Smoke.c"),
                sysroot: sdkURL, output: smokeO)
            log("gate=S0 exit=\(code) diagBytes=\(diags.utf8.count)")
            logDiagnostics(diags)
            return code == 0 && Self.isArm64MachO(smokeO)
        }) else { return false }

        // S1 — trivial Swift, Foundation only.
        let trivialO = buildDir.appendingPathComponent("Trivial.o")
        guard runGate("S1", {
            let args = Self.swiftFrontendArgs(
                moduleName: "Trivial", sdkURL: sdkURL,
                sources: [srcDir.appendingPathComponent("Trivial.swift")],
                objectOutput: trivialO, moduleOutput: nil)
            log("frontend args: \(args.joined(separator: " "))")
            let (code, diags) = Self.callSwiftFrontend(args)
            log("gate=S1 exit=\(code) diagBytes=\(diags.utf8.count)")
            logDiagnostics(diags)
            return code == 0 && FileManager.default.fileExists(atPath: trivialO.path)
        }) else { return false }

        // S2 — SwiftUI hello, whole-module.
        let helloO = buildDir.appendingPathComponent("HelloForge.o")
        let helloModule = buildDir.appendingPathComponent("HelloForge.swiftmodule")
        guard runGate("S2", {
            let args = Self.swiftFrontendArgs(
                moduleName: "HelloForge", sdkURL: sdkURL,
                sources: [srcDir.appendingPathComponent("HelloForgeApp.swift"),
                          srcDir.appendingPathComponent("ContentView.swift")],
                objectOutput: helloO, moduleOutput: helloModule)
            log("frontend args: \(args.joined(separator: " "))")
            let (code, diags) = Self.callSwiftFrontend(args)
            log("gate=S2 exit=\(code) diagBytes=\(diags.utf8.count)")
            logDiagnostics(diags)
            return code == 0
                && FileManager.default.fileExists(atPath: helloO.path)
                && FileManager.default.fileExists(atPath: helloModule.path)
        }) else { return false }

        // S3 — link with ld64.lld + package unsigned IPA.
        var ipaURL: URL?
        let s3 = runGate("S3", {
            let exe = buildDir.appendingPathComponent("HelloForge")
            let args = Self.lldArgs(sdkURL: sdkURL, objects: [helloO],
                                    output: exe)
            log("lld args: \(args.joined(separator: " "))")
            let (code, diags) = Self.callLLD(args)
            log("gate=S3 exit=\(code) diagBytes=\(diags.utf8.count)")
            logDiagnostics(diags)
            guard code == 0, Self.isArm64MachO(exe) else { return false }
            var settings = BuildSettings()
            settings.appName = "HelloForge"
            settings.bundleIdentifier = "com.pocketforge.helloforge"
            settings.minimumOSVersion = "17.0"
            do {
                ipaURL = try Packager().package(Packager.Input(
                    settings: settings, executableURL: exe, resources: [],
                    existingInfoPlist: nil, outputDirectory: workDir))
                return ipaURL != nil
            } catch {
                log("packaging failed: \(error)")
                return false
            }
        })
        if s3, let ipaURL {
            log("produced unsigned IPA: \(ipaURL.path) "
                + "(\(Self.fileSizeMB(ipaURL)) MB) — share it out, sign, "
                + "install, confirm the hello screen launches")
            Task { @MainActor in self.producedIPA = ipaURL }
        }
        return s3
    }

    /// Times one gate and emits the structured SPIKE line the plan asks
    /// for: gate, seconds, peak MB, thermal state.
    private nonisolated func runGate(_ name: String,
                                     _ body: () -> Bool) -> Bool {
        let start = Date()
        let rssBefore = Self.residentMemoryMB()
        let ok = body()
        let seconds = Date().timeIntervalSince(start)
        // Peak RSS is sampled after the gate; the frontend's true peak
        // may be higher mid-call. Good enough for the ≤2 GB tripwire,
        // and S5 instrumentation can refine it.
        let rssAfter = Self.residentMemoryMB()
        log(String(format: "SPIKE gate=%@ result=%@ seconds=%.2f "
                   + "rssMB=%d->%d availableMB=%d thermal=%@",
                   name, ok ? "PASS" : "FAIL", seconds,
                   rssBefore, rssAfter, Self.availableMemoryMB(),
                   Self.thermalName()))
        flushLog()
        return ok
    }

    // MARK: - Argument builders (pure, unit-testable off-device)

    /// Arguments AFTER "-frontend" — program name and "-frontend" itself
    /// must not be included (plan §2.4/§3).
    nonisolated static func swiftFrontendArgs(
        moduleName: String, sdkURL: URL, sources: [URL],
        objectOutput: URL, moduleOutput: URL?
    ) -> [String] {
        var args = [
            "-emit-object", "-whole-module-optimization", "-parse-as-library",
            "-strict-implicit-module-context",
            "-module-name", moduleName,
            "-target", "arm64e-apple-ios17.0",
            "-sdk", sdkURL.path,
            "-resource-dir",
            sdkURL.appendingPathComponent("usr/lib/swift").path,
            "-Xcc", "-fmodule-map-file=" + sdkURL.path + "/usr/lib/swift/shims/module.modulemap",
            "-Xcc", "-I" + sdkURL.path + "/usr/lib/swift/shims",
            "-o", objectOutput.path,
        ]
        if let moduleOutput {
            args += ["-emit-module-path", moduleOutput.path]
        }
        // Never -load-plugin-executable: if the frontend demands a plugin
        // for SwiftUI basics, that demand is a spike finding, logged
        // verbatim from diagnostics (plan §3).
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!.appendingPathComponent("pf-module-cache")
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        args += ["-module-cache-path", cacheDir.path]
        args += sources.map(\.path)
        return args
    }

    /// Explicit framework/lib list; do not trust autolink alone (plan §3).
    nonisolated static func lldArgs(sdkURL: URL, objects: [URL],
                                    output: URL) -> [String] {
        var args = [
            "ld64.lld",
            "-arch", "arm64e",
            "-platform_version", "ios", "17.0", "27.0",
            "-syslibroot", sdkURL.path,
            "-dead_strip",
            "-rpath", "@executable_path/Frameworks",
        ]
        args += objects.map(\.path)
        for framework in ["SwiftUI", "UIKit", "Foundation",
                          "CoreGraphics", "Combine"] {
            args += ["-framework", framework]
        }
        // Static Swift runtime from the SDK bundle (docs/SDK_BUNDLE.md §2).
        // TODO(spike-iteration): exact archive set is the first thing to
        // adjust from S3 link errors; keep changes one-variable-at-a-time.
        let swiftStatic = sdkURL.appendingPathComponent("usr/lib/swift")
        args += ["-L\(swiftStatic.path)",
                 "-lswiftCore", "-lswiftFoundation", "-lswiftDispatch",
                 "-lswiftObjectiveC", "-lswiftos", "-lswiftUIKit",
                 "-lswiftCoreGraphics"]
        args += ["-lSystem", "-lobjc", "-lc++"]
        args += ["-o", output.path]
        return args
    }

    // MARK: - Bridge calls

    private nonisolated static func callClang(
        source: URL, sysroot: URL, output: URL
    ) -> (Int32, String) {
        var diags: UnsafeMutablePointer<CChar>?
        let code = pf_clang_compile_c(source.path, sysroot.path,
                                      output.path, &diags)
        return (code, takeDiagnostics(&diags))
    }

    private nonisolated static func callSwiftFrontend(
        _ args: [String]
    ) -> (Int32, String) {
        var diags: UnsafeMutablePointer<CChar>?
        let code = withCStrings(args) { argv in
            pf_swift_frontend(argv, Int32(args.count), &diags)
        }
        return (code, takeDiagnostics(&diags))
    }

    private nonisolated static func callLLD(
        _ args: [String]
    ) -> (Int32, String) {
        var diags: UnsafeMutablePointer<CChar>?
        let code = withCStrings(args) { argv in
            pf_lld_link(argv, Int32(args.count), &diags)
        }
        return (code, takeDiagnostics(&diags))
    }

    private nonisolated static func takeDiagnostics(
        _ diags: inout UnsafeMutablePointer<CChar>?
    ) -> String {
        guard let diags else { return "" }
        defer { pf_free_string(diags) }
        return String(cString: diags)
    }

    private nonisolated static func withCStrings<R>(
        _ strings: [String],
        _ body: ([UnsafePointer<CChar>?]) -> R
    ) -> R {
        let duped = strings.map { strdup($0) }
        defer { duped.forEach { free($0) } }
        return body(duped.map { UnsafePointer($0) })
    }

    // MARK: - Sources

    /// Copies bundled hello sources (.txt resources) into the container
    /// with real extensions so the compiler reads real files.
    private nonisolated func prepareSources() -> URL? {
        let fm = FileManager.default
        let dir = workDir.appendingPathComponent("Sources", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let names = ["Smoke.c", "Trivial.swift", "HelloForgeApp.swift",
                     "ContentView.swift", "Broken.swift"]
        for name in names {
            guard let bundled = Bundle.main.url(
                forResource: name, withExtension: "txt") else {
                log("bundled source missing: \(name).txt")
                return nil
            }
            let dest = dir.appendingPathComponent(name)
            try? fm.removeItem(at: dest)
            do { try fm.copyItem(at: bundled, to: dest) }
            catch {
                log("copy \(name) failed: \(error)")
                return nil
            }
        }
        return dir
    }

    // MARK: - Logging (append-only, fsync at gate boundaries)

    private nonisolated func beginLog() {
        let fm = FileManager.default
        try? fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logFileURL.path) {
            fm.createFile(atPath: logFileURL.path, contents: nil)
        }
        logHandle = try? FileHandle(forWritingTo: logFileURL)
        _ = try? logHandle?.seekToEnd()
        Task { @MainActor in self.logText = "" }
    }

    private nonisolated func endLog() {
        flushLog()
        try? logHandle?.close()
        logHandle = nil
    }

    private nonisolated func flushLog() {
        try? logHandle?.synchronize()
    }

    private nonisolated func log(_ line: String) {
        let stamped = "[\(Self.timestamp())] \(line)\n"
        if let data = stamped.data(using: .utf8) {
            try? logHandle?.write(contentsOf: data)
        }
        Task { @MainActor in self.logText += stamped }
    }

    private nonisolated func logDiagnostics(_ diags: String) {
        let trimmed = diags.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        for line in trimmed.split(separator: "\n", omittingEmptySubsequences: false) {
            log("diag: \(line)")
        }
    }

    // MARK: - Measurements

    nonisolated static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: Date())
    }

    nonisolated static func thermalName() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    nonisolated static func residentMemoryMB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size
            / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO),
                          $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Int(info.resident_size / 1_048_576)
    }

    nonisolated static func availableMemoryMB() -> Int {
        Int(os_proc_available_memory() / 1_048_576)
    }

    nonisolated static func fileSizeMB(_ url: URL) -> Int {
        let size = (try? FileManager.default
            .attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return size / 1_048_576
    }

    /// Mach-O 64 magic + arm64 cputype check on an object/executable.
    nonisolated static func isArm64MachO(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let head = try? handle.read(upToCount: 8), head.count == 8
        else { return false }
        let magic = head.withUnsafeBytes { $0.load(as: UInt32.self) }
        let cputype = head.withUnsafeBytes {
            $0.load(fromByteOffset: 4, as: UInt32.self)
        }
        return magic == 0xFEED_FACF && cputype == 0x0100_000C // arm64
    }
}
