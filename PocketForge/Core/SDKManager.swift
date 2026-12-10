import Foundation
import CryptoKit

// MARK: - Bundle descriptor & manifest (docs/SDK_BUNDLE.md §5)

/// What this PocketForge release expects to download. Baked in per release
/// (or fetched from the operator's host); the archive hash is what makes
/// the download trustworthy regardless of where it is hosted.
struct SDKBundleDescriptor {
    let downloadURL: URL
    let sdkVersion: String
    let bundleVersion: Int
    let archiveBytes: Int64
    let archiveSHA256: String
    let extractedBytes: Int64
    /// Version-locking triple this app build was compiled against.
    let expectedSwiftVersion: String
    let expectedLLVMVersion: String

    /// Placeholder until the first real bundle is hosted. The setup UI
    /// shows these numbers before any download starts.
    static let current = SDKBundleDescriptor(
        downloadURL: URL(string: "https://example.invalid/pocketforge-sdk-27.0-1.tar.gz")!,
        sdkVersion: "27.2",
        bundleVersion: 1,
        archiveBytes: 200_000_000,
        archiveSHA256: "",
        extractedBytes: 460_000_000,
        expectedSwiftVersion: "6.4",
        expectedLLVMVersion: "21")
}

struct SDKManifest: Decodable {
    struct Toolchain: Decodable {
        let swiftVersion: String
        let llvmVersion: String
        let clangVersion: String
    }
    struct FileEntry: Decodable {
        let path: String
        let size: Int64
        let sha256: String?
        let type: String?
        let target: String?
    }

    let formatVersion: Int
    let bundleVersion: Int
    let sdkVersion: String
    let platform: String
    let architecture: String
    let toolchain: Toolchain
    let minAppVersion: String
    let fileCount: Int
    let totalBytes: Int64
    let files: [FileEntry]
}

// MARK: - Errors

enum SDKError: LocalizedError {
    case insufficientDisk(required: Int64, available: Int64)
    case downloadFailed(String)
    case checksumMismatch(expected: String, actual: String)
    case extractionNotImplemented
    case manifestInvalid(String)
    case versionMismatch(String)
    case fileVerificationFailed(path: String)
    case notInstalled

    var errorDescription: String? {
        switch self {
        case .insufficientDisk(let required, let available):
            return "Not enough free space for the SDK: needs "
                + "\(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)), "
                + "only \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) free."
        case .downloadFailed(let why):
            return "SDK download failed: \(why)"
        case .checksumMismatch:
            return "Downloaded SDK archive failed checksum verification. "
                + "It was deleted; please download again."
        case .extractionNotImplemented:
            return "SDK archive extraction is not implemented yet (Phase 1)."
        case .manifestInvalid(let why):
            return "SDK bundle manifest is invalid: \(why)"
        case .versionMismatch(let why):
            return "SDK bundle does not match this PocketForge build: \(why)"
        case .fileVerificationFailed(let path):
            return "SDK file failed verification: \(path)"
        case .notInstalled:
            return "SDK is not installed yet."
        }
    }
}

// MARK: - Extraction (archive reader lands in Phase 1)

/// Extracts a verified bundle archive into a staging directory.
/// Implementations must refuse absolute paths and `../` traversal entries.
protocol SDKArchiveExtractor {
    func extract(archive: URL, to stagingDirectory: URL) async throws
}

/// Honest stub: the tar/gzip reader is a Phase 1 deliverable. Until then
/// the flow fails loudly at the extraction step instead of faking success.
struct StubSDKArchiveExtractor: SDKArchiveExtractor {
    func extract(archive: URL, to stagingDirectory: URL) async throws {
        throw SDKError.extractionNotImplemented
    }
}

// MARK: - SDKManager

/// Owns the one-time SDK download and everything after it:
/// download (background, resumable) → verify archive → extract to staging
/// → verify every file against the manifest → atomic install.
/// See docs/SDK_BUNDLE.md §6-8. After `ready`, PocketForge is offline.
@MainActor
final class SDKManager: NSObject, ObservableObject {

    enum State: Equatable {
        case notInstalled
        case downloading(progress: Double)   // 0...1, -1 if size unknown
        case verifying
        case extracting
        case ready(sdkVersion: String)
        case failed(String)
    }

    @Published private(set) var state: State = .notInstalled
    /// User chose "Continue without SDK" on the setup screen. Import /
    /// detect / package still work; builds fail honestly until ready.
    @Published var skippedForNow = false

    let descriptor: SDKBundleDescriptor
    private let extractor: SDKArchiveExtractor
    private var downloadTask: URLSessionDownloadTask?
    private var downloadContinuation: CheckedContinuation<URL, Error>?

    /// Background session so a ~200 MB download survives app switching.
    /// The app delegate must forward
    /// `application(_:handleEventsForBackgroundURLSession:completionHandler:)`
    /// to `backgroundCompletionHandler` when this is wired for real.
    var backgroundCompletionHandler: (() -> Void)?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(
            withIdentifier: "com.pocketforge.sdk-download")
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    init(descriptor: SDKBundleDescriptor = .current,
         extractor: SDKArchiveExtractor = StubSDKArchiveExtractor()) {
        self.descriptor = descriptor
        self.extractor = extractor
        super.init()
        refreshInstalledState()
    }

    var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    // MARK: Storage layout (Application Support/PocketForge/SDK/)

    private var sdkRoot: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PocketForge/SDK", isDirectory: true)
    }

    private var currentPointerURL: URL {
        sdkRoot.appendingPathComponent("current.json")
    }

    private var downloadDir: URL {
        sdkRoot.appendingPathComponent(".download", isDirectory: true)
    }

    private var resumeDataURL: URL {
        downloadDir.appendingPathComponent("resume.data")
    }

    /// Sysroot handed to the toolchain (`-isysroot`), once installed.
    /// BuildSession should use this instead of a bundle-relative SDK path.
    var installedSDKURL: URL? {
        if let pointer = readCurrentPointer() {
            return sdkRoot.appendingPathComponent(pointer.directory, isDirectory: true)
        }
        // Embedded SDK (unpacked into the app bundle at build time):
        // ready offline on first launch, no download.
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("SDK", isDirectory: true),
           FileManager.default.fileExists(
               atPath: bundled.appendingPathComponent("usr/lib/swift").path) {
            return bundled
        }
        return nil
    }

    private struct CurrentPointer: Codable {
        let directory: String        // e.g. "27.0-1"
        let sdkVersion: String
        let bundleVersion: Int
    }

    private func readCurrentPointer() -> CurrentPointer? {
        guard let data = try? Data(contentsOf: currentPointerURL) else { return nil }
        return try? JSONDecoder().decode(CurrentPointer.self, from: data)
    }

    /// On launch: adopt an existing install, clean orphaned staging dirs
    /// from a crashed/interrupted install (docs/SDK_BUNDLE.md §8).
    private func refreshInstalledState() {
        let fm = FileManager.default
        if let items = try? fm.contentsOfDirectory(atPath: sdkRoot.path) {
            for item in items where item.hasPrefix(".staging-") {
                try? fm.removeItem(at: sdkRoot.appendingPathComponent(item))
            }
        }
        if let pointer = readCurrentPointer(),
           fm.fileExists(atPath: sdkRoot
               .appendingPathComponent(pointer.directory)
               .appendingPathComponent("manifest.json").path) {
            state = .ready(sdkVersion: pointer.sdkVersion)
        } else if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("SDK", isDirectory: true),
           fm.fileExists(atPath: bundled
               .appendingPathComponent("usr/lib/swift").path) {
            // Embedded SDK: ready as-is, version from its own manifest.
            var version = "27.2"
            if let data = try? Data(contentsOf: bundled
                    .appendingPathComponent("manifest.json")),
               let manifest = try? JSONDecoder().decode(
                    SDKManifest.self, from: data) {
                version = manifest.sdkVersion
            }
            state = .ready(sdkVersion: version)
        } else {
            state = .notInstalled
        }
    }

    // MARK: Install flow

    func install() {
        guard !isReady else { return }
        if case .downloading = state { return }
        Task {
            do {
                try await performInstall()
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel(byProducingResumeData: { [weak self] data in
            guard let self else { return }
            Task { @MainActor in
                if let data { self.persistResumeData(data) }
                self.state = .notInstalled
            }
        })
    }

    private func performInstall() async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: downloadDir, withIntermediateDirectories: true)

        // 1. Preflight disk space: archive + staging + installed.
        let required = descriptor.archiveBytes + 2 * descriptor.extractedBytes
        let available = availableDiskBytes()
        guard available >= required else {
            throw SDKError.insufficientDisk(required: required, available: available)
        }

        // 2. Download (resuming if possible).
        state = .downloading(progress: 0)
        let archiveURL = try await downloadArchive()

        // 3. Verify archive hash before extracting a single byte.
        state = .verifying
        if !descriptor.archiveSHA256.isEmpty {
            let actual = try Self.sha256Hex(ofFileAt: archiveURL)
            guard actual.lowercased() == descriptor.archiveSHA256.lowercased() else {
                try? fm.removeItem(at: archiveURL)
                try? fm.removeItem(at: resumeDataURL)
                throw SDKError.checksumMismatch(
                    expected: descriptor.archiveSHA256, actual: actual)
            }
        }

        // 4. Extract into staging, never over a live SDK.
        state = .extracting
        let staging = sdkRoot.appendingPathComponent(
            ".staging-\(descriptor.bundleVersion)", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            try await extractor.extract(archive: archiveURL, to: staging)

            // 5. Verify manifest, version triple, and every file.
            let manifest = try loadManifest(in: staging)
            try validate(manifest)
            try verifyFiles(manifest, in: staging)

            // 6. Atomic install: rename staging into place, flip pointer.
            let dirName = "\(manifest.sdkVersion)-\(manifest.bundleVersion)"
            let destination = sdkRoot.appendingPathComponent(dirName, isDirectory: true)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: staging, to: destination)
            try writeCurrentPointer(CurrentPointer(
                directory: dirName,
                sdkVersion: manifest.sdkVersion,
                bundleVersion: manifest.bundleVersion))
            excludeFromBackup(destination)
        } catch {
            try? fm.removeItem(at: staging)   // old SDK (if any) untouched
            throw error
        }

        // 7. Cleanup transient download artifacts.
        try? fm.removeItem(at: archiveURL)
        try? fm.removeItem(at: resumeDataURL)
        state = .ready(sdkVersion: descriptor.sdkVersion)
    }

    // MARK: Download

    private func downloadArchive() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            downloadContinuation = continuation
            if let resume = try? Data(contentsOf: resumeDataURL), !resume.isEmpty {
                downloadTask = session.downloadTask(withResumeData: resume)
            } else {
                downloadTask = session.downloadTask(with: descriptor.downloadURL)
            }
            downloadTask?.resume()
        }
    }

    private func persistResumeData(_ data: Data) {
        try? FileManager.default.createDirectory(
            at: downloadDir, withIntermediateDirectories: true)
        try? data.write(to: resumeDataURL, options: .atomic)
    }

    // MARK: Verification helpers

    private func loadManifest(in directory: URL) throws -> SDKManifest {
        let url = directory.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: url) else {
            throw SDKError.manifestInvalid("manifest.json missing")
        }
        do {
            return try JSONDecoder().decode(SDKManifest.self, from: data)
        } catch {
            throw SDKError.manifestInvalid(error.localizedDescription)
        }
    }

    private func validate(_ manifest: SDKManifest) throws {
        guard manifest.formatVersion == 1 else {
            throw SDKError.manifestInvalid(
                "formatVersion \(manifest.formatVersion), expected 1")
        }
        guard manifest.platform == "iPhoneOS", manifest.architecture == "arm64" else {
            throw SDKError.versionMismatch(
                "\(manifest.platform)/\(manifest.architecture), expected iPhoneOS/arm64")
        }
        guard manifest.sdkVersion == descriptor.sdkVersion,
              manifest.bundleVersion == descriptor.bundleVersion else {
            throw SDKError.versionMismatch(
                "bundle \(manifest.sdkVersion)-\(manifest.bundleVersion), "
                + "expected \(descriptor.sdkVersion)-\(descriptor.bundleVersion)")
        }
        // Version-locking triple: Swift/LLVM must match this app build.
        guard manifest.toolchain.swiftVersion == descriptor.expectedSwiftVersion,
              manifest.toolchain.llvmVersion == descriptor.expectedLLVMVersion else {
            throw SDKError.versionMismatch(
                "toolchain Swift \(manifest.toolchain.swiftVersion)/"
                + "LLVM \(manifest.toolchain.llvmVersion), expected "
                + "Swift \(descriptor.expectedSwiftVersion)/"
                + "LLVM \(descriptor.expectedLLVMVersion)")
        }
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "0"
        guard appVersion.compare(manifest.minAppVersion, options: .numeric)
                != .orderedAscending else {
            throw SDKError.versionMismatch(
                "bundle needs PocketForge \(manifest.minAppVersion)+, "
                + "this is \(appVersion)")
        }
        guard manifest.fileCount == manifest.files.count else {
            throw SDKError.manifestInvalid("fileCount does not match files list")
        }
    }

    private func verifyFiles(_ manifest: SDKManifest, in root: URL) throws {
        let fm = FileManager.default
        for entry in manifest.files {
            // Refuse traversal in manifest paths, same as archive entries.
            guard !entry.path.hasPrefix("/"), !entry.path.contains("../") else {
                throw SDKError.manifestInvalid("unsafe path \(entry.path)")
            }
            let url = root.appendingPathComponent(entry.path)
            if entry.type == "symlink" {
                guard (try? fm.destinationOfSymbolicLink(atPath: url.path))
                        == entry.target else {
                    throw SDKError.fileVerificationFailed(path: entry.path)
                }
                continue
            }
            guard let expected = entry.sha256,
                  let attrs = try? fm.attributesOfItem(atPath: url.path),
                  (attrs[.size] as? Int64) == entry.size,
                  try Self.sha256Hex(ofFileAt: url) == expected.lowercased()
            else {
                throw SDKError.fileVerificationFailed(path: entry.path)
            }
        }
    }

    /// Streaming SHA-256 so a 200 MB archive never loads into memory.
    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Misc

    private func availableDiskBytes() -> Int64 {
        let values = try? sdkRoot.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    private func writeCurrentPointer(_ pointer: CurrentPointer) throws {
        let data = try JSONEncoder().encode(pointer)
        let temp = sdkRoot.appendingPathComponent(".current.json.tmp")
        try data.write(to: temp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(currentPointerURL, withItemAt: temp)
    }

    private func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

// MARK: - URLSessionDownloadDelegate

extension SDKManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let progress = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : -1
        Task { @MainActor in
            if case .downloading = state {
                state = .downloading(progress: progress)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // `location` is deleted when this returns: move it synchronously.
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory,
                           in: .userDomainMask)[0]
        let dir = base.appendingPathComponent(
            "PocketForge/SDK/.download", isDirectory: true)
        let destination = dir.appendingPathComponent("bundle.tar.gz")
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.removeItem(at: destination)
            try fm.moveItem(at: location, to: destination)
            Task { @MainActor in
                downloadContinuation?.resume(returning: destination)
                downloadContinuation = nil
            }
        } catch {
            Task { @MainActor in
                downloadContinuation?.resume(throwing: error)
                downloadContinuation = nil
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
        let resumeData = (error as NSError)
            .userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        Task { @MainActor in
            if let resumeData { persistResumeData(resumeData) }
            downloadContinuation?.resume(
                throwing: SDKError.downloadFailed(error.localizedDescription))
            downloadContinuation = nil
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            backgroundCompletionHandler?()
            backgroundCompletionHandler = nil
        }
    }
}
