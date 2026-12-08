import Foundation

enum ImportError: Error, LocalizedError {
    case unsupportedFile(String)
    case archiveExtractionNotAvailable
    case unsafeArchiveEntry(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFile(let name): return "Unsupported import: \(name)"
        case .archiveExtractionNotAvailable:
            return "Zip extraction lands with the Phase 0 archive reader."
        case .unsafeArchiveEntry(let name):
            return "Refusing archive entry with unsafe path: \(name)"
        }
    }
}

/// Brings user code into the sandbox and normalizes it to a directory tree.
struct Importer {
    let projectsDirectory: URL

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        projectsDirectory = documents.appendingPathComponent("Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: projectsDirectory,
                                                 withIntermediateDirectories: true)
    }

    /// Import a folder picked via the document picker (security-scoped).
    func importFolder(at source: URL) throws -> ImportedProject {
        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }

        let destination = try makeProjectDirectory(named: source.lastPathComponent)
        try copyTree(from: source, to: destination)
        return ImportedProject(rootURL: destination,
                               displayName: source.lastPathComponent,
                               importedAt: Date())
    }

    /// Import pasted source files: (file name, contents) pairs.
    func importPastedFiles(_ files: [(name: String, contents: String)],
                           projectName: String) throws -> ImportedProject {
        let destination = try makeProjectDirectory(named: projectName)
        for file in files {
            guard !file.name.contains("/") && !file.name.contains("..") else {
                throw ImportError.unsafeArchiveEntry(file.name)
            }
            try file.contents.write(to: destination.appendingPathComponent(file.name),
                                    atomically: true, encoding: .utf8)
        }
        return ImportedProject(rootURL: destination,
                               displayName: projectName,
                               importedAt: Date())
    }

    /// Import a .zip archive. Extraction uses the bundled archive reader
    /// (Phase 0); entries are validated against path traversal before writing.
    func importZip(at source: URL) throws -> ImportedProject {
        guard source.pathExtension.lowercased() == "zip" else {
            throw ImportError.unsupportedFile(source.lastPathComponent)
        }
        // TODO(Phase 0): extract with ArchiveReader, rejecting entries whose
        // normalized path escapes the destination directory.
        throw ImportError.archiveExtractionNotAvailable
    }

    // MARK: - Helpers

    private func makeProjectDirectory(named name: String) throws -> URL {
        let dir = projectsDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func copyTree(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: source,
                                             includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }
        for case let item as URL in enumerator {
            let relative = item.path.replacingOccurrences(of: source.path + "/", with: "")
            if relative.hasPrefix("__MACOSX") || relative.contains("/.git/") { continue }
            let target = destination.appendingPathComponent(relative)
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                try fm.createDirectory(at: target.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try fm.copyItem(at: item, to: target)
            }
        }
    }
}
