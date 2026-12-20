import SwiftUI

@main
struct SaveChatApp: App {
    @StateObject private var store = AppStore()

    var body: some Scene {
        WindowGroup("SaveChat") {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 1080, minHeight: 660)
                .task { await store.start() }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 260, ideal: 300)
        } detail: {
            if store.needsFullDiskAccess {
                FullDiskAccessView()
            } else if !store.source.isAvailable {
                ComingSoonView(source: store.source)
            } else if store.selectedConversation != nil {
                ConversationView()
            } else {
                VStack(spacing: 8) {
                    if store.isLoading { ProgressView() }
                    Text(store.isLoading ? "Reading messages…" : "Choose a conversation on the left.")
                        .foregroundStyle(.secondary)
                    if let err = store.errorMessage {
                        Text(err).foregroundStyle(.red).multilineTextAlignment(.center).padding()
                    }
                }
            }
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        VStack(spacing: 0) {
            Picker("App", selection: $store.source) {
                ForEach(SourceKind.allCases) { s in
                    Text(s.displayName).tag(s)
                }
            }
            .pickerStyle(.menu)
            .padding(10)

            TextField("Search name or number", text: $store.search)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)

            List(store.filteredConversations, selection: $store.selectedConversationID) { c in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Image(systemName: c.isGroup ? "person.3.fill" : "person.fill")
                            .foregroundStyle(.secondary)
                        Text(store.title(for: c)).lineLimit(1)
                    }
                    HStack {
                        Text("\(c.messageCount) messages")
                        Spacer()
                        if let d = c.lastDate {
                            Text(d, format: .dateTime.month(.abbreviated).day().year())
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
        .onChange(of: store.source) { _ in
            store.selectedConversationID = nil
            Task { await store.reload() }
        }
    }
}

struct ConversationView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                Divider()
                if store.isLoading && store.messages.isEmpty {
                    Spacer()
                    ProgressView("Loading conversation…")
                    Spacer()
                } else {
                    List(store.messagesInRange) { m in
                        MessageRow(message: m)
                    }
                    .listStyle(.inset)
                }
            }
            Divider()
            ExportPanel()
                .frame(width: 320)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let c = store.selectedConversation {
                Text(store.title(for: c)).font(.title2).bold()
            }
            HStack {
                DatePicker("From", selection: $store.rangeStart)
                DatePicker("To", selection: $store.rangeEnd)
            }
            HStack {
                Text("\(store.selectedInRange.count) of \(store.messagesInRange.count) messages selected")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Select all") { store.selectAllInRange() }
                Button("Select none") { store.selectNoneInRange() }
            }
        }
        .padding(12)
    }
}

struct MessageRow: View {
    @EnvironmentObject var store: AppStore
    let message: Message

    var body: some View {
        Toggle(isOn: store.isSelected(message.id)) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(store.senderName(message))
                        .bold()
                        .foregroundStyle(message.isFromMe ? Color.accentColor : Color.primary)
                    Text(message.date, format: .dateTime.month().day().year().hour().minute().second())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if !message.service.isEmpty {
                        Text(message.service).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if let event = message.systemEvent {
                    Text(event).italic().foregroundStyle(.secondary)
                }
                if message.unsentDate != nil {
                    Text("Unsent").italic().foregroundStyle(.orange)
                }
                if let text = message.text {
                    Text(text).lineLimit(6).textSelection(.enabled)
                } else if message.decodeFailed {
                    Text("Text could not be read").italic().foregroundStyle(.orange)
                }
                if !message.attachments.isEmpty {
                    Label("\(message.attachments.count) attachment\(message.attachments.count == 1 ? "" : "s")", systemImage: "paperclip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !message.reactions.isEmpty {
                    Text(message.reactions.map(\.symbol).joined(separator: " "))
                        .font(.caption)
                }
                if message.editedDate != nil {
                    Text("Edited").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
        .toggleStyle(.checkbox)
    }
}

struct ExportPanel: View {
    @EnvironmentObject var store: AppStore

    private var timeZoneID: Binding<String> {
        Binding(
            get: { store.options.timeZone.identifier },
            set: { if let tz = TimeZone(identifier: $0) { store.options.timeZone = tz } }
        )
    }

    var body: some View {
        Form {
            Section("Exhibit") {
                TextField("Exhibit label", text: $store.options.exhibitLabel)
                TextField("Case caption", text: $store.options.caseCaption, prompt: Text("e.g. Smith v. Jones, No. 24-123"))
                TextField("Bates prefix", text: $store.options.batesPrefix, prompt: Text("optional, e.g. KIM"))
                TextField("Bates start", value: $store.options.batesStart, format: .number)
            }
            Section("You (the phone's owner)") {
                TextField("Your name", text: $store.options.ownerName)
                TextField("Your number or email", text: $store.options.ownerHandle)
                TextField("Prepared by", text: $store.options.preparedBy, prompt: Text("adds a signature line"))
            }
            Section("Format") {
                Picker("Time zone", selection: timeZoneID) {
                    ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
                }
                Toggle("Show photos inline", isOn: $store.options.includeImages)
            }
            Section {
                Button {
                    store.exportPDF()
                } label: {
                    HStack {
                        if store.isExporting { ProgressView().controlSize(.small) }
                        Text(store.isExporting ? "Exporting…" : "Export PDF…")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.selectedInRange.isEmpty || store.isExporting)

                if let url = store.lastExportURL {
                    Button("Show last export in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(.link)
                }
                if let err = store.errorMessage {
                    Text(err).foregroundStyle(.red).font(.caption)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct FullDiskAccessView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("SaveChat needs Full Disk Access").font(.title2).bold()
            Text("macOS protects your Messages history. To let SaveChat read it:")
            VStack(alignment: .leading, spacing: 6) {
                Text("1. Click the button below to open System Settings.")
                Text("2. Turn on SaveChat in the Full Disk Access list. If it isn't listed, click + and choose SaveChat in Applications.")
                Text("3. Quit SaveChat and open it again.")
            }
            HStack {
                Button("Open Full Disk Access settings") { store.openFullDiskAccessSettings() }
                    .buttonStyle(.borderedProminent)
                Button("Try again") { Task { await store.reload() } }
            }
            Text("SaveChat only copies the Messages database and reads the copy. It never changes your messages and sends nothing over the internet.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(30)
        .frame(maxWidth: 560)
    }
}

struct ComingSoonView: View {
    let source: SourceKind

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "hammer").font(.largeTitle).foregroundStyle(.secondary)
            Text("\(source.displayName) support is coming next.").font(.title3)
            Text("iMessage / SMS works today.").foregroundStyle(.secondary)
        }
    }
}
