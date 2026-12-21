import Foundation

/// Holds the KakaoTalk export files the user has imported. Each file is one conversation.
/// The file is copied and fingerprinted on import, like the other sources' databases.
final class KakaoTalkReader: MessageSourceReader, @unchecked Sendable {
    static let savedPathsKey = "kakaoTalkFiles"

    struct Imported {
        let conversation: Conversation
        let messages: [Message]
        let senders: [String]
        let extraction: ExtractionInfo
    }

    private(set) var imported: [String: Imported] = [:]
    let sourceNames: [String: String] = [:]
    let timeZone: TimeZone

    init(paths: [String], timeZone: TimeZone) {
        self.timeZone = timeZone
        for p in paths {
            _ = try? importFile(URL(fileURLWithPath: p))
        }
    }

    @discardableResult
    func importFile(_ url: URL) throws -> Conversation {
        let (folder, prints) = try FileSnapshot.copy(files: [url])
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        let data = try Data(contentsOf: copy)
        guard let raw = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw SQLiteError(message: "\(url.lastPathComponent) isn't a text file SaveChat can read.")
        }

        let parsed = KakaoTalkParser(timeZone: timeZone).parse(raw)
        guard !parsed.lines.isEmpty else {
            throw SQLiteError(message: "SaveChat found no KakaoTalk messages in \(url.lastPathComponent). Make sure it's a file from KakaoTalk's Export chat.")
        }

        let id = "kt:" + (prints.first?.sha256 ?? url.path)
        var messages: [Message] = []
        var senders: [String] = []
        for (i, line) in parsed.lines.enumerated() {
            var m = Message(id: "\(id)#\(i)", rowID: Int64(i), date: line.date, isFromMe: false,
                            senderHandle: line.sender, service: "KakaoTalk")
            if let s = line.sender {
                if !senders.contains(s) { senders.append(s) }
                m.text = line.text
            } else {
                m.systemEvent = line.text
            }
            messages.append(m)
        }

        let title = parsed.title ?? url.deletingPathExtension().lastPathComponent
        let conv = Conversation(
            id: id, source: .kakaoTalk, title: title, handles: senders,
            isGroup: senders.count > 2, services: ["KakaoTalk"],
            messageCount: messages.count, lastDate: messages.last?.date, internalIDs: []
        )

        var desc = "Chat history exported with KakaoTalk's own Export chat feature (\(parsed.format)), file \u{201C}\(url.lastPathComponent)\u{201D}, then read by SaveChat. KakaoTalk export files record times without a time zone; they were read as \(timeZone.identifier) time."
        if let saved = parsed.savedLine { desc += " The file's header says: \u{201C}\(saved)\u{201D}." }
        let info = FileSnapshot.makeExtractionInfo(sourceApp: "KakaoTalk (exported chat file)", sourceDescription: desc, files: prints)

        imported[id] = Imported(conversation: conv, messages: messages, senders: senders, extraction: info)
        return conv
    }

    func remove(_ id: String) {
        imported[id] = nil
    }

    var extraction: ExtractionInfo {
        imported.values.first?.extraction
            ?? FileSnapshot.makeExtractionInfo(sourceApp: "KakaoTalk (exported chat file)", sourceDescription: "", files: [])
    }

    func extraction(for conversation: Conversation) -> ExtractionInfo {
        imported[conversation.id]?.extraction ?? extraction
    }

    func loadConversations() throws -> [Conversation] {
        imported.values.map(\.conversation).sorted { ($0.lastDate ?? .distantPast) > ($1.lastDate ?? .distantPast) }
    }

    func loadMessages(for conversation: Conversation) throws -> [Message] {
        imported[conversation.id]?.messages ?? []
    }

    func senders(for conversation: Conversation) -> [String] {
        imported[conversation.id]?.senders ?? []
    }

    /// For one-on-one exports the header names the other person, so the remaining sender is you.
    func guessMe(for conversation: Conversation) -> String? {
        let s = senders(for: conversation)
        if s.count == 2, s.contains(conversation.title) { return s.first { $0 != conversation.title } }
        return nil
    }
}
