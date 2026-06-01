import Foundation

/// One chunk summary.
struct DigestChunk: Codable, Hashable {
    let index: Int              // 0-based chunk number
    let startMessageIndex: Int  // inclusive, index into the chat's message array
    let endMessageIndex: Int    // exclusive
    let firstDate: Date
    let lastDate: Date
    let messageCount: Int
    let summary: String
}

/// Cached digest of one chat. Keyed in the filename by
/// (chatID, lastMessageDate, messageCount, chunkSize, model).
struct ConversationDigest: Codable, Hashable {
    let schemaVersion: Int
    let chatID: Int64
    let chatLabel: String
    let participants: [String]
    let lastMessageDate: Int64
    let totalMessages: Int
    let chunkSize: Int
    let model: String
    let chunks: [DigestChunk]
    let generatedAt: Date

    static let currentSchemaVersion = 1

    /// Render digest as a compact context block suitable to drop in as a system message.
    func renderAsContext() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = TimeZone.current

        var out = """
        === FULL-CONVERSATION DIGEST ===
        Chat: \(chatLabel)
        Participants: \(participants.joined(separator: ", "))
        Total messages: \(totalMessages)
        Built via \(chunks.count) chunks × ~\(chunkSize) messages each, summarized by \(model)
        Generated: \(df.string(from: generatedAt))

        This is a dense, factual digest of the entire conversation, produced by
        chunking the full transcript into chronological slices and summarizing each
        slice. Use it as ground truth. Quote specific dates and moments from it
        when asked. If a slice feels thin, say so and invite the user to ask
        about a specific date range so they can pull in raw messages for that
        window.

        """
        for c in chunks {
            out += "\n── Slice \(c.index + 1)/\(chunks.count) · \(df.string(from: c.firstDate)) – \(df.string(from: c.lastDate)) · \(c.messageCount) msgs ──\n"
            out += c.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            out += "\n"
        }
        return out
    }
}

/// Progress info streamed out as a digest builds.
struct DigestProgress {
    let completed: Int
    let total: Int
    let latestChunkSummary: String?   // most recently finished chunk's summary
    let stage: String                 // human-readable ("Summarizing chunk 3/27")
}

/// Builds + caches per-chat digests. Instances are cheap; state lives on disk.
enum DigestManager {

    // MARK: - Cache paths

    static var cacheDir: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base
            .appendingPathComponent("iMessageExporter", isDirectory: true)
            .appendingPathComponent("digests", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cacheURL(
        chatID: Int64,
        lastDate: Int64,
        count: Int,
        chunkSize: Int,
        model: String
    ) -> URL {
        let safeModel = model.replacingOccurrences(of: "/", with: "_")
        let name = "chat\(chatID)_last\(lastDate)_n\(count)_cs\(chunkSize)_m-\(safeModel).json"
        return cacheDir.appendingPathComponent(name)
    }

    static func loadCached(
        chatID: Int64,
        lastDate: Int64,
        count: Int,
        chunkSize: Int,
        model: String
    ) -> ConversationDigest? {
        let url = cacheURL(chatID: chatID, lastDate: lastDate, count: count, chunkSize: chunkSize, model: model)
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let d = try? decoder.decode(ConversationDigest.self, from: data),
              d.schemaVersion == ConversationDigest.currentSchemaVersion else {
            return nil
        }
        return d
    }

    static func save(_ digest: ConversationDigest) throws {
        let url = cacheURL(
            chatID: digest.chatID,
            lastDate: digest.lastMessageDate,
            count: digest.totalMessages,
            chunkSize: digest.chunkSize,
            model: digest.model
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(digest)
        try data.write(to: url, options: [.atomic])
    }

    // MARK: - Building

    /// Build a digest for a chat. If a cached digest exists for the same
    /// (chatID, lastDate, count, chunkSize, model) it is returned immediately.
    /// Otherwise each chunk is summarized sequentially; progress callbacks fire
    /// after each chunk.
    static func buildDigest(
        chat: Chat,
        messages: [Message],
        client: OpenAIClient,
        digestModel: String,
        chunkSize: Int,
        onProgress: @escaping @MainActor (DigestProgress) -> Void
    ) async throws -> ConversationDigest {

        // Filter out system events — they confuse summarization.
        let usable = messages.filter { $0.itemType == 0 && !($0.text.isEmpty && $0.attachments.isEmpty) }

        if let cached = loadCached(
            chatID: chat.id,
            lastDate: chat.lastMessageDate,
            count: messages.count,
            chunkSize: chunkSize,
            model: digestModel
        ) {
            await onProgress(DigestProgress(
                completed: cached.chunks.count,
                total: cached.chunks.count,
                latestChunkSummary: nil,
                stage: "Loaded cached digest (\(cached.chunks.count) chunks, built \(formatted(cached.generatedAt)))"
            ))
            return cached
        }

        // Chunk into slices of `chunkSize` messages (last chunk can be smaller).
        // An empty chat produces zero chunks — nothing to summarize.
        let totalChunks = (usable.count + chunkSize - 1) / chunkSize
        var chunks: [DigestChunk] = []

        await onProgress(DigestProgress(
            completed: 0,
            total: totalChunks,
            latestChunkSummary: nil,
            stage: "Starting digest · \(totalChunks) chunks × ~\(chunkSize) messages"
        ))

        for i in 0..<totalChunks {
            if Task.isCancelled { throw CancellationError() }
            let start = i * chunkSize
            let end = min(start + chunkSize, usable.count)
            let slice = Array(usable[start..<end])
            guard !slice.isEmpty else { continue }

            let rendered = renderSliceForPrompt(slice, chat: chat)

            let system = OpenAIClient.ChatMessage(
                role: "system",
                content: chunkSummarizerSystemPrompt
            )
            let user = OpenAIClient.ChatMessage(
                role: "user",
                content: "Summarize this slice (\(slice.count) messages, chronological):\n\n\(rendered)"
            )

            let summary = try await client.chatCompletion(
                model: digestModel,
                messages: [system, user],
                temperature: 0.2
            )

            let chunk = DigestChunk(
                index: i,
                startMessageIndex: start,
                endMessageIndex: end,
                firstDate: slice.first!.date,
                lastDate: slice.last!.date,
                messageCount: slice.count,
                summary: summary.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            chunks.append(chunk)

            await onProgress(DigestProgress(
                completed: i + 1,
                total: totalChunks,
                latestChunkSummary: summary,
                stage: "Summarized chunk \(i + 1) of \(totalChunks)"
            ))
        }

        let digest = ConversationDigest(
            schemaVersion: ConversationDigest.currentSchemaVersion,
            chatID: chat.id,
            chatLabel: chat.label,
            participants: chat.participants.map { $0.display },
            lastMessageDate: chat.lastMessageDate,
            totalMessages: messages.count,
            chunkSize: chunkSize,
            model: digestModel,
            chunks: chunks,
            generatedAt: Date()
        )

        try? save(digest)
        return digest
    }

    static func cachedDigestsListing() -> [(url: URL, chatID: Int64, generatedAt: Date, totalMessages: Int, chunks: Int)] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return []
        }
        var out: [(URL, Int64, Date, Int, Int)] = []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for u in contents where u.pathExtension == "json" {
            if let data = try? Data(contentsOf: u),
               let d = try? decoder.decode(ConversationDigest.self, from: data) {
                out.append((u, d.chatID, d.generatedAt, d.totalMessages, d.chunks.count))
            }
        }
        return out.map { ($0.0, $0.1, $0.2, $0.3, $0.4) }
    }

    // MARK: - Helpers

    private static func renderSliceForPrompt(_ msgs: [Message], chat: Chat) -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        df.timeZone = TimeZone.current

        var lines: [String] = []
        for m in msgs {
            let who = m.isFromMe ? "Me" : (m.senderDisplay ?? m.senderIdentifier ?? "?")
            let ts = df.string(from: m.date)
            if m.associatedMessageType >= 2000 && m.associatedMessageType < 3000 {
                lines.append("\(ts)  \(who) [reacted]: \(m.text.isEmpty ? "(tapback)" : m.text)")
                continue
            }
            let body = m.text.isEmpty
                ? (m.attachments.isEmpty ? "" : "[attachment: \(m.attachments.joined(separator: ", "))]")
                : m.text
            if body.isEmpty { continue }
            lines.append("\(ts)  \(who): \(body)")
        }
        return lines.joined(separator: "\n")
    }

    private static let chunkSummarizerSystemPrompt = """
    You are processing one chronological slice of a much longer text message conversation. Your output will be combined with summaries of other slices so the user (who sent the messages marked "Me") can get a picture of the whole conversation.

    Output a dense, factual digest using exactly this structure:

    DATE RANGE: <first date> – <last date>
    THEMES: <3–6 recurring topics or concerns in this slice>
    TONE: <1–2 sentences on the emotional tenor and pace>
    KEY EVENTS: <bullet list of specific things that happened, each with a date>
    QUOTED MOMENTS: <5–10 direct quotes, each formatted as> "exact quote" — Speaker, YYYY-MM-DD
    DYNAMICS: <1–2 sentences on who's driving what in this slice — who initiates, who pushes back, who withdraws, who repairs>
    NOTABLE FOR LATER: <anything a reader asking about the whole conversation might later want to zoom in on from this window>

    Rules:
    - Be specific. Prefer concrete quotes over vague paraphrase.
    - Preserve tone — if a message is blunt or harsh, quote it as-is, don't soften it.
    - Don't moralize, don't diagnose, don't add caveats or preambles.
    - This digest gets concatenated with dozens of others — density matters more than polish.
    """

    private static func formatted(_ date: Date) -> String {
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df.string(from: date)
    }
}
