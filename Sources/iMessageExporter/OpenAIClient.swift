import Foundation

/// Minimal OpenAI Chat Completions client with streaming support.
/// No dependencies — just URLSession + SSE parsing.
struct OpenAIClient {

    let apiKey: String
    let baseURL: URL
    let session: URLSession

    init(apiKey: String, baseURL: URL = URL(string: "https://api.openai.com/v1")!) {
        self.apiKey = apiKey
        self.baseURL = baseURL
        // Long timeouts — streaming can run for a while.
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 600
        cfg.waitsForConnectivity = true
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Models

    struct ChatMessage: Codable, Hashable {
        let role: String   // "system" | "user" | "assistant"
        let content: String
    }

    struct ChatRequest: Encodable {
        let model: String
        let messages: [ChatMessage]
        let stream: Bool
        let temperature: Double?
        let max_tokens: Int?
    }

    // MARK: - Streaming

    /// Streams assistant text deltas as they arrive.
    /// Throws on network/HTTP errors. Yields the accumulated full text is up to the caller.
    func streamChatCompletion(
        model: String,
        messages: [ChatMessage],
        temperature: Double = 0.7,
        maxTokens: Int? = nil
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let req = try buildRequest(
                        model: model,
                        messages: messages,
                        stream: true,
                        temperature: temperature,
                        maxTokens: maxTokens
                    )

                    let (bytes, response) = try await session.bytes(for: req)
                    guard let http = response as? HTTPURLResponse else {
                        throw OpenAIError.transport("No HTTPURLResponse")
                    }
                    if http.statusCode >= 400 {
                        // Try to drain body as text for a useful error message.
                        var errBody = ""
                        for try await line in bytes.lines {
                            errBody += line + "\n"
                            if errBody.count > 4096 { break }
                        }
                        throw OpenAIError.http(status: http.statusCode, body: errBody)
                    }

                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard line.hasPrefix("data: ") else { continue }
                        let payload = String(line.dropFirst(6))
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8) else { continue }
                        if let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data),
                           let delta = chunk.choices.first?.delta.content, !delta.isEmpty {
                            continuation.yield(delta)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Non-streaming fallback. Returns the full assistant message.
    func chatCompletion(
        model: String,
        messages: [ChatMessage],
        temperature: Double = 0.7,
        maxTokens: Int? = nil
    ) async throws -> String {
        let req = try buildRequest(
            model: model,
            messages: messages,
            stream: false,
            temperature: temperature,
            maxTokens: maxTokens
        )
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw OpenAIError.transport("No HTTPURLResponse")
        }
        if http.statusCode >= 400 {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw OpenAIError.http(status: http.statusCode, body: body)
        }
        let decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
        return decoded.choices.first?.message.content ?? ""
    }

    // MARK: - Internals

    private func buildRequest(
        model: String,
        messages: [ChatMessage],
        stream: Bool,
        temperature: Double,
        maxTokens: Int?
    ) throws -> URLRequest {
        let url = baseURL.appendingPathComponent("chat/completions")
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let body = ChatRequest(
            model: model,
            messages: messages,
            stream: stream,
            temperature: temperature,
            max_tokens: maxTokens
        )
        req.httpBody = try JSONEncoder().encode(body)
        return req
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
            }
            let delta: Delta
            let finish_reason: String?
        }
        let choices: [Choice]
    }

    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            let message: ChatMessage
            let finish_reason: String?
        }
        let choices: [Choice]
    }
}

enum OpenAIError: LocalizedError {
    case transport(String)
    case http(status: Int, body: String)

    var errorDescription: String? {
        switch self {
        case .transport(let msg): return "Network error: \(msg)"
        case .http(let status, let body):
            // Try to extract OpenAI's nested error.message
            if let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? [String: Any],
               let msg = err["message"] as? String {
                return "OpenAI \(status): \(msg)"
            }
            return "OpenAI HTTP \(status): \(body.prefix(300))"
        }
    }
}
