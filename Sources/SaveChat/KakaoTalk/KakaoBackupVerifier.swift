import Foundation

/// Checks a KakaoTalk export file against KakaoTalk's own database from an iPhone backup.
///
/// KakaoTalk on iPhone encrypts the text of most messages, but stores each message's time,
/// sender, chat and type unencrypted, and some messages' text in plain form. So for every
/// line of the export SaveChat checks that a message with the same sender exists in the
/// backup at the same minute, and then checks the text: exactly when the backup holds it
/// in plain form, otherwise by length (AES encryption reveals the text length to within
/// 16 bytes). It also lists messages that are in the backup but missing from the export.
struct KakaoVerification {
    enum Status: Equatable {
        case exactText          // time, sender and text all match
        case lengthConsistent   // time and sender match; encrypted text has a matching length
        case mediaMatched       // time and sender match a photo, file, emoticon or other non-text message
        case textDiffers        // time and sender match, but the text does not
        case notFound           // no message from this sender at this time in the backup
        case notChecked         // system lines ("joined the chat"), which aren't compared

        var isMatch: Bool { self == .exactText || self == .lengthConsistent || self == .mediaMatched }

        var label: String {
            switch self {
            case .exactText: return "Matches iPhone backup: time, sender and exact text"
            case .lengthConsistent: return "Matches iPhone backup: time, sender and text length (text is encrypted in the backup)"
            case .mediaMatched: return "Matches iPhone backup: time, sender and a non-text message"
            case .textDiffers: return "Time and sender match the iPhone backup, but the text does not"
            case .notFound: return "Not found in the iPhone backup"
            case .notChecked: return "System line, not checked"
            }
        }
    }

    struct MissingMessage {
        let date: Date
        let sender: String
        let text: String?   // nil when the backup holds it encrypted
        let type: Int64
    }

    let backupDevice: String
    let backupDate: Date?
    let iOSVersion: String
    let files: [SourceFileFingerprint]
    let chatID: Int64
    let chatMessageCount: Int
    let hourShift: Int
    let statuses: [String: Status]
    let missingFromExport: [MissingMessage]
    let checkedAt: Date

    func count(_ s: Status) -> Int { statuses.values.filter { $0 == s }.count }
    var matched: Int { statuses.values.filter(\.isMatch).count }
    var checkable: Int { statuses.values.filter { $0 != .notChecked }.count }
}

enum KakaoBackupVerifier {
    struct Row {
        let id: Int64
        let date: Date
        let userID: Int64
        let type: Int64
        let raw: String?
    }

    enum VerifyError: LocalizedError {
        case noMatchingChat
        var errorDescription: String? {
            "SaveChat couldn't find this conversation in the iPhone backup. Make sure the backup is newer than the export and from the same KakaoTalk account."
        }
    }

    static func verify(messages: [Message], meName: String?, backup: IOSBackup) throws -> KakaoVerification {
        let (folder, prints) = try backup.snapshotKakaoTalk()
        defer { try? FileManager.default.removeItem(at: folder) }

        let msgDB = try SQLiteDatabase(path: folder.appendingPathComponent("Message.sqlite").path, readOnly: false)
        let myID = ownUserID(folder: folder)
        let names = userNames(folder: folder)

        // Export lines with a sender are the ones we can check.
        let lines = messages.filter { $0.senderHandle != nil && $0.systemEvent == nil }
        guard let first = lines.first?.date, let last = lines.last?.date else {
            throw VerifyError.noMatchingChat
        }

        // Load every backup message in the export's time span (with room for a time zone shift).
        let pad: TimeInterval = 15 * 3600
        let lo = first.timeIntervalSinceReferenceDate - pad
        let hi = last.timeIntervalSinceReferenceDate + pad + 60
        var byChat: [Int64: [Row]] = [:]
        try msgDB.query("SELECT id, chatId, userId, type, message, sentAt FROM Message WHERE sentAt BETWEEN ? AND ? ORDER BY sentAt, id",
                        [.int(Int64(lo)), .int(Int64(hi))]) { r in
            byChat[r.int("chatId"), default: []].append(Row(
                id: r.int("id"),
                date: Date(timeIntervalSinceReferenceDate: r.double("sentAt")),
                userID: r.int("userId"), type: r.int("type"), raw: r.string("message")))
        }

        // Pick the chat and whole-hour shift where the most export minutes line up.
        let exportMinutes = Set(lines.map { minute($0.date) })
        var best: (chat: Int64, shift: Int, score: Int) = (0, 0, 0)
        for (chat, rows) in byChat {
            for shift in -14...14 {
                let s = rows.reduce(into: 0) { acc, r in
                    if exportMinutes.contains(minute(r.date) + shift * 60) { acc += 1 }
                }
                if s > best.score || (s == best.score && abs(shift) < abs(best.shift)) { best = (chat, shift, s) }
            }
        }
        guard best.score > 0, let chatRows = byChat[best.chat] else { throw VerifyError.noMatchingChat }

        // Backup rows keyed by the export's minute.
        let shifted = chatRows.map { (row: $0, minute: minute($0.date) + best.shift * 60) }
        let lowMin = minute(first) - 1, highMin = minute(last) + 1
        let inRange = shifted.filter { $0.minute >= lowMin && $0.minute <= highMin }
        var byMinute: [Int: [Row]] = [:]
        for s in inRange { byMinute[s.minute, default: []].append(s.row) }

        // Map export names to KakaoTalk user ids: you first, then names from Talk.sqlite,
        // then whichever id most often sends at the same minutes as that name.
        var nameToID: [String: Int64] = [:]
        if let me = meName, let myID { nameToID[me] = myID }
        let exportNames = Set(lines.compactMap(\.senderHandle))
        for n in exportNames where nameToID[n] == nil {
            if let id = names[n], id != myID || n == meName { nameToID[n] = id }
        }
        for n in exportNames where nameToID[n] == nil {
            var votes: [Int64: Int] = [:]
            for l in lines where l.senderHandle == n {
                for r in byMinute[minute(l.date)] ?? [] { votes[r.userID, default: 0] += 1 }
            }
            let taken = Set(nameToID.values)
            if let pick = votes.filter({ !taken.contains($0.key) }).max(by: { $0.value < $1.value }) {
                nameToID[n] = pick.key
            }
        }

        // Match each export line to one backup row.
        var used = Set<Int64>()
        var statuses: [String: KakaoVerification.Status] = [:]
        for m in messages {
            guard let sender = m.senderHandle, m.systemEvent == nil else {
                statuses[m.id] = .notChecked
                continue
            }
            let uid = nameToID[sender]
            let mm = minute(m.date)
            let candidates = ((byMinute[mm] ?? []) + (byMinute[mm - 1] ?? []) + (byMinute[mm + 1] ?? []))
                .filter { !used.contains($0.id) && (uid == nil || $0.userID == uid) }
            var bestRow: Row?
            var bestStatus: KakaoVerification.Status = .notFound
            var bestScore = -1
            for r in candidates {
                let st = compare(exportText: m.text ?? "", row: r)
                // Prefer a better text match, then the same minute over a neighbouring one.
                let quality = st == .exactText ? 4 : st == .lengthConsistent ? 3 : st == .mediaMatched ? 2 : 1
                let score = quality * 2 + (minute(r.date) + best.shift * 60 == mm ? 1 : 0)
                if score > bestScore { bestScore = score; bestRow = r; bestStatus = st }
            }
            if let r = bestRow {
                used.insert(r.id)
                statuses[m.id] = bestStatus
            } else {
                statuses[m.id] = .notFound
            }
        }

        // Backup messages in the export's span that nothing in the export matched.
        let idToName = Dictionary(nameToID.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
        let missing = inRange.map(\.row)
            .filter { !used.contains($0.id) && isUserMessage(type: $0.type) && $0.minute(shift: best.shift) >= minute(first) && $0.minute(shift: best.shift) <= minute(last) }
            .map { r in
                KakaoVerification.MissingMessage(
                    date: r.date,
                    sender: idToName[r.userID] ?? "KakaoTalk user \(r.userID)",
                    text: isEncrypted(r.raw) ? nil : r.raw,
                    type: r.type)
            }

        var fileNotes = prints
        if let i = fileNotes.firstIndex(where: { $0.name == "Message.sqlite" }) {
            let f = fileNotes[i]
            fileNotes[i] = SourceFileFingerprint(name: "KakaoTalk Message.sqlite (from iPhone backup)", originalPath: f.originalPath,
                                                 byteCount: f.byteCount, modified: f.modified, sha256: f.sha256)
        }

        return KakaoVerification(
            backupDevice: backup.deviceName, backupDate: backup.lastBackup, iOSVersion: backup.iOSVersion,
            files: fileNotes.filter { $0.name.contains("Message.sqlite") || $0.name.contains("Talk.sqlite") },
            chatID: best.chat, chatMessageCount: chatRows.count, hourShift: best.shift,
            statuses: statuses, missingFromExport: missing, checkedAt: Date())
    }

    // MARK: - Helpers

    static func minute(_ d: Date) -> Int {
        Int(floor(d.timeIntervalSinceReferenceDate / 60))
    }

    /// Text and media messages, leaving out KakaoTalk's feed/system records (type 0 and others).
    static func isUserMessage(type: Int64) -> Bool {
        [1, 2, 3, 5, 6, 12, 14, 18, 20, 22, 26, 27, 51, 71].contains(type)
    }

    /// Encrypted text is base64 of AES blocks (a multiple of 16 bytes).
    static func isEncrypted(_ raw: String?) -> Bool {
        guard let raw, !raw.isEmpty, raw.count % 4 == 0,
              raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "/" || $0 == "=") }),
              let data = Data(base64Encoded: raw) else { return false }
        return !data.isEmpty && data.count % 16 == 0
    }

    static func normalize(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func compare(exportText: String, row: Row) -> KakaoVerification.Status {
        let text = normalize(exportText)
        // 1 = text, 26 = reply (also text). Everything else is a photo, file, emoticon and so on.
        if row.type != 1 && row.type != 26 {
            return .mediaMatched
        }
        guard let raw = row.raw else { return .textDiffers }
        if isEncrypted(raw), let data = Data(base64Encoded: raw) {
            // AES-CBC with PKCS#7 padding: ciphertext = plaintext rounded up to the next 16 bytes.
            let n = text.utf8.count
            return (n >= data.count - 16 && n <= data.count - 1) ? .lengthConsistent : .textDiffers
        }
        return normalize(raw) == text ? .exactText : .textDiffers
    }

    /// The backup owner's KakaoTalk user id.
    static func ownUserID(folder: URL) -> Int64? {
        let plist = folder.appendingPathComponent("group.com.iwilab.KakaoTalk.plist")
        if let dict = NSDictionary(contentsOf: plist) as? [String: Any] {
            for (k, v) in dict where k.replacingOccurrences(of: " ", with: "").hasSuffix("MyUserID") {
                if let n = v as? NSNumber { return n.int64Value }
            }
        }
        let accounts = folder.appendingPathComponent("Accounts.sqlite")
        if let db = try? SQLiteDatabase(path: accounts.path) {
            var id: Int64?
            try? db.query("SELECT userID FROM Account ORDER BY active DESC, lastLoginDate DESC LIMIT 1") { id = $0.int("userID") }
            return id
        }
        return nil
    }

    /// Names KakaoTalk shows for each user id (nickname, saved name, custom name).
    static func userNames(folder: URL) -> [String: Int64] {
        let path = folder.appendingPathComponent("Talk.sqlite").path
        guard let db = try? SQLiteDatabase(path: path, readOnly: false) else { return [:] }
        let cols = db.columns(of: "ZUSER")
        var map: [String: Int64] = [:]
        for c in ["ZNICKNAME", "ZNAME", "ZCUSTOMNAME"] where cols.contains(c) {
            try? db.query("SELECT ZID, \(c) AS n FROM ZUSER WHERE \(c) IS NOT NULL AND \(c) != ''") { r in
                if let n = r.string("n"), map[n] == nil { map[n] = r.int("ZID") }
            }
        }
        return map
    }
}

private extension KakaoBackupVerifier.Row {
    func minute(shift: Int) -> Int { KakaoBackupVerifier.minute(date) + shift * 60 }
}
