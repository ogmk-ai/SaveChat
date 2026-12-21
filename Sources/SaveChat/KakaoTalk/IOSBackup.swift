import Foundation

/// Finds KakaoTalk's databases inside a local (Finder) iPhone backup.
/// Backups store each file under the SHA-1 of "domain-relativePath", listed in Manifest.db.
struct IOSBackup {
    static let root = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/MobileSync/Backup")

    let folder: URL
    let deviceName: String
    let productType: String
    let iOSVersion: String
    let lastBackup: Date?
    let isEncrypted: Bool

    enum BackupError: LocalizedError {
        case noBackups
        case onlyEncrypted
        case kakaoMissing

        var errorDescription: String? {
            switch self {
            case .noBackups:
                return "No iPhone backup was found on this Mac. In Finder, select your iPhone, choose \u{201C}Back up all of the data on your iPhone to this Mac\u{201D}, and click Back Up Now."
            case .onlyEncrypted:
                return "Your iPhone backup is encrypted, which SaveChat can't read yet. In Finder, uncheck \u{201C}Encrypt local backup\u{201D} and back up again."
            case .kakaoMissing:
                return "The newest iPhone backup doesn't contain KakaoTalk's chat database. Make sure KakaoTalk is installed on the iPhone, then back up again."
            }
        }
    }

    /// All backups on this Mac, newest first.
    static func all() throws -> [IOSBackup] {
        let fm = FileManager.default
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        } catch {
            if fm.fileExists(atPath: root.path) {
                throw SourceError.permissionDenied(root.path, underlying: error)
            }
            throw BackupError.noBackups
        }
        var result: [IOSBackup] = []
        for dir in entries where fm.fileExists(atPath: dir.appendingPathComponent("Manifest.db").path) {
            let info = (NSDictionary(contentsOf: dir.appendingPathComponent("Info.plist")) as? [String: Any]) ?? [:]
            let manifest = (NSDictionary(contentsOf: dir.appendingPathComponent("Manifest.plist")) as? [String: Any]) ?? [:]
            result.append(IOSBackup(
                folder: dir,
                deviceName: info["Device Name"] as? String ?? "iPhone",
                productType: info["Product Type"] as? String ?? "",
                iOSVersion: info["Product Version"] as? String ?? "",
                lastBackup: info["Last Backup Date"] as? Date,
                isEncrypted: (manifest["IsEncrypted"] as? Bool) ?? false
            ))
        }
        return result.sorted { ($0.lastBackup ?? .distantPast) > ($1.lastBackup ?? .distantPast) }
    }

    /// The newest backup that SaveChat can read.
    static func newestReadable() throws -> IOSBackup {
        let backups = try all()
        if backups.isEmpty { throw BackupError.noBackups }
        guard let b = backups.first(where: { !$0.isEncrypted }) else { throw BackupError.onlyEncrypted }
        return b
    }

    /// Path of a file inside the backup, looked up in Manifest.db.
    func file(domain: String, relativePath: String, manifest: SQLiteDatabase) -> URL? {
        var id: String?
        try? manifest.query("SELECT fileID FROM Files WHERE domain = ? AND relativePath = ? AND flags = 1",
                            [.text(domain), .text(relativePath)]) { row in
            id = row.string("fileID")
        }
        guard let id, id.count > 2 else { return nil }
        return folder.appendingPathComponent(String(id.prefix(2))).appendingPathComponent(id)
    }

    /// Copies KakaoTalk's databases out of the backup into a private snapshot folder.
    func snapshotKakaoTalk() throws -> (folder: URL, fingerprints: [SourceFileFingerprint]) {
        // Manifest.db itself is copied first so it is never opened in place.
        let (mfolder, _) = try FileSnapshot.copy(files: [folder.appendingPathComponent("Manifest.db")])
        defer { try? FileManager.default.removeItem(at: mfolder) }
        let manifest = try SQLiteDatabase(path: mfolder.appendingPathComponent("Manifest.db").path)

        let app = "AppDomain-com.iwilab.KakaoTalk"
        let group = "AppDomainGroup-group.com.iwilab.KakaoTalk"
        var pairs: [(source: URL, name: String, required: Bool)] = []
        func add(_ domain: String, _ path: String, _ name: String, required: Bool = false) {
            if let url = file(domain: domain, relativePath: path, manifest: manifest) {
                pairs.append((url, name, required))
            } else if required {
                pairs.append((folder.appendingPathComponent("missing-\(name)"), name, true))
            }
        }
        add(app, "Library/PrivateDocuments/Message.sqlite", "Message.sqlite", required: true)
        add(app, "Library/PrivateDocuments/Message.sqlite-wal", "Message.sqlite-wal")
        add(app, "Library/PrivateDocuments/Talk.sqlite", "Talk.sqlite")
        add(app, "Library/PrivateDocuments/Talk.sqlite-wal", "Talk.sqlite-wal")
        add(app, "Library/Account/Accounts.sqlite", "Accounts.sqlite")
        add(group, "Library/Preferences/group.com.iwilab.KakaoTalk.plist", "group.com.iwilab.KakaoTalk.plist")

        if pairs.first?.source.lastPathComponent.hasPrefix("missing-") == true { throw BackupError.kakaoMissing }
        return try FileSnapshot.copy(named: pairs)
    }
}
