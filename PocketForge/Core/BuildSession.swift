import Foundation

/// Single source of truth shared across the four tabs:
/// Import → Project → Build → Output.
@MainActor
final class BuildSession: ObservableObject {
    @Published var detected: DetectedProject?
    @Published var settings = BuildSettings()
    @Published var isBuilding = false
    @Published var outputIPA: URL?

    let log = BuildLog()

    private let importer = Importer()
    private let detector = ProjectDetector()
    private let planner = BuildPlanner()
    private let packager = Packager()
    private let toolchain: Toolchain = CompositeToolchain(toolchains: [
        EmbeddedClangToolchain(),
        EmbeddedSwiftToolchain(),
    ])

    func importFolder(at url: URL) {
        do {
            let imported = try importer.importFolder(at: url)
            accept(imported)
        } catch {
            log.report(Diagnostic(.error, "Import failed: \(error.localizedDescription)"))
        }
    }

    func importPasted(name: String, contents: String) {
        do {
            let imported = try importer.importPastedFiles(
                [(name: name, contents: contents)], projectName: settings.appName)
            accept(imported)
        } catch {
            log.report(Diagnostic(.error, "Import failed: \(error.localizedDescription)"))
        }
    }

    private func accept(_ imported: ImportedProject) {
        let detected = detector.detect(imported)
        self.detected = detected
        settings.appName = imported.displayName
        log.reset()
        log.log("Imported \(imported.displayName): \(detected.kind.rawValue), "
                + "\(detected.allSources.count) source file(s).")
        detected.redFlags.forEach { log.report($0) }
    }

    func build() {
        guard let detected, !isBuilding else { return }
        isBuilding = true
        outputIPA = nil
        let plan = planner.plan(for: detected, settings: settings)

        Task {
            defer { isBuilding = false }
            do {
                let output = try await execute(plan: plan, project: detected)
                outputIPA = output
                log.log("Done. Unsigned IPA ready: \(output.lastPathComponent)")
            } catch {
                log.report(Diagnostic(.error, error.localizedDescription))
            }
        }
    }

    private func execute(plan: BuildPlan, project: DetectedProject) async throws -> URL {
        let fm = FileManager.default
        let buildDir = fm.temporaryDirectory
            .appendingPathComponent("PocketForgeBuild-\(UUID().uuidString)", isDirectory: true)
        let intermediates = buildDir.appendingPathComponent("Intermediates", isDirectory: true)
        try fm.createDirectory(at: intermediates, withIntermediateDirectories: true)

        let context = BuildContext(
            projectRoot: project.imported.rootURL,
            intermediatesURL: intermediates,
            sdkURL: Bundle.main.bundleURL.appendingPathComponent("SDK", isDirectory: true),
            log: log)

        var executable: URL?
        var resources: [URL] = []

        for step in plan.steps {
            switch step {
            case .diagnostic(let diagnostic):
                log.report(diagnostic)
            case .compile(let compile):
                log.log("Compiling \(compile.source.lastPathComponent)…")
                _ = try await toolchain.compile(step: compile, context: context)
            case .link(let link):
                log.log("Linking \(link.executableName) (unsigned)…")
                executable = try await toolchain.link(step: link, context: context)
            case .copyResources(let urls):
                resources = urls
            case .package:
                guard let executable else {
                    throw ToolchainError.linkFailed(diagnostics: [])
                }
                log.log("Packaging Payload/\(plan.settings.appName).app → IPA…")
                return try packager.package(Packager.Input(
                    settings: plan.settings,
                    executableURL: executable,
                    resources: resources,
                    existingInfoPlist: project.existingInfoPlist,
                    outputDirectory: buildDir))
            }
        }
        throw ToolchainError.linkFailed(diagnostics: [])
    }
}
