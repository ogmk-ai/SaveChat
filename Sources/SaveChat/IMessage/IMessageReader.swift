import Foundation

/// Reads Apple Messages from a snapshot copy of ~/Library/Messages/chat.db.
/// With Messages in iCloud turned on, this holds the same history as the iPhone.
final class IMessageReader: MessageSourceReader, @unchecked Sendable {
    static let messagesFolder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Messages")

    let extraction: ExtractionInfo
    let sourceNames: [String: String] = [:]
    private let db: SQLiteDatabase
    private let messageColumns: Set<String>
    private let snapshotFolder: URL

    init() throws {
        let base = Self.messagesFolder.appendingPathComponent("chat.db")
        let files = [base, URL(fileURLWithPath: base.path + "-wal"), URL(fileURLWithPath: base.path + "-shm")]
        let (folder, prints) = try FileSnapshot.copy(files: files)
        snapshotFolder = folder
        extraction = FileSnapshot.makeExtractionInfo(
            sourceApp: "Apple Messages (iMessage, SMS, RCS)",
            sourceDescription: "Messages database on this Mac (~/Library/Messages/chat.db), kept in sync with the iPhone through Messages in iCloud. The database was copied before reading; the original was not opened or modified.",
            files: prints
        )
        // Opened read-write only so SQLite can fold the copied -wal file into the copy.
        db = try SQLiteDatabase(path: folder.appendingPathComponent("chat.db").path, readOnly: false)
        messageColumns = db.columns(of: "message")
    }

    deinit {
        try? FileManager.default.removeItem(at: snapshotFolder)
    }

    // MARK: - Dates

    private static let appleEpoch: TimeInterval = 978_307_200 // 2001-01-01 UTC

    static func date(fromApple value: Int64) -> Date? {
        guard value != 0 else { return nil }
        // Newer databases store nanoseconds, older ones seconds.
        let seconds = value > 100_000_000_000 ? Double(value) / 1_000_000_000 : Double(value)
        return Date(timeIntervalSince1970: seconds + appleEpoch)
    }

    static func appleValue(from date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 - appleEpoch) * 1_000_000_000)
    }

    // MARK: - Conversations

    func loadConversations() throws -> [Conversation] {
        var handlesByChat: [Int64: [String]] = [:]
        try db.query("""
            SELECT chj.chat_id AS chat_id, h.id AS handle
            FROM chat_handle_join chj JOIN handle h ON h.ROWID = chj.handle_id
            """) { row in
            if let h = row.string("handle") {
                handlesByChat[row.int("chat_id"), default: []].append(h)
            }
        }

        var merged: [String: Conversation] = [:]
        try db.query("""
            SELECT c.ROWID AS rowid, c.guid AS guid, c.chat_identifier AS ident, c.display_name AS name,
                   c.style AS style, c.service_name AS service,
                   COUNT(cmj.message_id) AS cnt, MAX(cmj.message_date) AS last
            FROM chat c LEFT JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
            GROUP BY c.ROWID
            """) { row in
            let rowID = row.int("rowid")
            let handles = Array(Set(handlesByChat[rowID] ?? [])).sorted()
            let isGroup = row.int("style") == 43 || handles.count > 1
            let ident = row.string("ident") ?? row.string("guid") ?? "\(rowID)"
            // The Messages app shows the iMessage and SMS threads with one person as one
            // conversation, so merge one-on-one chats by the person's normalized handle.
            let key = isGroup ? "group:\(row.string("guid") ?? ident)" : "dm:\(HandleFormat.normalize(ident))"
            let name = row.string("name").flatMap { $0.isEmpty ? nil : $0 }
            let last = Self.date(fromApple: row.int("last"))
            let service = row.string("service") ?? ""

            if var existing = merged[key] {
                existing.internalIDs.append(rowID)
                existing.messageCount += Int(row.int("cnt"))
                existing.services.insert(service)
                existing.handles = Array(Set(existing.handles + handles)).sorted()
                if let last, last > (existing.lastDate ?? .distantPast) { existing.lastDate = last }
                if let name, existing.title.isEmpty { existing.title = name }
                merged[key] = existing
            } else {
                merged[key] = Conversation(
                    id: key, source: .iMessage, title: name ?? "",
                    handles: handles.isEmpty ? [ident] : handles,
                    isGroup: isGroup, services: [service],
                    messageCount: Int(row.int("cnt")), lastDate: last, internalIDs: [rowID]
                )
            }
        }
        return merged.values
            .filter { $0.messageCount > 0 }
            .sorted { ($0.lastDate ?? .distantPast) > ($1.lastDate ?? .distantPast) }
    }

    // MARK: - Messages

    private func col(_ name: String, _ fallback: String = "NULL") -> String {
        messageColumns.contains(name) ? "m.\(name) AS \(name)" : "\(fallback) AS \(name)"
    }

    /// Loads every message in the conversation, oldest first. Reactions are attached to the
    /// message they react to rather than shown as separate lines.
    func loadMessages(for conversation: Conversation) throws -> [Message] {
        let ids = conversation.internalIDs.map(String.init).joined(separator: ",")
        guard !ids.isEmpty else { return [] }

        let attachments = try loadAttachments(chatIDs: ids)

        var messages: [Message] = []
        var indexByGUID: [String: Int] = [:]
        var rawReactions: [(target: String, type: Int64, emoji: String?, sender: String?, fromMe: Bool, date: Date)] = []

        let sql = """
            SELECT DISTINCT m.ROWID AS rowid, m.guid AS guid, m.text AS text, m.attributedBody AS body,
                   m.date AS date, m.is_from_me AS from_me, m.service AS service, h.id AS handle,
                   \(col("associated_message_guid")), \(col("associated_message_type", "0")),
                   \(col("associated_message_emoji")), \(col("date_edited", "0")), \(col("date_retracted", "0")),
                   \(col("item_type", "0")), \(col("group_title")), \(col("group_action_type", "0")),
                   \(col("thread_originator_guid")), \(col("message_summary_info"))
            FROM message m
            JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE cmj.chat_id IN (\(ids))
            ORDER BY m.date, m.ROWID
            """

        try db.query(sql) { row in
            guard let date = Self.date(fromApple: row.int("date")) else { return }
            let guid = row.string("guid") ?? "row-\(row.int("rowid"))"
            let fromMe = row.int("from_me") != 0
            let handle = fromMe ? nil : row.string("handle")
            let assocType = row.int("associated_message_type")

            // Tapbacks / reactions (2000-2007 add, 3000-3007 remove).
            if (2000...3999).contains(assocType) {
                if let target = row.string("associated_message_guid") {
                    rawReactions.append((Self.stripReactionPrefix(target), assocType, row.string("associated_message_emoji"), handle, fromMe, date))
                }
                return
            }

            var msg = Message(
                id: guid, rowID: row.int("rowid"), date: date, isFromMe: fromMe,
                senderHandle: handle, service: row.string("service") ?? ""
            )

            let itemType = row.int("item_type")
            if itemType != 0 {
                msg.systemEvent = Self.describeSystemEvent(itemType: itemType, actionType: row.int("group_action_type"), title: row.string("group_title"))
            }

            if let text = row.string("text"), !text.isEmpty {
                msg.text = text
            } else if let body = row.data("body") {
                if let decoded = AttributedBodyDecoder.decode(body) {
                    msg.text = decoded
                } else {
                    msg.decodeFailed = true
                }
            }
            msg.text = msg.text.map(Self.cleanText).flatMap { $0.isEmpty ? nil : $0 }

            msg.attachments = attachments[msg.rowID] ?? []
            msg.editedDate = Self.date(fromApple: row.int("date_edited"))
            msg.unsentDate = Self.date(fromApple: row.int("date_retracted"))
            if msg.unsentDate == nil, msg.editedDate != nil, msg.text == nil, msg.attachments.isEmpty {
                // Older schemas mark "Undo Send" only as an edit that removed all content.
                msg.unsentDate = msg.editedDate
                msg.editedDate = nil
            }
            if let summary = row.data("message_summary_info"), msg.editedDate != nil {
                msg.editHistory = Self.editHistory(from: summary)
            }
            msg.replyToID = row.string("thread_originator_guid")

            // Skip empty rows that carry nothing a reader could see (delivery receipts etc).
            if msg.text == nil && msg.attachments.isEmpty && msg.systemEvent == nil && msg.unsentDate == nil && !msg.decodeFailed {
                return
            }
            indexByGUID[guid] = messages.count
            messages.append(msg)
        }

        applyReactions(rawReactions, to: &messages, index: indexByGUID)
        return messages
    }

    private func applyReactions(_ raw: [(target: String, type: Int64, emoji: String?, sender: String?, fromMe: Bool, date: Date)],
                                to messages: inout [Message], index: [String: Int]) {
        // Replay in order: each person keeps at most one reaction per message; removals cancel it.
        var state: [String: [String: Reaction]] = [:]
        for r in raw.sorted(by: { $0.date < $1.date }) {
            let who = r.fromMe ? "me" : (r.sender ?? "?")
            if r.type >= 3000 {
                state[r.target]?[who] = nil
            } else {
                let (label, symbol) = Self.reactionLabel(type: r.type, emoji: r.emoji)
                state[r.target, default: [:]][who] = Reaction(label: label, symbol: symbol, senderHandle: r.sender, isFromMe: r.fromMe, date: r.date)
            }
        }
        for (target, byPerson) in state {
            guard let i = index[target] else { continue }
            messages[i].reactions = byPerson.values.sorted { $0.date < $1.date }
        }
    }

    private func loadAttachments(chatIDs: String) throws -> [Int64: [Attachment]] {
        var result: [Int64: [Attachment]] = [:]
        try db.query("""
            SELECT maj.message_id AS mid, a.filename AS filename, a.mime_type AS mime, a.uti AS uti,
                   a.transfer_name AS tname, a.total_bytes AS bytes
            FROM message_attachment_join maj
            JOIN attachment a ON a.ROWID = maj.attachment_id
            WHERE maj.message_id IN (SELECT message_id FROM chat_message_join WHERE chat_id IN (\(chatIDs)))
            ORDER BY maj.message_id, a.ROWID
            """) { row in
            var path = row.string("filename")
            if let p = path, p.hasPrefix("~") { path = (p as NSString).expandingTildeInPath }
            // Skip the plugin payload files Messages uses for link previews.
            if let p = path, p.hasSuffix(".pluginPayloadAttachment") { return }
            result[row.int("mid"), default: []].append(Attachment(
                path: path, originalName: row.string("tname"), mimeType: row.string("mime"),
                uti: row.string("uti"), byteCount: row.int("bytes")
            ))
        }
        return result
    }

    // MARK: - Helpers

    static func stripReactionPrefix(_ guid: String) -> String {
        if let slash = guid.firstIndex(of: "/") { return String(guid[guid.index(after: slash)...]) }
        if guid.hasPrefix("bp:") { return String(guid.dropFirst(3)) }
        return guid
    }

    static func reactionLabel(type: Int64, emoji: String?) -> (String, String) {
        switch type {
        case 2000: return ("Loved", "♥")
        case 2001: return ("Liked", "👍")
        case 2002: return ("Disliked", "👎")
        case 2003: return ("Laughed at", "😂")
        case 2004: return ("Emphasized", "‼️")
        case 2005: return ("Questioned", "❓")
        case 2006: return ("Reacted \(emoji ?? "")", emoji ?? "•")
        case 2007: return ("Reacted with a sticker", "▣")
        default: return ("Reacted", "•")
        }
    }

    static func describeSystemEvent(itemType: Int64, actionType: Int64, title: String?) -> String {
        switch itemType {
        case 1: return actionType == 1 ? "removed a person from the conversation" : "added a person to the conversation"
        case 2: return "named the conversation \u{201C}\(title ?? "")\u{201D}"
        case 3: return actionType == 1 ? "changed the group photo" : "left the conversation"
        case 4: return "shared their location"
        case 5: return "kept an audio message"
        case 6: return "started FaceTime"
        default: return "conversation event (type \(itemType))"
        }
    }

    /// Removes the object-replacement characters Messages puts where an attachment sits.
    static func cleanText(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{FFFC}", with: "")
         .replacingOccurrences(of: "\u{FFFD}", with: "")
         .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Best effort: earlier versions of an edited message live in message_summary_info
    /// under "ec" (edited content): part index -> [{ d: date, t: archived text }].
    static func editHistory(from data: Data) -> [EditVersion] {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let ec = plist["ec"] as? [String: Any] else { return [] }
        var out: [EditVersion] = []
        for key in ec.keys.sorted() {
            guard let versions = ec[key] as? [[String: Any]] else { continue }
            for v in versions {
                guard let t = v["t"] as? Data, let text = AttributedBodyDecoder.decode(t) else { continue }
                var date: Date?
                if let n = v["d"] as? NSNumber { date = Self.date(fromApple: n.int64Value) }
                out.append(EditVersion(date: date, text: cleanText(text)))
            }
        }
        return out
    }
}

enum HandleFormat {
    /// Phone numbers keep their last 10 digits; emails are lowercased.
    static func normalize(_ handle: String) -> String {
        if handle.contains("@") { return handle.lowercased() }
        let digits = handle.filter(\.isNumber)
        if digits.count >= 10 { return String(digits.suffix(10)) }
        return digits.isEmpty ? handle.lowercased() : digits
    }

    /// +15551234567 -> +1 (555) 123-4567 for US numbers; others unchanged.
    static func pretty(_ handle: String) -> String {
        let digits = handle.filter(\.isNumber)
        if handle.hasPrefix("+1"), digits.count == 11 {
            let d = Array(digits)
            return "+1 (\(String(d[1...3]))) \(String(d[4...6]))-\(String(d[7...10]))"
        }
        return handle
    }
}
