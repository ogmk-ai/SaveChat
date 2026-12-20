import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppStore: ObservableObject {
    @Published var source: SourceKind = .iMessage
    @Published var conversations: [Conversation] = []
    @Published var search = ""
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var needsFullDiskAccess = false

    @Published var selectedConversationID: String? {
        didSet { if oldValue != selectedConversationID { openSelected() } }
    }
    @Published var messages: [Message] = []
    @Published var selectedIDs: Set<String> = []
    @Published var rangeStart = Date()
    @Published var rangeEnd = Date()
    /// First and last day of the open conversation, used to bound the date pickers.
    @Published var conversationStart = Date()
    @Published var conversationEnd = Date()

    @Published var options = ExhibitOptions()
    @Published var isExporting = false
    @Published var lastExportURL: URL?

    private var reader: MessageSourceReader?

    /// Contacts first, then names the messaging app itself knows.
    var names: NameResolver {
        CombinedNames(contacts: contacts, sourceNames: reader?.sourceNames ?? [:])
    }
    let contacts = ContactBook()

    init() {
        let d = UserDefaults.standard
        options.ownerName = d.string(forKey: "ownerName") ?? "Me"
        options.ownerHandle = d.string(forKey: "ownerHandle") ?? ""
        options.preparedBy = d.string(forKey: "preparedBy") ?? ""
        if let tz = d.string(forKey: "timeZone"), let zone = TimeZone(identifier: tz) { options.timeZone = zone }
    }

    // MARK: - Loading

    func start() async {
        await contacts.load()
        await reload()
    }

    func reload() async {
        conversations = []
        reader = nil
        guard source.isAvailable else { return }
        let kind = source
        isLoading = true
        errorMessage = nil
        needsFullDiskAccess = false
        defer { isLoading = false }
        do {
            let (newReader, convs) = try await Task.detached(priority: .userInitiated) { () throws -> (MessageSourceReader, [Conversation]) in
                let r: MessageSourceReader
                if kind == .whatsApp {
                    r = try WhatsAppReader()
                } else {
                    r = try IMessageReader()
                }
                return (r, try r.loadConversations())
            }.value
            guard kind == source else { return }
            reader = newReader
            conversations = convs
        } catch let e as SourceError {
            needsFullDiskAccess = e.needsFullDiskAccess
            errorMessage = e.localizedDescription
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openSelected() {
        messages = []
        selectedIDs = []
        guard let conv = selectedConversation, let reader else { return }
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try reader.loadMessages(for: conv)
                }.value
                guard selectedConversationID == conv.id else { return }
                messages = loaded
                rangeStart = Calendar.current.startOfDay(for: loaded.first?.date ?? Date())
                let lastDay = Calendar.current.startOfDay(for: loaded.last?.date ?? Date())
                rangeEnd = Self.endOfDay(lastDay)
                conversationStart = rangeStart
                conversationEnd = rangeEnd
                selectedIDs = Set(loaded.map(\.id))
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Derived

    var selectedConversation: Conversation? {
        conversations.first { $0.id == selectedConversationID }
    }

    func title(for c: Conversation) -> String {
        if !c.title.isEmpty { return c.title }
        let resolver = names
        let list = c.handles.map { resolver.name(for: $0) ?? HandleFormat.pretty($0) }
        return list.isEmpty ? "Unknown" : list.joined(separator: ", ")
    }

    func senderName(_ m: Message) -> String {
        if m.isFromMe { return options.ownerName.isEmpty ? "Me" : options.ownerName }
        guard let h = m.senderHandle else { return "Unknown" }
        return names.name(for: h) ?? HandleFormat.pretty(h)
    }

    var filteredConversations: [Conversation] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return conversations }
        let digits = q.filter(\.isNumber)
        return conversations.filter { c in
            title(for: c).lowercased().contains(q)
                || c.handles.contains { $0.lowercased().contains(q) || (!digits.isEmpty && $0.filter(\.isNumber).contains(digits)) }
        }
    }

    var messagesInRange: [Message] {
        messages.filter { $0.date >= rangeStart && $0.date <= rangeEnd }
    }

    var selectedInRange: [Message] {
        messagesInRange.filter { selectedIDs.contains($0.id) }
    }

    func isSelected(_ id: String) -> Binding<Bool> {
        Binding(
            get: { self.selectedIDs.contains(id) },
            set: { on in
                if on { self.selectedIDs.insert(id) } else { self.selectedIDs.remove(id) }
            }
        )
    }

    static func endOfDay(_ d: Date) -> Date {
        let start = Calendar.current.startOfDay(for: d)
        return Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: start) ?? start
    }

    /// Date-only bindings: "From" means the start of that day, "To" the end of that day.
    var fromDay: Binding<Date> {
        Binding(get: { self.rangeStart }, set: { self.rangeStart = Calendar.current.startOfDay(for: $0) })
    }

    var toDay: Binding<Date> {
        Binding(get: { self.rangeEnd }, set: { self.rangeEnd = Self.endOfDay($0) })
    }

    func showAllDates() {
        rangeStart = conversationStart
        rangeEnd = conversationEnd
    }

    func selectAllInRange() { selectedIDs.formUnion(messagesInRange.map(\.id)) }
    func selectNoneInRange() { selectedIDs.subtract(messagesInRange.map(\.id)) }

    // MARK: - Export

    func exportPDF() {
        guard let conv = selectedConversation, let reader else { return }
        rememberOptions()

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let safeTitle = title(for: conv).replacingOccurrences(of: "/", with: "-")
        panel.nameFieldStringValue = "Messages - \(safeTitle).pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let content = ExhibitContent(
            conversation: conv,
            title: title(for: conv),
            selected: selectedInRange,
            totalInRange: messagesInRange.count,
            rangeStart: rangeStart,
            rangeEnd: rangeEnd,
            allMessagesByID: Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }),
            extraction: reader.extraction,
            resolver: names
        )
        let opts = options
        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ExhibitRenderer(content: content, options: opts).render(to: url)
                }.value
                lastExportURL = url
                NSWorkspace.shared.open(url)
            } catch {
                errorMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    private func rememberOptions() {
        let d = UserDefaults.standard
        d.set(options.ownerName, forKey: "ownerName")
        d.set(options.ownerHandle, forKey: "ownerHandle")
        d.set(options.preparedBy, forKey: "preparedBy")
        d.set(options.timeZone.identifier, forKey: "timeZone")
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
