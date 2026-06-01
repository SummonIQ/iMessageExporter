import SwiftUI
import AppKit
import UniformTypeIdentifiers

@main
struct iMessageExporterApp: App {
    @StateObject private var store = ChatStore()

    var body: some Scene {
        WindowGroup("iMessage Exporter") {
            RootView()
                .environmentObject(store)
                .frame(minWidth: 960, minHeight: 640)
        }
        .windowStyle(.titleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

// MARK: - Root

struct RootView: View {
    @EnvironmentObject var store: ChatStore
    @State private var selectedChats: Set<Int64> = []
    @State private var activeChat: Int64? = nil
    @State private var showingExport = false
    @State private var showingAI = false

    var body: some View {
        Group {
            if let err = store.error {
                ErrorView(message: err) {
                    store.error = nil
                    Task { await store.loadChats() }
                }
            } else {
                NavigationSplitView {
                    ChatListView(selectedChats: $selectedChats, activeChat: $activeChat)
                        .frame(minWidth: 300)
                } detail: {
                    if let cid = activeChat {
                        MessageListView(
                            chatID: cid,
                            onExport: { showingExport = true },
                            onAskAI: { showingAI = true }
                        )
                    } else {
                        EmptyStateView(
                            selectedCount: selectedChats.count,
                            onExport: { showingExport = true },
                            onAskAI: { showingAI = true }
                        )
                    }
                }
            }
        }
        .task { await store.loadChats() }
        .sheet(isPresented: $showingExport) {
            let ids: [Int64] = !selectedChats.isEmpty
                ? Array(selectedChats)
                : (activeChat.map { [$0] } ?? [])
            ExportSheet(chatIDs: ids, isPresented: $showingExport)
                .environmentObject(store)
        }
        .sheet(isPresented: $showingAI) {
            AIChatSheet(
                chatIDs: Array(selectedChats),
                currentChatID: activeChat,
                isPresented: $showingAI
            )
            .environmentObject(store)
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    showingAI = true
                } label: {
                    Label("Ask AI", systemImage: "sparkles")
                }
                .keyboardShortcut("k", modifiers: .command)
                .help("Chat with AI about your messages (⌘K)")
            }
        }
    }
}

struct EmptyStateView: View {
    let selectedCount: Int
    let onExport: () -> Void
    let onAskAI: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "message.fill")
                .font(.system(size: 72))
                .foregroundStyle(.secondary.opacity(0.6))
            Text("Select a conversation")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Click a chat in the sidebar to view messages.\nCheck the circle to select multiple chats for bulk export.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.tertiary)
                .font(.callout)
            HStack(spacing: 10) {
                if selectedCount > 0 {
                    Button {
                        onExport()
                    } label: {
                        Label("Export \(selectedCount) selected chats", systemImage: "square.and.arrow.up")
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                Button {
                    onAskAI()
                } label: {
                    Label("Ask AI", systemImage: "sparkles")
                        .padding(.horizontal, 8)
                }
                .controlSize(.large)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

struct ErrorView: View {
    let message: String
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield")
                .font(.system(size: 60))
                .foregroundStyle(.red)
            Text("Can't open Messages database")
                .font(.title2).bold()
            Text(message)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                Text("To fix this:")
                    .font(.headline)
                Text("1. Open **System Settings → Privacy & Security → Full Disk Access**")
                Text("2. Add the app you're running this from (Terminal, Xcode, or the built iMessageExporter.app)")
                Text("3. Restart this app")
            }
            .padding()
            .frame(maxWidth: 500)
            .background(Color.gray.opacity(0.1))
            .cornerRadius(8)

            HStack {
                Button("Open Privacy Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Button("Retry") { onRetry() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// MARK: - Chat list (sidebar)

struct ChatListView: View {
    @EnvironmentObject var store: ChatStore
    @Binding var selectedChats: Set<Int64>
    @Binding var activeChat: Int64?
    @State private var filter = ""

    var filtered: [Chat] {
        guard !filter.isEmpty else { return store.chats }
        let q = filter.lowercased()
        return store.chats.filter {
            $0.label.lowercased().contains(q)
                || $0.chatIdentifier.lowercased().contains(q)
                || $0.participants.contains { $0.identifier.lowercased().contains(q) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Search
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search conversations", text: $filter)
                    .textFieldStyle(.plain)
                if !filter.isEmpty {
                    Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.6))

            // Selection bar
            if !selectedChats.isEmpty {
                HStack {
                    Text("\(selectedChats.count) selected")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear") { selectedChats.removeAll() }
                        .font(.caption).buttonStyle(.plain)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.15))
            }

            // List
            List(filtered) { chat in
                ChatRow(
                    chat: chat,
                    isActive: activeChat == chat.id,
                    isSelected: selectedChats.contains(chat.id),
                    onToggleSelect: { toggle(chat.id) },
                    onOpen: { activeChat = chat.id }
                )
                .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 2, trailing: 6))
            }
            .listStyle(.sidebar)

            // Footer controls
            HStack {
                Button("Select All") {
                    selectedChats = Set(filtered.map { $0.id })
                }
                .disabled(filtered.isEmpty)
                Spacer()
                if store.loading {
                    HStack(spacing: 4) {
                        ProgressView().scaleEffect(0.5).frame(width: 14, height: 14)
                        Text("Loading...").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("\(store.chats.count) chats")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(8)
        }
    }

    private func toggle(_ id: Int64) {
        if selectedChats.contains(id) { selectedChats.remove(id) }
        else { selectedChats.insert(id) }
    }
}

struct ChatRow: View {
    let chat: Chat
    let isActive: Bool
    let isSelected: Bool
    let onToggleSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleSelect) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                    .font(.system(size: 16))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if chat.isGroup {
                        Image(systemName: "person.2.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(chat.label)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
                Text(chat.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
    }
}

// MARK: - Message list (detail)

struct MessageListView: View {
    let chatID: Int64
    var onExport: () -> Void
    var onAskAI: () -> Void
    @EnvironmentObject var store: ChatStore

    @State private var messages: [Message] = []
    @State private var loading = false
    @State private var filter = ""
    @State private var includeReactions = false

    var chat: Chat? { store.chats.first { $0.id == chatID } }

    var filtered: [Message] {
        guard !filter.isEmpty else { return messages }
        let q = filter.lowercased()
        return messages.filter { $0.text.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(chat?.label ?? "Conversation").font(.headline)
                    if let chat {
                        Text(chat.subtitle)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Toggle(isOn: $includeReactions) {
                    Label("Reactions", systemImage: "heart")
                }
                .toggleStyle(.button)
                .controlSize(.small)

                Button(action: onAskAI) {
                    Label("Ask AI", systemImage: "sparkles")
                }
                .help("Chat with AI about this conversation (⌘K)")

                Button(action: onExport) {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .keyboardShortcut("e", modifiers: .command)
            }
            .padding(12)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Filter bar
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter messages in this chat", text: $filter)
                    .textFieldStyle(.plain)
                if !filter.isEmpty {
                    Text("\(filtered.count) of \(messages.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button { filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))

            if loading {
                ProgressView("Loading messages...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filtered.isEmpty {
                Text(messages.isEmpty ? "No messages in this conversation" : "No matching messages")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MessagesScrollView(groups: grouped(filtered))
            }
        }
        .task(id: "\(chatID)-\(includeReactions)") { await reload() }
    }

    func reload() async {
        loading = true
        do {
            let msgs = try await store.loadMessages(chatID: chatID, includeReactions: includeReactions)
            await MainActor.run {
                self.messages = msgs
                self.loading = false
            }
        } catch {
            await MainActor.run {
                self.loading = false
                self.store.error = error.localizedDescription
            }
        }
    }

    func grouped(_ msgs: [Message]) -> [(String, [Message])] {
        let df = DateFormatter(); df.dateStyle = .full; df.timeStyle = .none
        var result: [(String, [Message])] = []
        var currentKey = ""
        for m in msgs {
            let key = df.string(from: m.date)
            if key != currentKey {
                result.append((key, [m]))
                currentKey = key
            } else {
                result[result.count - 1].1.append(m)
            }
        }
        return result
    }
}

struct MessagesScrollView: View {
    let groups: [(String, [Message])]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(groups, id: \.0) { group in
                        Text(group.0)
                            .font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 14).padding(.bottom, 4)
                        ForEach(group.1) { m in
                            MessageBubble(message: m)
                                .id(m.id)
                        }
                    }
                    Color.clear.frame(height: 20).id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }
}

struct MessageBubble: View {
    let message: Message

    var timeText: String {
        let df = DateFormatter(); df.dateFormat = "h:mm a"
        return df.string(from: message.date)
    }

    var isReaction: Bool { message.associatedMessageType >= 2000 && message.associatedMessageType < 4000 }
    var isSystemEvent: Bool { message.itemType != 0 }
    var senderName: String {
        if message.isFromMe { return "Me" }
        return message.senderDisplay ?? message.senderIdentifier ?? "?"
    }

    var body: some View {
        if isSystemEvent {
            systemEventRow
        } else {
            HStack(alignment: .bottom, spacing: 8) {
                if message.isFromMe { Spacer(minLength: 80) }
                VStack(alignment: message.isFromMe ? .trailing : .leading, spacing: 2) {
                    if !message.isFromMe {
                        Text(senderName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                    }
                    bubbleContent
                    HStack(spacing: 4) {
                        if !message.attachments.isEmpty {
                            Image(systemName: "paperclip").font(.caption2)
                            Text(message.attachments.count == 1
                                 ? message.attachments.first!
                                 : "\(message.attachments.count) attachments")
                                .font(.caption2)
                        }
                        Text(timeText).font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                }
                if !message.isFromMe { Spacer(minLength: 80) }
            }
            .padding(.vertical, 1)
        }
    }

    @ViewBuilder
    var bubbleContent: some View {
        if isReaction {
            let kind = reactionLabel(message.associatedMessageType)
            Text("\(kind) — \(message.text.isEmpty ? "(message)" : message.text)")
                .italic()
                .font(.caption)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Color.gray.opacity(0.2))
                .foregroundStyle(.secondary)
                .clipShape(Capsule())
        } else {
            let displayText = message.text.isEmpty
                ? (message.attachments.isEmpty ? "(empty)" : "[attachment]")
                : message.text
            Text(displayText)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(message.isFromMe ? Color.accentColor : Color.gray.opacity(0.22))
                .foregroundStyle(message.isFromMe ? Color.white : .primary)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .textSelection(.enabled)
        }
    }

    var systemEventRow: some View {
        Text(systemEventText)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .italic()
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 4)
    }

    var systemEventText: String {
        switch message.itemType {
        case 1: return "(participant change)"
        case 2: return "(chat renamed)"
        case 3: return "(\(senderName) left)"
        case 4: return "(shared location)"
        case 5: return "(audio message was kept)"
        case 6: return "(photos shared)"
        default: return "(system event)"
        }
    }

    func reactionLabel(_ type: Int) -> String {
        switch type {
        case 2000: return "❤️ loved"
        case 2001: return "👍 liked"
        case 2002: return "👎 disliked"
        case 2003: return "😂 laughed at"
        case 2004: return "‼️ emphasized"
        case 2005: return "❓ questioned"
        case 3000...3005: return "(removed reaction)"
        default: return "(reaction)"
        }
    }
}

// MARK: - Export sheet

struct ExportSheet: View {
    let chatIDs: [Int64]
    @Binding var isPresented: Bool
    @EnvironmentObject var store: ChatStore

    @State private var format: ExportFormat = .txt
    @State private var includeReactions = false
    @State private var exporting = false
    @State private var status = ""
    @State private var statusColor = Color.secondary

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: "square.and.arrow.up")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading) {
                    Text("Export \(chatIDs.count) conversation\(chatIDs.count == 1 ? "" : "s")")
                        .font(.title3).bold()
                    if chatIDs.count > 1 {
                        Text("Each conversation will be saved as a separate file inside a zip archive.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Format").font(.headline)
                Picker("Format", selection: $format) {
                    Text("Plain text").tag(ExportFormat.txt)
                    Text("CSV").tag(ExportFormat.csv)
                    Text("JSON").tag(ExportFormat.json)
                    Text("HTML (styled)").tag(ExportFormat.html)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text(format.description)
                    .font(.caption).foregroundStyle(.secondary)
            }

            Toggle("Include reactions (tapbacks)", isOn: $includeReactions)
                .help("When on, 'loved', 'liked', etc. are exported as separate rows.")

            if !status.isEmpty {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button {
                    Task { await doExport() }
                } label: {
                    HStack {
                        if exporting { ProgressView().scaleEffect(0.5).frame(width: 14, height: 14) }
                        Text(exporting ? "Exporting..." : "Choose location & export")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(exporting || chatIDs.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 460)
    }

    func doExport() async {
        exporting = true
        status = ""
        defer { exporting = false }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        if chatIDs.count == 1 {
            let chat = store.chats.first { $0.id == chatIDs[0] }
            let safe = (chat?.label ?? "chat").replacingOccurrences(of: "/", with: "_")
            panel.nameFieldStringValue = "\(safe).\(format.rawValue)"
            panel.allowedContentTypes = [format.utType]
        } else {
            panel.nameFieldStringValue = "imessage_export.zip"
        }

        guard await MainActor.run(body: { panel.runModal() }) == .OK,
              let url = panel.url else {
            return
        }

        do {
            if chatIDs.count == 1 {
                status = "Loading messages..."
                let msgs = try await store.loadMessages(chatID: chatIDs[0], includeReactions: includeReactions)
                let chat = store.chats.first { $0.id == chatIDs[0] }
                status = "Writing file..."
                let content = Exporter.render(messages: msgs, chat: chat, format: format)
                try content.write(to: url, atomically: true, encoding: .utf8)
            } else {
                let tmpDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("imessage_export_\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

                for (i, cid) in chatIDs.enumerated() {
                    await MainActor.run { status = "Rendering \(i+1) of \(chatIDs.count)..." }
                    let msgs = try await store.loadMessages(chatID: cid, includeReactions: includeReactions)
                    let chat = store.chats.first { $0.id == cid }
                    let content = Exporter.render(messages: msgs, chat: chat, format: format)
                    let safe = (chat?.label ?? "chat_\(cid)")
                        .replacingOccurrences(of: "/", with: "_")
                        .replacingOccurrences(of: ":", with: "_")
                    let fname = "\(safe)_\(cid).\(format.rawValue)"
                    try content.write(to: tmpDir.appendingPathComponent(fname), atomically: true, encoding: .utf8)
                }

                await MainActor.run { status = "Zipping..." }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                task.arguments = ["-jr", url.path, tmpDir.path]
                try task.run()
                task.waitUntilExit()
                try? FileManager.default.removeItem(at: tmpDir)
            }

            await MainActor.run {
                status = "Exported to \(url.lastPathComponent)"
                statusColor = .green
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await MainActor.run {
                isPresented = false
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        } catch {
            await MainActor.run {
                status = "Error: \(error.localizedDescription)"
                statusColor = .red
            }
        }
    }
}
