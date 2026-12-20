import Foundation

/// Reads WhatsApp from a snapshot copy of the WhatsApp for Mac database
/// (~/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite).
/// WhatsApp for Mac keeps a full copy of the history it has synced from the phone.
final class WhatsAppReader: MessageSourceReader, @unchecked Sendable {
    static let container = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Group Containers/group.net.whatsapp.WhatsApp.shared")

    let extraction: ExtractionInfo
    private(set) var sourceNames: [String: String] = [:] // filled once in init
    private let db: SQLiteDatabase
    private let snapshotFolder: URL
    private let messageColumns: Set<String>
    private let mediaColumns: Set<String>

    init() throws {
        let base = Self.container.appendingPathComponent("ChatStorage.sqlite")
        guard FileManager.default.fileExists(atPath: Self.container.path) else {
            throw SourceError.notInstalled("WhatsApp for Mac")
        }
        let files = [base, URL(fileURLWithPath: base.path + "-wal"), URL(fileURLWithPath: base.path + "-shm")]
        let (folder, prints) = try FileSnapshot.copy(files: files)
        snapshotFolder = folder
        extraction = FileSnapshot.makeExtractionInfo(
            sourceApp: "WhatsApp",
            sourceDescription: "WhatsApp for Mac database on this computer (~/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite), which holds the history synced from the phone's WhatsApp account. The database was copied before reading; the original was not opened or modified.",
            files: prints
        )
        db = try SQLiteDatabase(path: folder.appendingPathComponent("ChatStorage.sqlite").path, readOnly: false)
        messageColumns = db.columns(of: "ZWAMESSAGE")
        mediaColumns = db.columns(of: "ZWAMEDIAITEM")
        loadNames()
    }

    deinit {
        try? FileManager.default.removeItem(at: snapshotFolder)
    }

    // MARK: - Handles and names

    /// "15551234567@s.whatsapp.net" -> "+15551234567" so it matches the Contacts app.
    /// Other ids (groups, @lid privacy ids) are kept as they are.
    static func handle(fromJID jid: String?) -> String? {
        guard let jid, !jid.isEmpty else { return nil }
        if jid.hasSuffix("@s.whatsapp.net") || jid.hasSuffix("@c.us") {
            let digits = jid.split(separator: "@").first.map(String.init) ?? jid
            return "+" + digits.filter(\.isNumber)
        }
        return jid
    }

    private func loadNames() {
        var names: [String: String] = [:]
        func add(_ jid: String?, _ name: String?) {
            guard let h = Self.handle(fromJID: jid), let name, !name.isEmpty else { return }
            names[HandleFormat.normalize(h)] = name
        }
        // Later sources override earlier ones.
        if messageColumns.contains("ZPUSHNAME") {
            try? db.query("SELECT ZFROMJID, MAX(ZPUSHNAME) AS ZPUSHNAME FROM ZWAMESSAGE WHERE ZPUSHNAME IS NOT NULL AND ZPUSHNAME != '' GROUP BY ZFROMJID") {
                add($0.string("ZFROMJID"), $0.string("ZPUSHNAME"))
            }
        }
        if db.tableExists("ZWAPROFILEPUSHNAME") {
            try? db.query("SELECT ZJID, ZPUSHNAME FROM ZWAPROFILEPUSHNAME") { add($0.string("ZJID"), $0.string("ZPUSHNAME")) }
        }
        if db.columns(of: "ZWAGROUPMEMBER").contains("ZCONTACTNAME") {
            try? db.query("SELECT ZMEMBERJID, ZCONTACTNAME FROM ZWAGROUPMEMBER") { add($0.string("ZMEMBERJID"), $0.string("ZCONTACTNAME")) }
        }
        // Names saved in WhatsApp for one-on-one chats are the most reliable, so they win.
        try? db.query("SELECT ZCONTACTJID, ZPARTNERNAME FROM ZWACHATSESSION WHERE ZSESSIONTYPE = 0") {
            add($0.string("ZCONTACTJID"), $0.string("ZPARTNERNAME"))
        }
        sourceNames = names
    }

    // MARK: - Conversations

    private static let epoch: TimeInterval = 978_307_200

    static func date(_ seconds: Double) -> Date? {
        seconds == 0 ? nil : Date(timeIntervalSince1970: seconds + epoch)
    }

    func loadConversations() throws -> [Conversation] {
        var members: [Int64: [String]] = [:]
        try db.query("SELECT ZCHATSESSION, ZMEMBERJID FROM ZWAGROUPMEMBER") { row in
            if let h = Self.handle(fromJID: row.string("ZMEMBERJID")) {
                members[row.int("ZCHATSESSION"), default: []].append(h)
            }
        }

        var counts: [Int64: (Int, Double)] = [:]
        try db.query("SELECT ZCHATSESSION, COUNT(*) AS cnt, MAX(ZMESSAGEDATE) AS last FROM ZWAMESSAGE GROUP BY ZCHATSESSION") { row in
            counts[row.int("ZCHATSESSION")] = (Int(row.int("cnt")), row.double("last"))
        }

        var result: [Conversation] = []
        try db.query("SELECT Z_PK, ZCONTACTJID, ZPARTNERNAME, ZSESSIONTYPE FROM ZWACHATSESSION") { row in
            let pk = row.int("Z_PK")
            let type = row.int("ZSESSIONTYPE")
            guard type != 3 else { return } // status updates feed
            guard let stats = counts[pk], stats.0 > 0 else { return }
            let count = stats.0, last = stats.1
            let isGroup = type == 1
            let contact = Self.handle(fromJID: row.string("ZCONTACTJID"))
            let handles = isGroup ? Array(Set(members[pk] ?? [])).sorted() : [contact].compactMap { $0 }
            var title = row.string("ZPARTNERNAME") ?? ""
            if type == 2 && !title.isEmpty { title = "Broadcast: \(title)" }
            result.append(Conversation(
                id: "wa:\(pk)", source: .whatsApp, title: title, handles: handles,
                isGroup: isGroup || type == 2, services: ["WhatsApp"],
                messageCount: count, lastDate: Self.date(last), internalIDs: [pk]
            ))
        }
        return result.sorted { ($0.lastDate ?? .distantPast) > ($1.lastDate ?? .distantPast) }
    }

    // MARK: - Messages

    private func mcol(_ name: String, _ fallback: String = "NULL") -> String {
        messageColumns.contains(name) ? "m.\(name) AS \(name)" : "\(fallback) AS \(name)"
    }

    private func icol(_ name: String, _ fallback: String = "NULL") -> String {
        mediaColumns.contains(name) ? "i.\(name) AS \(name)" : "\(fallback) AS \(name)"
    }

    func loadMessages(for conversation: Conversation) throws -> [Message] {
        let ids = conversation.internalIDs.map(String.init).joined(separator: ",")
        guard !ids.isEmpty else { return [] }

        let sql = """
            SELECT m.Z_PK AS pk, \(mcol("ZSTANZAID")), m.ZTEXT AS text, m.ZMESSAGEDATE AS date,
                   m.ZISFROMME AS from_me, m.ZFROMJID AS from_jid, \(mcol("ZMESSAGETYPE", "0")),
                   \(mcol("ZGROUPEVENTTYPE", "0")), \(mcol("ZISFORWARDED", "0")), \(mcol("ZPUSHNAME")),
                   g.ZMEMBERJID AS member_jid,
                   \(icol("ZMEDIALOCALPATH")), \(icol("ZTITLE")), \(icol("ZFILESIZE", "0")),
                   \(icol("ZFILEMIMETYPE")), \(icol("ZLATITUDE", "0")), \(icol("ZLONGITUDE", "0"))
            FROM ZWAMESSAGE m
            LEFT JOIN ZWAGROUPMEMBER g ON g.Z_PK = m.ZGROUPMEMBER
            LEFT JOIN ZWAMEDIAITEM i ON i.Z_PK = m.ZMEDIAITEM
            WHERE m.ZCHATSESSION IN (\(ids))
            ORDER BY m.ZMESSAGEDATE, m.Z_PK
            """

        var messages: [Message] = []
        try db.query(sql) { row in
            guard let date = Self.date(row.double("date")) else { return }
            let fromMe = row.int("from_me") != 0
            let type = row.int("ZMESSAGETYPE")
            let sender = fromMe ? nil : (Self.handle(fromJID: row.string("member_jid")) ?? Self.handle(fromJID: row.string("from_jid")))

            var msg = Message(
                id: row.string("ZSTANZAID") ?? "wa-\(row.int("pk"))", rowID: row.int("pk"),
                date: date, isFromMe: fromMe, senderHandle: sender, service: "WhatsApp"
            )

            let text = row.string("text").flatMap { $0.isEmpty ? nil : $0 }
            let caption = row.string("ZTITLE").flatMap { $0.isEmpty ? nil : $0 }

            switch type {
            case 0, 7: // text, link
                msg.text = text
            case 1, 2, 3, 8, 13, 15: // image, video, voice, document, GIF, sticker
                msg.text = text ?? caption
                if let att = attachment(row, type: type) { msg.attachments = [att] }
            case 4:
                msg.text = "[Shared a contact] " + (text ?? caption ?? "")
            case 5:
                let lat = row.double("ZLATITUDE"), lon = row.double("ZLONGITUDE")
                msg.text = "[Shared a location: \(String(format: "%.6f, %.6f", lat, lon))]" + (text.map { "\n\($0)" } ?? "")
            case 6:
                msg.systemEvent = text.map { "group event: \($0)" } ?? "group event (type \(row.int("ZGROUPEVENTTYPE")))"
            case 10:
                msg.systemEvent = "missed call"
            default:
                msg.text = text ?? caption
                if msg.text == nil {
                    msg.systemEvent = "WhatsApp message of a type SaveChat does not show yet (type \(type))"
                }
            }
            if row.int("ZISFORWARDED") != 0, let t = msg.text {
                msg.text = "[Forwarded]\n" + t
            }
            if msg.text == nil && msg.attachments.isEmpty && msg.systemEvent == nil { return }
            messages.append(msg)
        }
        return messages
    }

    private func attachment(_ row: SQLiteDatabase.Row, type: Int64) -> Attachment? {
        let rel = row.string("ZMEDIALOCALPATH")
        var path: String?
        if let rel, !rel.isEmpty {
            // Seen both relative to the container and to its Message folder.
            let candidates = [
                Self.container.appendingPathComponent(rel).path,
                Self.container.appendingPathComponent("Message").appendingPathComponent(rel).path,
            ]
            path = candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[0]
        }
        var mime = row.string("ZFILEMIMETYPE")
        if mime == nil {
            switch type {
            case 1: mime = "image/jpeg"
            case 15: mime = "image/webp"
            case 2, 13: mime = "video/mp4"
            case 3: mime = "audio/ogg"
            default: break
            }
        }
        let name = rel.map { ($0 as NSString).lastPathComponent }
        if path == nil && name == nil { return nil }
        return Attachment(path: path, originalName: name, mimeType: mime, uti: nil, byteCount: row.int("ZFILESIZE"))
    }
}
