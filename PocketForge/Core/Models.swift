import Foundation

// MARK: - Languages & project kinds

enum SourceLanguage: String, CaseIterable, Hashable {
    case swift, objectiveC, c, cPlusPlus, objectiveCPlusPlus, metal

    init?(fileExtension ext: String) {
        switch ext.lowercased() {
        case "swift": self = .swift
        case "m": self = .objectiveC
        case "c": self = .c
        case "cpp", "cc", "cxx": self = .cPlusPlus
        case "mm": self = .objectiveCPlusPlus
        case "metal": self = .metal
        default: return nil
        }
    }
}

enum ProjectKind: String {
    case looseSources   // a pile of source files, no project file
    case xcodeProject   // contains a .xcodeproj
    case spmPackage     // contains Package.swift
}

// MARK: - Import / detection results

struct ImportedProject: Identifiable {
    let id = UUID()
    let rootURL: URL          // inside PocketForge's sandbox
    let displayName: String
    let importedAt: Date
}

struct DetectedProject {
    let imported: ImportedProject
    let kind: ProjectKind
    let sourcesByLanguage: [SourceLanguage: [URL]]
    let resources: [URL]
    let existingInfoPlist: URL?
    let entitlementsFile: URL?
    /// Constructs the current toolchain phase cannot handle yet
    /// (storyboards, asset catalogs, .metal files, ...).
    let redFlags: [Diagnostic]

    var allSources: [URL] { sourcesByLanguage.values.flatMap { $0 } }
    var languages: Set<SourceLanguage> { Set(sourcesByLanguage.keys) }
}

// MARK: - Build settings & plan

struct BuildSettings {
    var appName: String = "MyApp"
    var bundleIdentifier: String = "com.example.myapp"
    var minimumOSVersion: String = "17.0"
    var optimization: Optimization = .debug

    enum Optimization: String, CaseIterable {
        case debug = "-Onone"
        case release = "-O"
    }
}

struct CompileStep {
    let source: URL
    let language: SourceLanguage
    let flags: [String]
    let objectOutputName: String
}

struct LinkStep {
    let objectNames: [String]
    let frameworks: [String]
    let executableName: String
}

enum BuildStep {
    case compile(CompileStep)
    case link(LinkStep)
    case copyResources([URL])
    case package(appName: String)
    case diagnostic(Diagnostic)
}

struct BuildPlan {
    let settings: BuildSettings
    let steps: [BuildStep]
}

/// Per-build scratch space handed to the toolchain.
struct BuildContext {
    let projectRoot: URL
    let intermediatesURL: URL   // .o files, .swiftmodule, linked Mach-O
    let sdkURL: URL             // bundled headers + .tbd stubs
    let log: BuildLog
}
