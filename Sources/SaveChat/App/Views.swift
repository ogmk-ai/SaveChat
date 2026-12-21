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
            } else if store.source == .kakaoTalk && store.conversations.isEmpty && !store.isLoading {
                KakaoTalkHelpView()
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

            if store.source == .kakaoTalk {
                Button {
                    store.importKakaoTalkFiles()
                } label: {
                    Label("Import KakaoTalk export…", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            TextField("Search name or number", text: $store.search)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)

            // A plain lazy stack instead of List: the sidebar List left blank gaps
            // when scrolling through long conversation lists.
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(store.filteredConversations) { c in
                        ConversationRow(conversation: c, selected: c.id == store.selectedConversationID)
                            .onTapGesture { store.selectedConversationID = c.id }
                            .contextMenu {
                                if c.source == .kakaoTalk {
                                    Button("Remove from SaveChat") { store.removeKakaoTalk(c) }
                                }
                            }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
        }
        .onChange(of: store.source) { _ in
            store.selectedConversationID = nil
            Task { await store.reload() }
        }
    }
}

struct ConversationRow: View {
    @EnvironmentObject var store: AppStore
    let conversation: Conversation
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: conversation.isGroup ? "person.3.fill" : "person.fill")
                    .foregroundStyle(selected ? .white : .secondary)
                    .frame(width: 20)
                Text(store.title(for: conversation))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            HStack {
                Text("\(conversation.messageCount) messages")
                Spacer()
                if let d = conversation.lastDate {
                    Text(d, format: .dateTime.month(.abbreviated).day().year())
                }
            }
            .font(.caption)
            .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary)
        }
        .foregroundStyle(selected ? Color.white : Color.primary)
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(selected ? Color.accentColor : Color.clear)
        )
        .contentShape(Rectangle())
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
            HStack(spacing: 14) {
                DatePicker("From", selection: store.fromDay, displayedComponents: .date)
                    .datePickerStyle(.compact)
                    .fixedSize()
                DatePicker("To", selection: store.toDay, in: store.rangeStart..., displayedComponents: .date)
                    .datePickerStyle(.compact)
                    .fixedSize()
                Button("All dates") { store.showAllDates() }
                    .buttonStyle(.link)
                Spacer()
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
                    if !message.service.isEmpty {
                        Text(message.service).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(message.date, format: .dateTime.month().day().year().hour().minute().second())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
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
                if let status = store.currentKakaoCheck?.statuses[message.id], status != .notChecked {
                    Label(status.label, systemImage: status.isMatch ? "checkmark.seal" : "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(status.isMatch ? .green : .orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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
            if !store.kakaoSenders.isEmpty {
                Section("KakaoTalk") {
                    Picker("Which name is you?", selection: $store.kakaoMe) {
                        Text("Not sure").tag(String?.none)
                        ForEach(store.kakaoSenders, id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                }
                Section("Check against iPhone backup") {
                    if let c = store.currentKakaoCheck {
                        Label("\(c.matched) of \(c.checkable) messages match", systemImage: c.matched == c.checkable ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(c.matched == c.checkable ? .green : .orange)
                        Text("Exact text \(c.count(.exactText)) · length \(c.count(.lengthConsistent)) · media \(c.count(.mediaMatched))")
                            .font(.caption).foregroundStyle(.secondary)
                        if c.count(.textDiffers) + c.count(.notFound) > 0 {
                            Text("\(c.count(.textDiffers)) differ, \(c.count(.notFound)) not found")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        if !c.missingFromExport.isEmpty {
                            Text("\(c.missingFromExport.count) in the backup but missing from the export")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    } else {
                        Text("Compares every message's time, sender and text with KakaoTalk's own database in your newest Finder backup of your iPhone.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button {
                        store.verifyKakaoTalkAgainstBackup()
                    } label: {
                        HStack {
                            if store.isVerifying { ProgressView().controlSize(.small) }
                            Text(store.isVerifying ? "Checking…" : (store.currentKakaoCheck == nil ? "Check against iPhone backup" : "Check again"))
                        }
                    }
                    .disabled(store.isVerifying || store.kakaoMe == nil)
                    if store.kakaoMe == nil {
                        Text("Pick which name is you first.").font(.caption).foregroundStyle(.secondary)
                    }
                }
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

struct KakaoTalkHelpView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import a KakaoTalk chat").font(.title2).bold()
            Text("KakaoTalk encrypts the chats it stores on your Mac, so SaveChat uses KakaoTalk's own export instead.")
            VStack(alignment: .leading, spacing: 6) {
                Text("On your iPhone:").bold()
                Text("1. Open the chat, tap the menu (≡) at the top right, then the gear (Settings).")
                Text("2. Tap Export Chat (대화 내용 내보내기), then Export text only.")
                Text("3. Send the file to this Mac, for example with AirDrop or Save to Files.")
                Text("On KakaoTalk for Mac:").bold().padding(.top, 6)
                Text("Open the chat, click the menu (≡) at the top right, and choose Export Chat (대화 내보내기).")
            }
            if let err = store.errorMessage {
                Text(err).foregroundStyle(.red)
            }
            Button("Import KakaoTalk export…") { store.importKakaoTalkFiles() }
                .buttonStyle(.borderedProminent)
        }
        .padding(30)
        .frame(maxWidth: 560)
    }
}
