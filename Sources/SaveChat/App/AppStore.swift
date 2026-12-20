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

    @Published var options = ExhibitOptions()
    @Published var isExporting = false
    @Published var lastExportURL: URL?

    private var reader: IMessageReader?
    let contacts = ContactBook()

    init() {
        let d = UserDefaults.standard
        options.ownerName = d.string(forKey: "ownerName") ?? "Me"
        options.ownerHandle = d.string(forKey: "ownerHandle") ?? ""
        options.preparedBy = d.string(forKey: "preparedBy") ?? ""
        options.caseCaption = d.string(forKey: "caseCaption") ?? ""
        options.batesPrefix = d.string(forKey: "batesPrefix") ?? ""
        if let tz = d.string(forKey: "timeZone"), let zone = TimeZone(identifier: tz) { options.timeZone = zone }
    }

    // MARK: - Loading

    func start() async {
        await contacts.load()
        await reload()
    }

    func reload() async {
        guard source == .iMessage else {
            conversations = []
            return
        }
        isLoading = true
        errorMessage = nil
        needsFullDiskAccess = false
        defer { isLoading = false }
        do {
            let (newReader, convs) = try await Task.detached(priority: .userInitiated) {
                let r = try IMessageReader()
                return (r, try r.loadConversations())
            }.value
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
                rangeEnd = Calendar.current.date(byAdding: DateComponents(day: 1, second: -1), to: lastDay) ?? lastDay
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
        let names = c.handles.map { contacts.name(for: $0) ?? HandleFormat.pretty($0) }
        return names.isEmpty ? "Unknown" : names.joined(separator: ", ")
    }

    func senderName(_ m: Message) -> String {
        if m.isFromMe { return options.ownerName.isEmpty ? "Me" : options.ownerName }
        guard let h = m.senderHandle else { return "Unknown" }
        return contacts.name(for: h) ?? HandleFormat.pretty(h)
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

    func selectAllInRange() { selectedIDs.formUnion(messagesInRange.map(\.id)) }
    func selectNoneInRange() { selectedIDs.subtract(messagesInRange.map(\.id)) }

    // MARK: - Export

    func exportPDF() {
        guard let conv = selectedConversation, let reader else { return }
        rememberOptions()

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        let safeTitle = title(for: conv).replacingOccurrences(of: "/", with: "-")
        panel.nameFieldStringValue = "\(options.exhibitLabel) - \(safeTitle).pdf"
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
            resolver: contacts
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
        d.set(options.caseCaption, forKey: "caseCaption")
        d.set(options.batesPrefix, forKey: "batesPrefix")
        d.set(options.timeZone.identifier, forKey: "timeZone")
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
