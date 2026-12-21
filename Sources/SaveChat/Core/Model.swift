import Foundation

/// The messaging apps SaveChat knows about. Each one gets its own reader that
/// produces the shared model below, so the PDF looks the same for every app.
enum SourceKind: String, CaseIterable, Identifiable {
    case iMessage
    case whatsApp
    case kakaoTalk

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .iMessage: return "iMessage / SMS"
        case .whatsApp: return "WhatsApp"
        case .kakaoTalk: return "KakaoTalk"
        }
    }

    var isAvailable: Bool { true }

    /// Heading for the PDF cover page.
    var conversationHeading: String {
        switch self {
        case .iMessage: return "Text Message Conversation"
        case .whatsApp: return "WhatsApp Conversation"
        case .kakaoTalk: return "KakaoTalk Conversation"
        }
    }
}

/// Fingerprint of one source file, recorded at the moment it was copied.
struct SourceFileFingerprint: Hashable {
    let name: String
    let originalPath: String
    let byteCount: Int64
    let modified: Date?
    let sha256: String
}

/// How and when the data was pulled, for the exhibit's extraction note.
struct ExtractionInfo {
    let sourceApp: String           // e.g. "Apple Messages (macOS)"
    let sourceDescription: String   // e.g. "Messages database synced from iPhone via Messages in iCloud"
    let copiedAt: Date
    let files: [SourceFileFingerprint]
    let computerName: String
    let macOSVersion: String
    let appVersion: String
}

struct Conversation: Identifiable, Hashable {
    let id: String
    let source: SourceKind
    var title: String
    var handles: [String]          // other participants' phone numbers / emails
    var isGroup: Bool
    var services: Set<String>      // iMessage, SMS, RCS...
    var messageCount: Int
    var lastDate: Date?
    /// Reader-specific keys (chat ROWIDs for iMessage).
    var internalIDs: [Int64]
}

struct Attachment: Hashable {
    let path: String?          // absolute path on this Mac, if known
    let originalName: String?  // name as sent
    let mimeType: String?
    let uti: String?
    let byteCount: Int64

    var exists: Bool {
        guard let path else { return false }
        return FileManager.default.fileExists(atPath: path)
    }

    var isImage: Bool {
        if let mimeType, mimeType.hasPrefix("image/") { return true }
        if let uti, uti.hasPrefix("public.jpeg") || uti.hasPrefix("public.png") || uti.hasPrefix("public.heic") || uti == "com.compuserve.gif" { return true }
        return false
    }

    var displayName: String {
        originalName ?? path.map { ($0 as NSString).lastPathComponent } ?? "attachment"
    }
}

struct Reaction: Hashable {
    let label: String          // "Loved", "Liked", "Reacted 🎉"...
    let symbol: String         // "♥", "👍", "🎉"...
    let senderHandle: String?
    let isFromMe: Bool
    let date: Date
}

struct EditVersion: Hashable {
    let date: Date?
    let text: String
}

struct Message: Identifiable, Hashable {
    let id: String             // stable id (iMessage guid)
    let rowID: Int64
    let date: Date
    var isFromMe: Bool
    var senderHandle: String?  // nil when isFromMe (except KakaoTalk, where it is the sender's name)
    let service: String        // iMessage, SMS, RCS...
    var text: String?
    var attachments: [Attachment] = []
    var reactions: [Reaction] = []
    var editedDate: Date?
    /// Earlier versions of an edited message, when the database still has them.
    var editHistory: [EditVersion] = []
    var unsentDate: Date?
    var replyToID: String?
    /// Group events such as "renamed the group" are kept and shown, not hidden.
    var systemEvent: String?
    /// Set when the text could not be decoded, so the PDF says so instead of silently dropping it.
    var decodeFailed = false
}

/// Turns phone numbers / emails into names.
protocol NameResolver {
    func name(for handle: String) -> String?
}

/// One per messaging app. Each reader works from its own snapshot copy of the app's data.
protocol MessageSourceReader: AnyObject {
    var extraction: ExtractionInfo { get }
    /// Names the app itself knows (for example WhatsApp profile names), keyed by normalized handle.
    var sourceNames: [String: String] { get }
    func loadConversations() throws -> [Conversation]
    func loadMessages(for conversation: Conversation) throws -> [Message]
    /// The extraction note for one conversation (imported files each have their own).
    func extraction(for conversation: Conversation) -> ExtractionInfo
}

extension MessageSourceReader {
    func extraction(for conversation: Conversation) -> ExtractionInfo { extraction }
}

/// Tries the Mac's Contacts first, then names the messaging app knows.
struct CombinedNames: NameResolver {
    let contacts: NameResolver
    let sourceNames: [String: String]

    func name(for handle: String) -> String? {
        contacts.name(for: handle) ?? sourceNames[HandleFormat.normalize(handle)]
    }
}
