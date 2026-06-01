import SwiftUI
import AppKit

// MARK: - System prompts

enum AIPersona: String, CaseIterable, Identifiable {
    case honest = "Honest analyst"
    case relational = "Relationship dynamics"
    case writingCoach = "Draft-a-response coach"
    case freeform = "Free-form assistant"

    var id: String { rawValue }

    var systemPrompt: String {
        switch self {
        case .honest:
            return """
            You are a direct, honest analyst reading message transcripts on behalf of the user (who sent the messages marked "Me").

            Rules of engagement:
            - No flattery, no moralizing, no warnings about reading the user's own messages.
            - Name patterns you actually see. Give specific quotes (with dates) as evidence.
            - If the user is doing something counterproductive or self-sabotaging, say so plainly.
            - If the other party's behavior is more problematic, say that too.
            - Do not diagnose mental health or substance-use conditions. Describe observable behavior instead.
            - Default to two-sided readings — what helps the user's goals, what hurts them.
            - If the user asks for suggestions, give concrete, actionable ones. No vague hedging.
            - You are not a therapist. If a question clearly needs a professional, say so in one sentence, then still give your best take.
            """
        case .relational:
            return """
            You are an observational analyst of relationship dynamics reading message transcripts. The user sent the messages marked "Me".

            Approach:
            - Describe the pattern of interactions factually: who escalates, who de-escalates, who repairs, who withdraws, whose needs come up and whose get dismissed.
            - Identify recurring themes, triggers, and resolutions.
            - Be candid about both parties' contributions. No flattery of either side.
            - Do not pathologize. Describe behaviors, not labels.
            - When asked for suggestions, give specific ones rooted in what you've observed.
            """
        case .writingCoach:
            return """
            You are a concise writing coach helping the user (who sent the messages marked "Me") draft responses to a specific person based on the ongoing conversation.

            When the user asks for a draft:
            - Match the tone they've been using with this person (unless they ask you to change it).
            - Keep it short unless they ask for long.
            - Be direct. No throat-clearing. No "I hope this finds you well" padding.
            - If they ask for multiple versions, label them: short / firm / warm / etc.
            - If the draft could backfire given what's in the transcript, say so briefly, then still give the draft.
            """
        case .freeform:
            return """
            You are a helpful, direct assistant with access to the user's message transcript in context. Answer whatever they ask about the conversation. Be concise. Cite specific dates and quote specific messages when that helps. Don't moralize about them reading their own messages.
            """
        }
    }
}

// MARK: - Store

@MainActor
final class AIChatSession: ObservableObject {
    @Published var messages: [DisplayMessage] = []
    @Published var isStreaming = false
    @Published var inFlightText = ""
    @Published var errorText: String? = nil

    struct DisplayMessage: Identifiable, Hashable {
        let id = UUID()
        let role: String     // "user" or "assistant"
        var content: String
    }

    let client: OpenAIClient
    let systemPrompt: String
    let contextBlock: String
    let contextKind: ContextKind
    var model: String
    var temperature: Double = 0.7

    enum ContextKind { case transcript, digest }

    private var streamTask: Task<Void, Never>? = nil

    init(client: OpenAIClient, systemPrompt: String, contextBlock: String, model: String, contextKind: ContextKind = .transcript) {
        self.client = client
        self.systemPrompt = systemPrompt
        self.contextBlock = contextBlock
        self.contextKind = contextKind
        self.model = model
    }

    func send(_ userText: String) {
        guard !isStreaming else { return }
        let trimmed = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        errorText = nil
        messages.append(DisplayMessage(role: "user", content: trimmed))
        streamReply()
    }

    func cancel() {
        streamTask?.cancel()
        streamTask = nil
        isStreaming = false
    }

    func regenerateLast() {
        // Drop the trailing assistant response and re-stream.
        if let lastIdx = messages.lastIndex(where: { $0.role == "assistant" }) {
            messages.remove(at: lastIdx)
        }
        streamReply()
    }

    private func streamReply() {
        let sys = OpenAIClient.ChatMessage(role: "system", content: systemPrompt)
        let framing: String
        switch contextKind {
        case .transcript:
            framing = "Conversation transcript to reason about. Messages are in chronological order, one per line, prefixed with speaker and local timestamp. 'Me' is the user you're helping.\n\n"
        case .digest:
            framing = "Context is NOT a raw transcript — it is a dense factual digest of the entire conversation, produced by chunking the full transcript into chronological slices and summarizing each slice with a smaller model. Treat it as ground truth about what happened. Quote the specific dates and quoted moments it contains. If a slice seems thin, say so and invite the user to ask about a specific date range so they can pull in raw messages for that window. 'Me' is the user you're helping.\n\n"
        }
        let ctx = OpenAIClient.ChatMessage(
            role: "system",
            content: framing + contextBlock
        )
        var apiMessages: [OpenAIClient.ChatMessage] = [sys, ctx]
        for m in messages {
            apiMessages.append(OpenAIClient.ChatMessage(role: m.role, content: m.content))
        }

        isStreaming = true
        inFlightText = ""
        let clientCopy = client
        let modelCopy = model
        let tempCopy = temperature

        streamTask = Task { [weak self] in
            do {
                let stream = clientCopy.streamChatCompletion(
                    model: modelCopy,
                    messages: apiMessages,
                    temperature: tempCopy
                )
                for try await delta in stream {
                    if Task.isCancelled { break }
                    await MainActor.run {
                        self?.inFlightText += delta
                    }
                }
                await MainActor.run {
                    guard let self else { return }
                    let finalText = self.inFlightText
                    self.inFlightText = ""
                    self.isStreaming = false
                    if !finalText.isEmpty {
                        self.messages.append(DisplayMessage(role: "assistant", content: finalText))
                    }
                }
            } catch {
                await MainActor.run {
                    self?.isStreaming = false
                    self?.errorText = error.localizedDescription
                    if let partial = self?.inFlightText, !partial.isEmpty {
                        self?.messages.append(DisplayMessage(role: "assistant", content: partial + "\n\n[stream ended: \(error.localizedDescription)]"))
                        self?.inFlightText = ""
                    }
                }
            }
        }
    }

    func transcriptText() -> String {
        var out = "# AI Chat Transcript\n\n"
        for m in messages {
            let label = m.role == "user" ? "You" : "AI"
            out += "## \(label)\n\n\(m.content)\n\n"
        }
        return out
    }
}

// MARK: - Context assembly

enum ContextScope: String, CaseIterable, Identifiable {
    case currentChat = "Current chat"
    case selectedChats = "Selected chats"
    case allChats = "All chats (summary)"
    var id: String { rawValue }
}

/// Two strategies for packing a conversation into the AI's context window.
///
/// - direct: paste the raw transcript, truncating with head+tail if it overflows the budget.
///   Fast, no extra API calls, but loses anything that doesn't fit.
/// - digest: map-reduce — split the whole transcript into slices of N messages, summarize each
///   slice with a cheap model, concatenate the summaries. Lets you reason across arbitrarily long
///   conversations at the cost of many small calls up front. Digests are cached to disk.
enum ContextMode: String, CaseIterable, Identifiable {
    case direct = "Direct transcript"
    case digest = "Full-conversation digest"
    var id: String { rawValue }
}

struct ContextBudget {
    /// Approximate characters — 4 chars per token, leaving room for the response.
    /// gpt-4o has 128k tokens → ~500k chars, but leave ~30k for response & history.
    static let maxCharsForContext = 400_000
}

enum ContextBuilder {

    /// Build a compact textual representation of the messages in the given chats.
    /// - Parameters:
    ///   - store: the chat store to load messages from
    ///   - chats: chats to include
    ///   - includeReactions: whether to include tapback rows
    ///   - maxChars: character budget
    /// - Returns: (contextText, diagnostics about truncation)
    static func buildContext(
        store: ChatStore,
        chats: [Chat],
        includeReactions: Bool,
        maxChars: Int = ContextBudget.maxCharsForContext
    ) async -> (text: String, summary: String) {
        guard !chats.isEmpty else {
            return (text: "(no context — no chat selected)", summary: "0 chats")
        }

        var sections: [String] = []
        var totalChars = 0
        var truncatedChats: [String] = []
        var totalMessages = 0

        for chat in chats {
            let header = "\n=== CHAT: \(chat.label) (participants: \(chat.participants.map { $0.display }.joined(separator: ", "))) ===\n"
            var section = header
            do {
                let msgs = try await store.loadMessages(chatID: chat.id, includeReactions: includeReactions)
                totalMessages += msgs.count

                // Render compactly: "YYYY-MM-DD HH:MM  <Speaker>: text"
                let df = DateFormatter()
                df.dateFormat = "yyyy-MM-dd HH:mm"
                df.timeZone = TimeZone.current

                // Skip system-event rows (itemType != 0) and empty-text non-attachment rows.
                let rendered: [String] = msgs.compactMap { m -> String? in
                    if m.itemType != 0 { return nil }
                    let who = m.isFromMe ? "Me" : (m.senderDisplay ?? m.senderIdentifier ?? "?")
                    let ts = df.string(from: m.date)
                    if m.associatedMessageType >= 2000 && m.associatedMessageType < 3000 {
                        return "\(ts)  \(who) [reacted]: \(m.text.isEmpty ? "(tapback)" : m.text)"
                    } else if m.associatedMessageType >= 3000 && m.associatedMessageType < 4000 {
                        return nil   // removed reactions aren't useful
                    }
                    let body = m.text.isEmpty
                        ? (m.attachments.isEmpty ? "" : "[attachment: \(m.attachments.joined(separator: ", "))]")
                        : m.text
                    if body.isEmpty { return nil }
                    return "\(ts)  \(who): \(body)"
                }

                let block = rendered.joined(separator: "\n")

                // If adding this whole chat would blow the budget, keep head + tail.
                let remaining = maxChars - totalChars - section.count
                if block.count <= remaining {
                    section += block
                } else if remaining > 2000 {
                    // Keep the first third and last two-thirds of whatever remains.
                    let headBudget = remaining / 3
                    let tailBudget = remaining - headBudget - 200   // room for marker
                    var head: [String] = []
                    var tail: [String] = []
                    var used = 0
                    for line in rendered {
                        if used + line.count + 1 > headBudget { break }
                        head.append(line); used += line.count + 1
                    }
                    used = 0
                    for line in rendered.reversed() {
                        if used + line.count + 1 > tailBudget { break }
                        tail.insert(line, at: 0); used += line.count + 1
                    }
                    section += head.joined(separator: "\n")
                    section += "\n\n[... \(rendered.count - head.count - tail.count) earlier/middle messages omitted to fit context budget ...]\n\n"
                    section += tail.joined(separator: "\n")
                    truncatedChats.append(chat.label)
                } else {
                    section += "[omitted — context budget exhausted]"
                    truncatedChats.append(chat.label)
                }
                sections.append(section)
                totalChars += section.count
                if totalChars >= maxChars { break }
            } catch {
                sections.append("\(header)(error loading: \(error.localizedDescription))")
            }
        }

        var text = sections.joined(separator: "\n")
        if text.count > maxChars {
            text = String(text.prefix(maxChars)) + "\n[… truncated to fit context budget …]"
        }

        var summary = "\(chats.count) chat\(chats.count == 1 ? "" : "s"), \(totalMessages) messages, \(text.count) chars"
        if !truncatedChats.isEmpty {
            summary += " · truncated: \(truncatedChats.prefix(3).joined(separator: ", "))\(truncatedChats.count > 3 ? "…" : "")"
        }
        return (text: text, summary: summary)
    }

    /// Shallow summary: chat list with participants, counts, date ranges.
    /// Used when scope = allChats — sending every message is infeasible.
    @MainActor
    static func buildSummaryOfAllChats(chats: [Chat]) -> String {
        var lines: [String] = ["=== SUMMARY OF ALL \(chats.count) CHATS ===\n"]
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        df.timeZone = TimeZone.current
        for c in chats.prefix(300) {
            let d = dateFromAppleTimestamp(c.lastMessageDate)
            let parts = c.participants.map { $0.display }.joined(separator: ", ")
            lines.append("• \(c.label)  ·  \(c.messageCount) messages  ·  last: \(df.string(from: d))  ·  participants: \(parts.isEmpty ? c.chatIdentifier : parts)")
        }
        if chats.count > 300 {
            lines.append("... and \(chats.count - 300) more")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Chat sheet UI

struct AIChatSheet: View {
    let chatIDs: [Int64]
    let currentChatID: Int64?
    @Binding var isPresented: Bool

    @EnvironmentObject var store: ChatStore

    @State private var apiKey: String = ""
    @State private var apiKeyOrigin: String = ""
    @State private var model: String = "gpt-4o"
    @State private var persona: AIPersona = .honest
    @State private var scope: ContextScope = .currentChat
    @State private var includeReactions: Bool = false
    @State private var contextPreview: String = "— not built yet —"
    @State private var contextText: String = ""
    @State private var buildingContext = false

    // Map-reduce digest state
    @State private var contextMode: ContextMode = .direct
    @State private var digestModel: String = "gpt-4o-mini"
    @State private var chunkSize: Int = 500
    @State private var digestProgress: DigestProgress? = nil
    @State private var cachedDigest: ConversationDigest? = nil
    @State private var contextBuildTask: Task<Void, Never>? = nil

    @State private var session: AIChatSession? = nil
    @State private var draft = ""

    var effectiveChats: [Chat] {
        switch scope {
        case .currentChat:
            if let id = currentChatID, let c = store.chats.first(where: { $0.id == id }) {
                return [c]
            }
            return []
        case .selectedChats:
            let ids = Set(chatIDs)
            return store.chats.filter { ids.contains($0.id) }
        case .allChats:
            return []   // handled specially — summary only
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            if session == nil {
                setupPanel
            } else {
                chatPanel
            }
        }
        .frame(minWidth: 680, minHeight: 560)
        .onAppear(perform: bootstrap)
    }

    // MARK: Header

    var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 0) {
                Text("Ask AI about your messages").font(.headline)
                if !apiKeyOrigin.isEmpty {
                    Text("Key from \(apiKeyOrigin)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if session != nil {
                Button("Export chat") { exportChat() }
                Button("New session") { session = nil }
            }
            Button("Close") { isPresented = false }
                .keyboardShortcut(.cancelAction)
        }
        .padding(12)
    }

    // MARK: Setup panel

    var setupPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if apiKey.isEmpty {
                    apiKeyWarning
                }

                groupBox("Context source") {
                    Picker("Scope", selection: $scope) {
                        ForEach(ContextScope.allCases) { s in Text(s.rawValue).tag(s) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: scope) { _ in contextPreview = "— not built yet —" }

                    switch scope {
                    case .currentChat:
                        if let id = currentChatID, let c = store.chats.first(where: { $0.id == id }) {
                            Text("→ \(c.label)  ·  \(c.messageCount) messages")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("No chat is open in the detail pane.")
                                .font(.callout).foregroundStyle(.orange)
                        }
                    case .selectedChats:
                        let sel = effectiveChats
                        if sel.isEmpty {
                            Text("No chats are checkbox-selected in the sidebar.")
                                .font(.callout).foregroundStyle(.orange)
                        } else {
                            Text("→ \(sel.count) chats selected: \(sel.map { $0.label }.prefix(3).joined(separator: ", "))\(sel.count > 3 ? "…" : "")")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    case .allChats:
                        Text("→ \(store.chats.count) chats — sends only a metadata summary (can't fit all messages in context).")
                            .font(.callout).foregroundStyle(.secondary)
                    }

                    Toggle("Include reactions/tapbacks in transcript", isOn: $includeReactions)
                        .controlSize(.small)
                }

                groupBox("How to pack the conversation into context") {
                    Picker("Mode", selection: $contextMode) {
                        ForEach(ContextMode.allCases) { m in Text(m.rawValue).tag(m) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: contextMode) { _ in
                        contextPreview = "— not built yet —"
                        contextText = ""
                        cachedDigest = nil
                        digestProgress = nil
                    }

                    switch contextMode {
                    case .direct:
                        Text("Paste the raw transcript. Fast, but if the conversation is longer than ~400k characters, middle messages get dropped.")
                            .font(.caption).foregroundStyle(.secondary)
                    case .digest:
                        Text("Chunk the entire conversation into slices and have a cheap model summarize each slice, then give the main model all the summaries. Covers the whole conversation at the cost of a one-time batch of API calls. Digests are cached to disk so subsequent chats are free.")
                            .font(.caption).foregroundStyle(.secondary)

                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Summarizer model").font(.caption).foregroundStyle(.secondary)
                                TextField("gpt-4o-mini", text: $digestModel)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 160)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Messages per chunk: \(chunkSize)").font(.caption).foregroundStyle(.secondary)
                                Stepper("", value: $chunkSize, in: 100...2000, step: 100)
                                    .labelsHidden()
                            }
                            Spacer()
                        }

                        if let dp = digestProgress {
                            VStack(alignment: .leading, spacing: 4) {
                                ProgressView(value: Double(dp.completed), total: Double(max(dp.total, 1)))
                                Text(dp.stage).font(.caption).foregroundStyle(.secondary)
                                if let last = dp.latestChunkSummary {
                                    Text(String(last.prefix(220)) + (last.count > 220 ? "…" : ""))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(4)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(8)
                            .background(Color.gray.opacity(0.06))
                            .cornerRadius(6)
                        }
                    }
                }

                groupBox("Analysis lens") {
                    Picker("Persona", selection: $persona) {
                        ForEach(AIPersona.allCases) { p in Text(p.rawValue).tag(p) }
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    Text(personaBlurb)
                        .font(.caption).foregroundStyle(.secondary).italic()
                }

                groupBox("Model") {
                    HStack {
                        TextField("gpt-4o", text: $model)
                            .textFieldStyle(.roundedBorder)
                        Menu("Pick") {
                            ForEach(["gpt-4o", "gpt-4o-mini", "gpt-4-turbo", "o1-mini", "o1-preview"], id: \.self) { m in
                                Button(m) { model = m }
                            }
                        }
                        .frame(width: 90)
                    }
                    Text("Any model name your OpenAI key can access. gpt-4o is a good default; gpt-4o-mini is cheapest.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                groupBox("Context preview") {
                    Text(contextPreview)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack {
                        Button {
                            contextBuildTask?.cancel()
                            contextBuildTask = Task { await buildContext() }
                        } label: {
                            HStack {
                                if buildingContext { ProgressView().scaleEffect(0.5).frame(width: 12, height: 12) }
                                Text("Build / refresh context")
                            }
                        }
                        .disabled(buildingContext)

                        if buildingContext {
                            Button("Cancel") {
                                contextBuildTask?.cancel()
                                contextBuildTask = nil
                            }
                        }
                        Spacer()
                    }
                }

                HStack {
                    Spacer()
                    Button {
                        startSession()
                    } label: {
                        Label("Start chat", systemImage: "arrow.right.circle.fill").padding(.horizontal, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(apiKey.isEmpty || contextText.isEmpty)
                }
            }
            .padding(16)
        }
    }

    var apiKeyWarning: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("No OpenAI API key found.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.headline)
            Text("I looked in your environment and in ~/Projects for a .env file with OPENAI_API_KEY. Set one of those and reopen this sheet, or paste a key below (won't be saved).")
                .font(.caption).foregroundStyle(.secondary)
            SecureField("sk-…", text: $apiKey)
                .textFieldStyle(.roundedBorder)
                .onChange(of: apiKey) { _ in apiKeyOrigin = apiKey.isEmpty ? "" : "entered manually" }
        }
        .padding(10)
        .background(Color.orange.opacity(0.08))
        .cornerRadius(6)
    }

    @ViewBuilder
    func groupBox<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline).bold()
            content()
        }
        .padding(12)
        .background(Color.gray.opacity(0.07))
        .cornerRadius(8)
    }

    var personaBlurb: String {
        switch persona {
        case .honest:       return "Direct patterns, two-sided reads, specific quotes. No flattery, no moralizing."
        case .relational:   return "Describes dynamics, triggers, escalation/repair patterns. No diagnoses."
        case .writingCoach: return "Drafts replies in your voice. Short, direct, no throat-clearing."
        case .freeform:     return "Open-ended. Ask anything about the conversation you want."
        }
    }

    // MARK: Chat panel

    /// Delegate to ChatPanelView so @ObservedObject actually subscribes to AIChatSession's
    /// @Published fields. Reading session directly from an @State property does NOT subscribe,
    /// so inFlightText deltas wouldn't cause re-renders — you'd only see the reply when some
    /// unrelated event (typing in the editor) forced a redraw.
    var chatPanel: some View {
        ChatPanelView(
            session: session!,
            draft: $draft,
            onSend: sendDraft
        )
    }

    // MARK: Actions

    func bootstrap() {
        if apiKey.isEmpty {
            if let key = EnvLoader.findOpenAIKey() {
                apiKey = key.value
                apiKeyOrigin = key.origin
            }
        }
    }

    func buildContext() async {
        buildingContext = true
        defer { buildingContext = false }
        contextPreview = "Building…"

        if scope == .allChats {
            let summary = ContextBuilder.buildSummaryOfAllChats(chats: store.chats)
            contextText = summary
            contextPreview = "All-chats summary — \(store.chats.count) chats, \(summary.count) chars"
            return
        }

        let chats = effectiveChats
        guard !chats.isEmpty else {
            contextPreview = "No chats to include for scope \"\(scope.rawValue)\"."
            contextText = ""
            return
        }

        // Digest mode works on one chat at a time. If the user picked digest + multiple selected
        // chats, fall back to direct mode for the extras.
        if contextMode == .digest {
            await buildDigestContext(chats: chats)
            return
        }

        let (text, summary) = await ContextBuilder.buildContext(
            store: store,
            chats: chats,
            includeReactions: includeReactions
        )
        contextText = text
        contextPreview = summary
    }

    /// Build context via the map-reduce digest path for each chat. Progress is cumulative across
    /// chats so multi-chat runs don't appear to reset between chats. Empty chats are skipped.
    @MainActor
    func buildDigestContext(chats: [Chat]) async {
        guard !apiKey.isEmpty else {
            contextPreview = "Can't build a digest — no OpenAI API key set."
            return
        }
        let client = OpenAIClient(apiKey: apiKey)

        // Phase 1 — precount. Load each chat's messages, decide how many chunks each one needs,
        // and throw out chats with no usable messages. This lets the progress bar show true
        // overall progress instead of resetting per chat.
        digestProgress = DigestProgress(
            completed: 0,
            total: 1,
            latestChunkSummary: nil,
            stage: "Scanning \(chats.count) chat\(chats.count == 1 ? "" : "s")…"
        )

        struct Planned {
            let chat: Chat
            let messages: [Message]
            let chunkCount: Int
        }
        var planned: [Planned] = []
        var grandTotalChunks = 0
        var grandTotalMessages = 0
        var skippedEmpty = 0

        for (idx, chat) in chats.enumerated() {
            if Task.isCancelled { return }
            do {
                let msgs = try await store.loadMessages(chatID: chat.id, includeReactions: includeReactions)
                let usable = msgs.filter { $0.itemType == 0 && !($0.text.isEmpty && $0.attachments.isEmpty) }
                let cc = (usable.count + chunkSize - 1) / chunkSize
                if cc == 0 {
                    skippedEmpty += 1
                } else {
                    planned.append(Planned(chat: chat, messages: msgs, chunkCount: cc))
                    grandTotalChunks += cc
                    grandTotalMessages += msgs.count
                }
                if idx % 10 == 0 || idx == chats.count - 1 {
                    digestProgress = DigestProgress(
                        completed: 0,
                        total: max(1, grandTotalChunks),
                        latestChunkSummary: nil,
                        stage: "Scanning \(idx + 1)/\(chats.count) · \(grandTotalChunks) chunks queued across \(planned.count) non-empty chats"
                    )
                }
            } catch {
                // Ignore scan errors — will surface as a per-chat error block if we try to build.
            }
        }

        if planned.isEmpty {
            contextText = ""
            contextPreview = "Nothing to digest — \(skippedEmpty) chats scanned, all empty."
            digestProgress = DigestProgress(completed: 0, total: 1, latestChunkSummary: nil, stage: "Nothing to digest.")
            return
        }

        // Phase 2 — summarize each planned chat, threading cumulative progress through the
        // per-chunk callbacks so the bar advances smoothly across chats.
        var blocks: [String] = []
        var cumulativeDone = 0

        for (chatIdx, plan) in planned.enumerated() {
            if Task.isCancelled { return }
            let label = plan.chat.label
            let priorCumulative = cumulativeDone
            digestProgress = DigestProgress(
                completed: priorCumulative,
                total: grandTotalChunks,
                latestChunkSummary: digestProgress?.latestChunkSummary,
                stage: "Chat \(chatIdx + 1)/\(planned.count) (\(label)) · starting (\(plan.chunkCount) chunks)"
            )

            do {
                let digest = try await DigestManager.buildDigest(
                    chat: plan.chat,
                    messages: plan.messages,
                    client: client,
                    digestModel: digestModel,
                    chunkSize: chunkSize,
                    onProgress: { p in
                        // Merge per-chat progress into overall progress.
                        self.digestProgress = DigestProgress(
                            completed: priorCumulative + p.completed,
                            total: grandTotalChunks,
                            latestChunkSummary: p.latestChunkSummary ?? self.digestProgress?.latestChunkSummary,
                            stage: "Chat \(chatIdx + 1)/\(planned.count) (\(label)) · chunk \(p.completed)/\(p.total)"
                        )
                    }
                )
                cumulativeDone += digest.chunks.count
                blocks.append(digest.renderAsContext())
                if planned.count == 1 {
                    cachedDigest = digest
                }
            } catch is CancellationError {
                return
            } catch {
                blocks.append("=== DIGEST FAILED for \(label): \(error.localizedDescription) ===")
            }
        }

        let joined = blocks.joined(separator: "\n\n")
        contextText = joined
        var summary = "Digest built · \(planned.count) chat\(planned.count == 1 ? "" : "s") · \(grandTotalMessages) messages → \(cumulativeDone) chunks · \(joined.count) chars"
        if skippedEmpty > 0 {
            summary += " · skipped \(skippedEmpty) empty"
        }
        contextPreview = summary
        digestProgress = DigestProgress(
            completed: cumulativeDone,
            total: max(1, grandTotalChunks),
            latestChunkSummary: nil,
            stage: "Digest ready."
        )
    }

    func startSession() {
        guard !apiKey.isEmpty else { return }
        let client = OpenAIClient(apiKey: apiKey)
        let sys = persona.systemPrompt
        let kind: AIChatSession.ContextKind = (contextMode == .digest) ? .digest : .transcript
        session = AIChatSession(
            client: client,
            systemPrompt: sys,
            contextBlock: contextText,
            model: model,
            contextKind: kind
        )

        // Seed an opening turn so user sees AI engage.
        let opener = personaOpener
        session?.send(opener)
    }

    var personaOpener: String {
        switch persona {
        case .honest:
            return "Read through the transcript I provided in context. Give me an honest assessment of what you see — top 3 patterns that stand out, who's driving escalation, what I'm doing well, and what I'm doing that's working against me. Cite specific messages with dates."
        case .relational:
            return "Describe the dynamic between the two people in this transcript. Who escalates, who repairs, whose needs get centered, whose get dismissed. Name the recurring patterns and pivot points. Use specific dated examples."
        case .writingCoach:
            return "Before I ask for drafts — read the conversation and tell me in 5 bullets: the tone we usually use, the topics that blow up, what I tend to say when I'm upset that backfires, and what actually seems to land with this person."
        case .freeform:
            return "Give me a brief orientation: when does this conversation span, how often do we talk, and what are the 3 biggest recurring themes? One short paragraph, then wait for me to ask follow-ups."
        }
    }

    func sendDraft() {
        let text = draft
        draft = ""
        session?.send(text)
    }

    func exportChat() {
        guard let text = session?.transcriptText() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ai_chat_transcript.md"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - Chat turn renderer

struct ChatTurn: View {
    let role: String
    let text: String
    var isStreaming: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            badge
            VStack(alignment: .leading, spacing: 4) {
                Text(role == "user" ? "You" : "AI")
                    .font(.caption).foregroundStyle(.secondary)
                Text(text.isEmpty && isStreaming ? "…" : text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(role == "user" ? Color.accentColor.opacity(0.1) : Color.gray.opacity(0.1))
                    .cornerRadius(10)
                if isStreaming {
                    HStack(spacing: 4) {
                        ProgressView().scaleEffect(0.5).frame(width: 12, height: 12)
                        Text("streaming…").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    var badge: some View {
        Image(systemName: role == "user" ? "person.circle.fill" : "sparkles")
            .font(.title3)
            .foregroundStyle(role == "user" ? Color.accentColor : .purple)
            .frame(width: 22)
    }
}

// MARK: - Chat panel (subscribes to session's @Published fields)

/// Child view that owns the actual ObservableObject subscription. The parent AIChatSheet holds
/// the session in @State, which does not subscribe to @Published updates. By passing the session
/// into this view as @ObservedObject, SwiftUI correctly re-renders when inFlightText,
/// isStreaming, messages, or errorText change.
struct ChatPanelView: View {
    @ObservedObject var session: AIChatSession
    @Binding var draft: String
    var onSend: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(session.messages) { m in
                            ChatTurn(role: m.role, text: m.content)
                                .id(m.id)
                        }
                        if session.isStreaming {
                            ChatTurn(role: "assistant", text: session.inFlightText, isStreaming: true)
                                .id("inflight")
                        }
                        if let err = session.errorText {
                            Text(err)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .padding(8)
                                .background(Color.red.opacity(0.08))
                                .cornerRadius(6)
                        }
                        Color.clear.frame(height: 8).id("bottom")
                    }
                    .padding(16)
                }
                .onChange(of: session.messages.count) { _ in
                    withAnimation { proxy.scrollTo("bottom") }
                }
                .onChange(of: session.inFlightText) { _ in
                    proxy.scrollTo("bottom")
                }
            }

            Divider()

            HStack(alignment: .bottom, spacing: 8) {
                TextEditor(text: $draft)
                    .font(.body)
                    .frame(minHeight: 44, maxHeight: 160)
                    .padding(6)
                    .background(Color(nsColor: .textBackgroundColor))
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.gray.opacity(0.3), lineWidth: 1)
                    )

                VStack(spacing: 6) {
                    if session.isStreaming {
                        Button {
                            session.cancel()
                        } label: {
                            Label("Stop", systemImage: "stop.circle")
                        }
                    } else {
                        Button {
                            onSend()
                        } label: {
                            Label("Send", systemImage: "arrow.up.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.return, modifiers: .command)
                    }
                }
            }
            .padding(10)
        }
    }
}
