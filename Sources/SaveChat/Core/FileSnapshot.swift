import CryptoKit
import Foundation

enum FileSnapshot {
    /// Copies files into a fresh temporary folder so the original is never opened or changed,
    /// and fingerprints each copy with SHA-256.
    static func copy(files: [URL], requiredFirst: Bool = true) throws -> (folder: URL, fingerprints: [SourceFileFingerprint]) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SaveChat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var prints: [SourceFileFingerprint] = []
        for (index, src) in files.enumerated() {
            let fm = FileManager.default
            if !fm.fileExists(atPath: src.path) {
                if index == 0 && requiredFirst {
                    throw SourceError.notFound(src.path)
                }
                continue
            }
            let dst = folder.appendingPathComponent(src.lastPathComponent)
            do {
                try fm.copyItem(at: src, to: dst)
            } catch {
                throw SourceError.permissionDenied(src.path, underlying: error)
            }
            let attrs = try? fm.attributesOfItem(atPath: src.path)
            prints.append(SourceFileFingerprint(
                name: src.lastPathComponent,
                originalPath: src.path,
                byteCount: (attrs?[.size] as? NSNumber)?.int64Value ?? 0,
                modified: attrs?[.modificationDate] as? Date,
                sha256: try sha256(of: dst)
            ))
        }
        return (folder, prints)
    }

    /// Like `copy(files:)`, but each file gets the name given, for sources such as
    /// iPhone backups whose files are stored under hashed names.
    static func copy(named pairs: [(source: URL, name: String, required: Bool)]) throws -> (folder: URL, fingerprints: [SourceFileFingerprint]) {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("SaveChat-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var prints: [SourceFileFingerprint] = []
        for pair in pairs {
            guard fm.fileExists(atPath: pair.source.path) else {
                if pair.required { throw SourceError.notFound(pair.source.path) }
                continue
            }
            let dst = folder.appendingPathComponent(pair.name)
            do {
                try fm.copyItem(at: pair.source, to: dst)
            } catch {
                throw SourceError.permissionDenied(pair.source.path, underlying: error)
            }
            let attrs = try? fm.attributesOfItem(atPath: pair.source.path)
            prints.append(SourceFileFingerprint(
                name: pair.name,
                originalPath: pair.source.path,
                byteCount: (attrs?[.size] as? NSNumber)?.int64Value ?? 0,
                modified: attrs?[.modificationDate] as? Date,
                sha256: try sha256(of: dst)
            ))
        }
        return (folder, prints)
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func makeExtractionInfo(sourceApp: String, sourceDescription: String, files: [SourceFileFingerprint]) -> ExtractionInfo {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        return ExtractionInfo(
            sourceApp: sourceApp,
            sourceDescription: sourceDescription,
            copiedAt: Date(),
            files: files,
            computerName: Host.current().localizedName ?? "Mac",
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            appVersion: "SaveChat \(version)"
        )
    }
}

enum SourceError: LocalizedError {
    case notFound(String)
    case notInstalled(String)
    case permissionDenied(String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .notFound(let path):
            return "Could not find \(path)."
        case .notInstalled(let app):
            return "\(app) doesn't seem to be installed on this Mac. Install it, sign in, and let it finish syncing your chats, then try again."
        case .permissionDenied(let path, let err):
            return "macOS blocked access to \(path). Give SaveChat Full Disk Access in System Settings, then reopen it. (\(err.localizedDescription))"
        }
    }

    var needsFullDiskAccess: Bool {
        if case .permissionDenied = self { return true }
        return false
    }
}
