import Foundation

/// Assembles `Payload/<App>.app` and zips it into an unsigned `.ipa`.
/// Mirrors prototype/pocketforge_prototype.py, which is tested end-to-end.
struct Packager {
    struct Input {
        let settings: BuildSettings
        let executableURL: URL      // unsigned arm64 Mach-O from the linker
        let resources: [URL]
        let existingInfoPlist: URL?
        let outputDirectory: URL
    }

    /// Returns the URL of the produced .ipa.
    func package(_ input: Input) throws -> URL {
        let fm = FileManager.default
        let staging = input.outputDirectory.appendingPathComponent("staging", isDirectory: true)
        let appURL = staging
            .appendingPathComponent("Payload", isDirectory: true)
            .appendingPathComponent("\(input.settings.appName).app", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: appURL, withIntermediateDirectories: true)

        // Executable (left unsigned on purpose — the user signs it).
        let executableInApp = appURL.appendingPathComponent(input.settings.appName)
        try fm.copyItem(at: input.executableURL, to: executableInApp)
        try fm.setAttributes([.posixPermissions: 0o755],
                             ofItemAtPath: executableInApp.path)

        // Resources, flattened into the bundle root.
        for resource in input.resources {
            let target = appURL.appendingPathComponent(resource.lastPathComponent)
            if !fm.fileExists(atPath: target.path) {
                try fm.copyItem(at: resource, to: target)
            }
        }

        // Info.plist: merge project values over generated defaults.
        let plist = try makeInfoPlist(settings: input.settings,
                                      existing: input.existingInfoPlist)
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: appURL.appendingPathComponent("Info.plist"))

        // Zip Payload/ -> <App>.ipa
        let ipaURL = input.outputDirectory
            .appendingPathComponent("\(input.settings.appName).ipa")
        try? fm.removeItem(at: ipaURL)
        try ZipWriter.write(directory: staging, to: ipaURL)
        return ipaURL
    }

    func makeInfoPlist(settings: BuildSettings, existing: URL?) throws -> [String: Any] {
        var plist: [String: Any] = [
            "CFBundleName": settings.appName,
            "CFBundleDisplayName": settings.appName,
            "CFBundleExecutable": settings.appName,
            "CFBundleIdentifier": settings.bundleIdentifier,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSRequiresIPhoneOS": true,
            "MinimumOSVersion": settings.minimumOSVersion,
            "UIDeviceFamily": [1, 2],
            "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"],
            "UIApplicationSceneManifest": [
                "UIApplicationSupportsMultipleScenes": false,
            ],
        ]
        if let existing,
           let data = try? Data(contentsOf: existing),
           let parsed = try? PropertyListSerialization.propertyList(
               from: data, format: nil) as? [String: Any] {
            for (key, value) in parsed { plist[key] = value }
            // Identity keys always come from build settings.
            plist["CFBundleExecutable"] = settings.appName
            plist["CFBundleIdentifier"] = settings.bundleIdentifier
        }
        return plist
    }
}

/// Minimal ZIP writer (stored entries, no compression) — enough for IPA,
/// which is a plain zip with a fixed `Payload/` layout. No dependencies.
enum ZipWriter {
    static func write(directory: URL, to archiveURL: URL) throws {
        let fm = FileManager.default
        var entries: [(path: String, data: Data, mode: UInt32)] = []
        let enumerator = fm.enumerator(at: directory,
                                       includingPropertiesForKeys: [.isDirectoryKey])
        while let item = enumerator?.nextObject() as? URL {
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            guard !isDirectory else { continue }
            let relative = item.path.replacingOccurrences(of: directory.path + "/", with: "")
            let perms = (try? fm.attributesOfItem(atPath: item.path))?[.posixPermissions] as? NSNumber
            let mode: UInt32 = 0o100000 | UInt32(perms?.uint16Value ?? 0o644)
            entries.append((relative, try Data(contentsOf: item), mode))
        }
        entries.sort { $0.path < $1.path }

        var archive = Data()
        var central = Data()
        for entry in entries {
            let name = Data(entry.path.utf8)
            let crc = crc32(entry.data)
            let offset = UInt32(archive.count)

            var local = Data()
            local.appendLE(UInt32(0x0403_4b50))       // local file header
            local.appendLE(UInt16(20))                // version needed
            local.appendLE(UInt16(0))                 // flags
            local.appendLE(UInt16(0))                 // method: stored
            local.appendLE(UInt16(0)); local.appendLE(UInt16(0)) // time, date
            local.appendLE(crc)
            local.appendLE(UInt32(entry.data.count))  // compressed size
            local.appendLE(UInt32(entry.data.count))  // uncompressed size
            local.appendLE(UInt16(name.count))
            local.appendLE(UInt16(0))                 // extra length
            local.append(name)
            archive.append(local)
            archive.append(entry.data)

            var header = Data()
            header.appendLE(UInt32(0x0201_4b50))      // central directory
            header.appendLE(UInt16(0x0314)); header.appendLE(UInt16(20)) // version made by: Unix
            header.appendLE(UInt16(0)); header.appendLE(UInt16(0))
            header.appendLE(UInt16(0)); header.appendLE(UInt16(0))
            header.appendLE(crc)
            header.appendLE(UInt32(entry.data.count))
            header.appendLE(UInt32(entry.data.count))
            header.appendLE(UInt16(name.count))
            header.appendLE(UInt16(0)); header.appendLE(UInt16(0))
            header.appendLE(UInt16(0)); header.appendLE(UInt16(0))
            header.appendLE(entry.mode << 16)         // external attributes
            header.appendLE(offset)
            header.append(name)
            central.append(header)
        }

        var end = Data()
        end.appendLE(UInt32(0x0605_4b50))             // end of central directory
        end.appendLE(UInt16(0)); end.appendLE(UInt16(0))
        end.appendLE(UInt16(entries.count)); end.appendLE(UInt16(entries.count))
        end.appendLE(UInt32(central.count))
        end.appendLE(UInt32(archive.count))
        end.appendLE(UInt16(0))                       // comment length

        archive.append(central)
        archive.append(end)
        try archive.write(to: archiveURL)
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
