import CoreGraphics
import CryptoKit
import Foundation
import FoundationModels
import FoundationModelsUtilities
import ImageIO
import UniformTypeIdentifiers

/// Sends one Foundation Models generation to Anthropic's native Messages API.
///
/// This lives in the app rather than in the vendored utilities: it uses only
/// public Foundation Models API, and keeping it here leaves the vendored
/// Chat Completions client untouched.
///
/// Three wire rules shape the conversion, and each must keep holding:
/// - Thinking blocks are sent back unchanged with their `signature`. Foundation
///   Models stores the signature on `Transcript.Reasoning`, so a restored
///   session keeps it. Reasoning without a signature (written by another
///   model) is dropped, which the API also does with blocks it cannot read.
/// - History is append-only. Editing earlier turns invalidates signed
///   thinking, so Anthropic sessions keep completed tool exchanges (see
///   `ModelSessionFactory`) and this converter never rewrites older entries.
/// - No `temperature` or `top_p`: `anthropic-version` 2026-10-21 rejects them.
nonisolated struct AnthropicMessagesClient: Sendable {
    let modelName: String
    let baseURL: String
    let apiKey: String
    let sessionConfiguration: URLSessionConfiguration
    let reasoningStreamRelay: ReasoningStreamRelay?
    let reasoning: AnthropicReasoning

    /// Output budget when the session sets none. Streaming keeps a large
    /// value free of HTTP timeouts, and hitting the cap cuts a turn mid-thought.
    static let defaultMaxTokens = 64_000

    func respond(
        to request: LanguageModelExecutorGenerationRequest,
        streamingInto channel: LanguageModelExecutorGenerationChannel
    ) async throws {
        // Guided generation is declared unsupported for Anthropic records;
        // reaching here with a schema would silently drop the constraint.
        guard request.schema == nil else { throw AnthropicMessagesError.guidedGenerationUnsupported }
        guard let url = AnthropicAPI.endpoint("messages", baseURL: baseURL) else {
            throw AnthropicCatalogError.invalidURL(baseURL)
        }

        let body = try AnthropicMessagesRequest.body(
            model: modelName,
            maxTokens: request.generationOptions.maximumResponseTokens ?? Self.defaultMaxTokens,
            entries: Array(request.transcript),
            tools: request.enabledToolDefinitions,
            toolChoice: AnthropicMessagesRequest.toolChoice(
                for: request.generationOptions.toolCallingMode?.kind
            ),
            reasoning: reasoning
        )

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = body
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue(AnthropicAPI.version, forHTTPHeaderField: "anthropic-version")
        // Lets `thinking.block_binding` be sent; see `thinking(for:)`.
        urlRequest.setValue(AnthropicAPI.thinkingBindingBeta, forHTTPHeaderField: "anthropic-beta")

        let session = URLSession(configuration: sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(for: urlRequest)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            throw AnthropicMessagesError.http(
                status: http.statusCode,
                message: AnthropicStreamParser.errorMessage(in: data)
            )
        }

        var parser = AnthropicStreamParser()
        let sink = ChannelSink(channel: channel, relay: reasoningStreamRelay)
        for try await line in bytes.lines {
            for event in try parser.consume(line: line) {
                await sink.send(event)
            }
        }
        await sink.finish()
        AnthropicCacheUsageLog.append(
            model: modelName,
            prefixDigest: AnthropicCacheUsageLog.prefixDigest(ofBody: body),
            parser: parser
        )
        if let failure = parser.terminalError { throw failure }
    }
}

// MARK: - Request

/// The composer's reasoning choice in Messages API terms.
nonisolated enum AnthropicReasoning: Equatable, Sendable {
    /// Adaptive thinking at the model's default effort.
    case modelDefault
    /// Adaptive thinking at `output_config.effort`, spelled as the catalog does.
    case effort(String)
    /// Thinking off, in the request shape the model accepts.
    case off(RemoteThinkingOffMode)

    /// Maps the shared reasoning directive onto this API. Off falls back to
    /// the model default when the model cannot turn thinking off, so a stale
    /// Off preference never produces a rejected request. Token budgets are a
    /// llama-server contract and do not apply here.
    init(directive: RemoteReasoningRequestDirective?, offMode: RemoteThinkingOffMode?) {
        let wantsOff: Bool
        switch directive {
        case .effortLevel(let level) where level != RemoteReasoningConfiguration.serverLevelOff:
            self = .effort(level)
            return
        case .effortLevel, .disabled:
            wantsOff = true
        case .tokenBudget, nil:
            wantsOff = false
        }
        if wantsOff, let offMode, offMode != .unavailable {
            self = .off(offMode)
        } else {
            self = .modelDefault
        }
    }
}

/// Builds the JSON body. Pure, so tests can check the wire shape directly.
nonisolated enum AnthropicMessagesRequest {
    /// Prefix that marks a stored signature as a `redacted_thinking` payload,
    /// which has encrypted data and no readable text or signature of its own.
    static let redactedMarker = "redacted_thinking:"

    enum ToolChoice: String { case auto, none }

    /// Forced tool use (`any` / `tool`) returns a 400 on the current models,
    /// so a required call is sent as `auto`; the instructions already name it.
    static func toolChoice(for kind: GenerationOptions.ToolCallingMode.Kind?) -> ToolChoice {
        switch kind {
        case .disallowed: .none
        default: .auto
        }
    }

    static func body(
        model: String,
        maxTokens: Int,
        entries: [Transcript.Entry],
        tools: [Transcript.ToolDefinition],
        toolChoice: ToolChoice,
        reasoning: AnthropicReasoning = .modelDefault
    ) throws -> Data {
        let (system, messages) = try conversation(from: entries)
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "stream": true,
            "messages": messages,
            "thinking": thinking(for: reasoning),
            // One automatic breakpoint caches the stable prefix: tools,
            // system and earlier turns, which append-only history preserves.
            "cache_control": ["type": "ephemeral"],
        ]
        if case .effort(let level) = reasoning {
            body["output_config"] = ["effort": level]
        }
        if !system.isEmpty {
            body["system"] = system.map { ["type": "text", "text": $0] }
        }
        if !tools.isEmpty {
            body["tools"] = try tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": try JSONSerialization.jsonObject(
                        with: JSONEncoder().encode(tool.parameters)
                    ),
                ] as [String: Any]
            }
            body["tool_choice"] = ["type": toolChoice.rawValue]
        }
        // Sorted keys keep identical requests byte-identical, which the
        // prompt cache needs to match the prefix.
        return try JSONSerialization.data(
            withJSONObject: body,
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    /// The `thinking` object for a reasoning choice. Adaptive thinking shows
    /// summaries instead of the default empty text, so the reasoning view
    /// shows progress rather than a long silent pause. The off shapes take
    /// no other field and no effort: the API rejects both.
    ///
    /// A replayed thinking block is valid only while everything before it is
    /// byte-identical to when it was produced. TurboCode keeps history
    /// append-only, but a conversation can still change behind its blocks: a
    /// rebuild replaces images, an older build encoded something differently.
    /// `drop_block` makes the API drop the stale blocks (and every later one)
    /// for that request instead of failing it, so one such change does not end
    /// the conversation with the same 400 on every turn. It is accepted only
    /// with adaptive thinking; the off shapes stay append-only.
    static func thinking(for reasoning: AnthropicReasoning) -> [String: Any] {
        switch reasoning {
        case .modelDefault, .effort, .off(.unavailable):
            [
                "type": "adaptive",
                "display": "summarized",
                "block_binding": ["prefix_mismatch_behavior": "drop_block"],
            ]
        case .off(let mode):
            ["type": mode.rawValue]
        }
    }

    /// Splits the transcript into the system text and alternating messages.
    static func conversation(
        from entries: [Transcript.Entry]
    ) throws -> (system: [String], messages: [[String: Any]]) {
        var system: [String] = []
        var messages: [(role: String, content: [[String: Any]])] = []

        // Consecutive entries of one role become one message: an assistant
        // turn is thinking + text + tool_use blocks, and tool results plus a
        // prompt deferred past them form a single user message, results first.
        func append(_ role: String, _ blocks: [[String: Any]]) {
            guard !blocks.isEmpty else { return }
            if messages.last?.role == role {
                messages[messages.count - 1].content += blocks
            } else {
                messages.append((role, blocks))
            }
        }

        for entry in Transcript.deferringPromptsPastToolOutputs(entries) {
            switch entry {
            case .instructions(let instructions):
                let text = segmentsText(instructions.segments)
                if !text.isEmpty { system.append(text) }
            case .prompt(let prompt):
                append("user", try contentBlocks(prompt.segments))
            case .reasoning(let reasoning):
                append("assistant", thinkingBlock(reasoning).map { [$0] } ?? [])
            case .response(let response):
                append("assistant", try contentBlocks(response.segments))
            case .toolCalls(let calls):
                append("assistant", try calls.map { call in
                    [
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.toolName,
                        "input": try JSONSerialization.jsonObject(
                            with: Data(call.arguments.jsonString.utf8)
                        ),
                    ]
                })
            case .toolOutput(let output):
                append("user", [[
                    "type": "tool_result",
                    "tool_use_id": output.id,
                    "content": try contentBlocks(output.segments),
                ]])
            @unknown default:
                continue
            }
        }
        return (system, messages.map { ["role": $0.role, "content": $0.content] })
    }

    /// A stored reasoning entry as the block the API expects back, or nil
    /// when it carries no signature and so cannot be verified.
    static func thinkingBlock(_ reasoning: Transcript.Reasoning) -> [String: Any]? {
        guard let data = reasoning.signature,
              let signature = String(data: data, encoding: .utf8),
              !signature.isEmpty else { return nil }
        if signature.hasPrefix(redactedMarker) {
            return ["type": "redacted_thinking", "data": String(signature.dropFirst(redactedMarker.count))]
        }
        return ["type": "thinking", "thinking": segmentsText(reasoning.segments), "signature": signature]
    }

    private static func contentBlocks(_ segments: [Transcript.Segment]) throws -> [[String: Any]] {
        try segments.compactMap { segment in
            switch segment {
            case .text(let text):
                // The API rejects empty text blocks.
                return text.content.isEmpty ? nil : ["type": "text", "text": text.content]
            case .structure(let structure):
                return ["type": "text", "text": canonicalJSON(structure.content)]
            case .attachment(let attachment):
                switch attachment.content {
                case .image(let image):
                    return [
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": "image/jpeg",
                            "data": try jpegData(image.cgImage).base64EncodedString(),
                        ],
                    ]
                @unknown default:
                    throw AnthropicMessagesError.unsupportedContent
                }
            @unknown default:
                throw AnthropicMessagesError.unsupportedContent
            }
        }
    }

    private static func segmentsText(_ segments: [Transcript.Segment]) -> String {
        segments.compactMap { segment -> String? in
            switch segment {
            case .text(let text): text.content
            case .structure(let structure): canonicalJSON(structure.content)
            default: nil
            }
        }.joined(separator: "\n")
    }

    /// Structured content (a tool's output) as JSON with sorted keys. The
    /// live value keeps its properties in generation order, but one restored
    /// from a saved conversation does not, so `jsonString` alone could send
    /// different bytes for the same output after a relaunch and invalidate
    /// every thinking block that follows it.
    static func canonicalJSON(_ content: GeneratedContent) -> String {
        let json = content.jsonString
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]),
              let data = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
              ),
              let canonical = String(data: data, encoding: .utf8) else { return json }
        return canonical
    }

    private static func jpegData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil
        ) else { throw AnthropicMessagesError.unsupportedContent }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw AnthropicMessagesError.unsupportedContent }
        return data as Data
    }
}

// MARK: - Stream

/// What one Server-Sent Event means for the transcript, independent of the
/// Foundation Models channel so tests can read it.
nonisolated enum AnthropicStreamEvent: Equatable, Sendable {
    case reasoningText(block: Int, text: String)
    case reasoningSignature(block: Int, signature: String)
    case text(block: Int, text: String)
    case toolArguments(block: Int, id: String, name: String, delta: String)
    case usage(input: Int, cachedInput: Int, output: Int)
}

/// Turns the `data:` lines of a Messages stream into transcript events.
nonisolated struct AnthropicStreamParser {
    private var toolCalls: [Int: (id: String, name: String, sentArguments: Bool)] = [:]
    /// Input billed at the full rate, read from the cache, and written to
    /// it; the transcript gets their sum, the cache log each part.
    private(set) var uncachedInputTokens = 0
    private(set) var cacheReadTokens = 0
    private(set) var cacheCreationTokens = 0
    private(set) var outputTokens = 0
    private(set) var stopReason: String?
    /// Replayed thinking blocks the API dropped because the conversation
    /// before them changed; nonzero means history was edited somewhere.
    private(set) var droppedThinkingBlocks = 0
    private(set) var toolCallCount = 0
    /// Set by a stop reason or an `error` event. Read after the stream ends,
    /// so everything received before it still reaches the transcript.
    private(set) var terminalError: AnthropicMessagesError?

    mutating func consume(line: String) throws -> [AnthropicStreamEvent] {
        guard line.hasPrefix("data:") else { return [] }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        guard let data = payload.data(using: .utf8),
              let event = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = event["type"] as? String else { return [] }
        let index = event["index"] as? Int ?? 0

        switch type {
        case "message_start":
            let usage = (event["message"] as? [String: Any])?["usage"] as? [String: Any] ?? [:]
            uncachedInputTokens = usage["input_tokens"] as? Int ?? 0
            cacheReadTokens = usage["cache_read_input_tokens"] as? Int ?? 0
            cacheCreationTokens = usage["cache_creation_input_tokens"] as? Int ?? 0
            outputTokens = usage["output_tokens"] as? Int ?? 0
            let transformations = (event["message"] as? [String: Any])?["input_transformations"] as? [[String: Any]] ?? []
            droppedThinkingBlocks = transformations.filter { $0["type"] as? String == "thinking_dropped" }.count
            return []

        case "content_block_start":
            guard let block = event["content_block"] as? [String: Any] else { return [] }
            switch block["type"] as? String {
            case "tool_use":
                toolCalls[index] = (block["id"] as? String ?? "", block["name"] as? String ?? "", false)
                toolCallCount += 1
            case "redacted_thinking":
                // Encrypted reasoning arrives whole; keep it as a signature-only
                // entry so it is replayed exactly as received.
                let payload = block["data"] as? String ?? ""
                return [.reasoningSignature(
                    block: index,
                    signature: AnthropicMessagesRequest.redactedMarker + payload
                )]
            default:
                break
            }
            return []

        case "content_block_delta":
            guard let delta = event["delta"] as? [String: Any] else { return [] }
            switch delta["type"] as? String {
            case "text_delta":
                return [.text(block: index, text: delta["text"] as? String ?? "")]
            case "thinking_delta":
                return [.reasoningText(block: index, text: delta["thinking"] as? String ?? "")]
            case "signature_delta":
                return [.reasoningSignature(block: index, signature: delta["signature"] as? String ?? "")]
            case "input_json_delta":
                guard var call = toolCalls[index],
                      let fragment = delta["partial_json"] as? String, !fragment.isEmpty else { return [] }
                call.sentArguments = true
                toolCalls[index] = call
                return [.toolArguments(block: index, id: call.id, name: call.name, delta: fragment)]
            default:
                return []
            }

        case "content_block_stop":
            // A call without parameters streams no JSON; the session still
            // needs a valid object to decode the arguments.
            guard let call = toolCalls[index], !call.sentArguments else { return [] }
            toolCalls[index]?.sentArguments = true
            return [.toolArguments(block: index, id: call.id, name: call.name, delta: "{}")]

        case "message_delta":
            if let usage = event["usage"] as? [String: Any], let output = usage["output_tokens"] as? Int {
                outputTokens = output
            }
            stopReason = (event["delta"] as? [String: Any])?["stop_reason"] as? String
            terminalError = AnthropicMessagesError(stopReason: stopReason)
            return [.usage(
                input: uncachedInputTokens + cacheReadTokens + cacheCreationTokens,
                cachedInput: cacheReadTokens,
                output: outputTokens
            )]

        case "error":
            let error = event["error"] as? [String: Any]
            terminalError = .streamError(error?["message"] as? String ?? "Anthropic stream failed.")
            return []

        default:
            // `ping` and `message_stop` carry nothing for the transcript.
            return []
        }
    }

    /// The `error.message` of an API error body, when it has one.
    static func errorMessage(in data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["error"] as? [String: Any])?["message"] as? String
    }
}

/// Forwards parsed events into the Foundation Models channel.
///
/// Each content block gets its own entry ID, so two thinking blocks stay two
/// reasoning entries, each with its own signature, in the order they came.
private actor ChannelSink {
    let channel: LanguageModelExecutorGenerationChannel
    let relay: ReasoningStreamRelay?
    private var entryIDs: [Int: String] = [:]
    private let toolCallsEntryID = UUID().uuidString
    private let toolCallStreamID = UUID()
    private var sawToolCall = false
    private var lastResponseEntryID: String?

    init(channel: LanguageModelExecutorGenerationChannel, relay: ReasoningStreamRelay?) {
        self.channel = channel
        self.relay = relay
    }

    private func entryID(for block: Int) -> String {
        if let id = entryIDs[block] { return id }
        let id = UUID().uuidString
        entryIDs[block] = id
        return id
    }

    func send(_ event: AnthropicStreamEvent) async {
        switch event {
        case .reasoningText(let block, let text):
            await relay?.publish(text)
            await channel.send(.reasoning(entryID: entryID(for: block), action: .appendText(text, tokenCount: 1)))
        case .reasoningSignature(let block, let signature):
            await channel.send(.reasoning(
                entryID: entryID(for: block),
                action: .updateSignature(Data(signature.utf8), tokenCount: 0)
            ))
        case .text(let block, let text):
            let id = entryID(for: block)
            lastResponseEntryID = id
            await channel.send(.response(entryID: id, action: .appendText(text, tokenCount: 1)))
        case .toolArguments(let block, let id, let name, let delta):
            sawToolCall = true
            await relay?.publishToolCall(
                streamID: toolCallStreamID, index: block, id: id, name: name, argumentsDelta: delta
            )
            await channel.send(.toolCalls(
                entryID: toolCallsEntryID,
                action: .toolCall(id: id, name: name, action: .appendArguments(delta, tokenCount: 1))
            ))
        case .usage(let input, let cached, let output):
            // Usage rides on an entry this turn already produced, so it never
            // creates an empty response of its own.
            let inputUsage = LanguageModelExecutorGenerationChannel.Usage.Input(
                totalTokenCount: input, cachedTokenCount: cached
            )
            let outputUsage = LanguageModelExecutorGenerationChannel.Usage.Output(
                totalTokenCount: output, reasoningTokenCount: 0
            )
            if sawToolCall {
                await channel.send(.toolCalls(
                    entryID: toolCallsEntryID,
                    action: .updateUsage(input: inputUsage, output: outputUsage)
                ))
            } else if let id = lastResponseEntryID {
                await channel.send(.response(
                    entryID: id,
                    action: .updateUsage(input: inputUsage, output: outputUsage)
                ))
            }
        }
    }

    func finish() async {
        await relay?.finishToolCalls(streamID: toolCallStreamID)
    }
}

// MARK: - Cache diagnostics

/// Debug-only record of how much of each request the prompt cache served,
/// next to DeepSeek's log in `~/.turbocode/diagnostics`.
///
/// Append-only history should make `cacheReadTokens` grow turn after turn.
/// When it drops to zero, compare `prefixDigest`: it hashes the tools and
/// system text, the part of the prefix most likely to change silently (a
/// date in the prompt, a reordered tool list). Only token counts and a hash
/// are written; no message text leaves the request.
nonisolated enum AnthropicCacheUsageLog {
    static let fileName = "anthropic-cache-usage.jsonl"

    static func prefixDigest(ofBody body: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return "" }
        let prefix = ["system": object["system"] ?? NSNull(), "tools": object["tools"] ?? NSNull()]
        guard let data = try? JSONSerialization.data(withJSONObject: prefix, options: [.sortedKeys]) else { return "" }
        return SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func record(model: String, prefixDigest: String, parser: AnthropicStreamParser) -> [String: Any] {
        [
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "model": model,
            "prefixDigest": prefixDigest,
            "inputTokens": parser.uncachedInputTokens,
            "cacheReadTokens": parser.cacheReadTokens,
            "cacheCreationTokens": parser.cacheCreationTokens,
            "outputTokens": parser.outputTokens,
            "toolCallCount": parser.toolCallCount,
            "stopReason": parser.stopReason ?? "",
            "droppedThinkingBlocks": parser.droppedThinkingBlocks,
        ]
    }

    static func append(model: String, prefixDigest: String, parser: AnthropicStreamParser) {
#if DEBUG
        guard var data = try? JSONSerialization.data(
            withJSONObject: record(model: model, prefixDigest: prefixDigest, parser: parser),
            options: [.sortedKeys]
        ) else { return }
        data.append(0x0A)
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".turbocode/diagnostics", isDirectory: true)
        let url = directory.appendingPathComponent(fileName)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Best-effort diagnostics: a log that cannot be written must never
        // interrupt a model response.
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
#endif
    }
}

// MARK: - Errors

nonisolated enum AnthropicMessagesError: LocalizedError, Equatable {
    case http(status: Int, message: String?)
    case streamError(String)
    case refusal
    case maxTokens
    case contextWindowExceeded
    case guidedGenerationUnsupported
    case unsupportedContent

    /// Maps a stop reason to an error, or nil for a normal end of turn.
    init?(stopReason: String?) {
        switch stopReason {
        case "refusal": self = .refusal
        case "max_tokens": self = .maxTokens
        case "model_context_window_exceeded": self = .contextWindowExceeded
        default: return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .http(401, _): "Anthropic rejected the API key."
        case .http(429, let message): "Anthropic rate limit reached" + (message.map { ": \($0)" } ?? ".")
        case .http(let status, let message): "Anthropic answered \(status)" + (message.map { ": \($0)" } ?? ".")
        case .streamError(let message): "Anthropic stream failed: \(message)"
        case .refusal: "The model declined to answer this request."
        case .maxTokens: "The response reached the output token limit before it finished."
        case .contextWindowExceeded: "The conversation is longer than the model's context window."
        case .guidedGenerationUnsupported: "Anthropic models do not support guided generation here."
        case .unsupportedContent: "This message contains content Anthropic models cannot receive."
        }
    }
}
