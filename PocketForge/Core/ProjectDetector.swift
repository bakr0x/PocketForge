import Foundation

/// Classifies an imported tree: loose sources, Xcode project, or SPM package,
/// and flags constructs the current toolchain phase cannot handle yet.
struct ProjectDetector {
    private let resourceExtensions: Set<String> = [
        "png", "jpg", "jpeg", "pdf", "json", "plist", "strings",
        "metallib", "ttf", "otf", "mp3", "wav", "mp4", "mov", "cube",
    ]

    func detect(_ imported: ImportedProject) -> DetectedProject {
        let fm = FileManager.default
        var kind: ProjectKind = .looseSources
        var sources: [SourceLanguage: [URL]] = [:]
        var resources: [URL] = []
        var infoPlist: URL?
        var entitlements: URL?
        var redFlags: [Diagnostic] = []

        let enumerator = fm.enumerator(at: imported.rootURL,
                                       includingPropertiesForKeys: [.isDirectoryKey])
        while let item = enumerator?.nextObject() as? URL {
            let name = item.lastPathComponent
            let ext = item.pathExtension.lowercased()

            if ext == "xcodeproj" { kind = .xcodeProject; enumerator?.skipDescendants(); continue }
            if name == "Package.swift" { kind = .spmPackage; continue }
            if name == "Info.plist" { infoPlist = item; continue }
            if ext == "entitlements" { entitlements = item; continue }

            if ext == "storyboard" || ext == "xib" {
                redFlags.append(Diagnostic(.warning,
                    "\(name): storyboards/XIBs are not compiled on-device; use programmatic UI.",
                    file: item))
                continue
            }
            if ext == "xcassets" {
                redFlags.append(Diagnostic(.warning,
                    "\(name): asset catalogs are passed through uncompiled until Phase 3.",
                    file: item))
                enumerator?.skipDescendants()
                continue
            }
            if let language = SourceLanguage(fileExtension: ext) {
                if language == .metal {
                    redFlags.append(Diagnostic(.warning,
                        "\(name): .metal shaders use the Phase 3 runtime-compilation shim.",
                        file: item))
                }
                sources[language, default: []].append(item)
            } else if resourceExtensions.contains(ext) {
                resources.append(item)
            }
        }

        if sources.isEmpty {
            redFlags.append(Diagnostic(.error, "No compilable source files found."))
        }

        return DetectedProject(imported: imported, kind: kind,
                               sourcesByLanguage: sources, resources: resources,
                               existingInfoPlist: infoPlist,
                               entitlementsFile: entitlements,
                               redFlags: redFlags)
    }
}
