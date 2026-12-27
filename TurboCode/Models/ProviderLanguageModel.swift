import Foundation
import FoundationModels
import FoundationModelsUtilities

struct ProviderLanguageModel: LanguageModel {
    let configuration: RemoteModelConfig
    /// Session-owned transport relay used only by the active Llama session.
    let reasoningStreamRelay: ReasoningStreamRelay?
    /// Keeps only the Keychain account reference in the session. The secret is
    /// resolved when a request is sent so app startup never touches Keychain.
    let credential: String?
    /// Exact product level retained alongside the model because Foundation
    /// Models collapses High and X-High to the same native context option.
    let reasoningEffort: ReasoningEffort?

    init(
        configuration: RemoteModelConfig,
        credential: String? = nil,
        reasoningStreamRelay: ReasoningStreamRelay? = nil,
        reasoningEffort: ReasoningEffort? = nil
    ) {
        self.configuration = configuration
        self.credential = credential ?? configuration.credential
        self.reasoningStreamRelay = reasoningStreamRelay
        self.reasoningEffort = reasoningEffort
    }

    var capabilities: LanguageModelCapabilities {
        var capabilities: [LanguageModelCapabilities.Capability] = [.toolCalling]
        // An unset value stays declared: whether llama-server accepts images is
        // only known from an async probe, which this synchronous property cannot
        // run. Composer admission (`ModelVisionSupport`) is the real gate.
        if configuration.supportsVision != false { capabilities.append(.vision) }
        if configuration.supportsReasoning { capabilities.append(.reasoning) }
        if configuration.supportsGuidedGeneration { capabilities.append(.guidedGeneration) }
        return LanguageModelCapabilities(capabilities)
    }

    var executorConfiguration: Executor.Configuration {
        Executor.Configuration(
            model: configuration,
            credential: credential,
            reasoningEffort: reasoningEffort
        )
    }

    struct Executor: LanguageModelExecutor {
        typealias Model = ProviderLanguageModel
        let configuration: Configuration

        init(configuration: Configuration) {
            self.configuration = configuration
        }

        struct Configuration: Hashable, Sendable {
            let model: RemoteModelConfig
            let credential: String?
            let reasoningEffort: ReasoningEffort?
        }

        func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model: ProviderLanguageModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            guard let url = URL(string: configuration.model.url) else {
                throw ProviderModelError.invalidURL(configuration.model.url)
            }
            // Anthropic speaks the Messages API, not Chat Completions, and
            // authenticates with `x-api-key` instead of a Bearer token.
            if configuration.model.provider == .anthropic {
                guard let apiKey = configuration.credential.flatMap(CredentialStore.value(for:)),
                      !apiKey.isEmpty else {
                    throw ProviderModelError.missingCredential("Anthropic")
                }
                try await AnthropicMessagesClient(
                    modelName: configuration.model.modelName,
                    baseURL: configuration.model.url,
                    apiKey: apiKey,
                    sessionConfiguration: ModelRequestTransport.sessionConfiguration(),
                    reasoningStreamRelay: model.reasoningStreamRelay,
                    reasoning: AnthropicReasoning(
                        directive: configuration.model.reasoningConfiguration
                            .requestDirective(for: configuration.reasoningEffort),
                        offMode: configuration.model.reasoningConfiguration.thinkingOffMode
                    )
                ).respond(to: request, streamingInto: channel)
                return
            }

            var headers: [String: String] = [:]
            // Provider authentication is intentionally request-scoped. This
            // keeps constructing/restoring an idle session free of Keychain
            // access while preserving authentication for an actual turn.
            if let apiKey = configuration.credential
                .flatMap(CredentialStore.value(for:)),
               !apiKey.isEmpty {
                headers["Authorization"] = "Bearer \(apiKey)"
            }

            let sessionConfiguration = ModelRequestTransport.sessionConfiguration()
            if configuration.model.reasoningTransport == .deepseekThinking {
                headers[DeepSeekRequestAdapter.adapterHeader] = "deepseek"
                headers[DeepSeekRequestAdapter.reasoningHeader] = reasoningEffort(
                    request.contextOptions.reasoningLevel
                )
                sessionConfiguration.protocolClasses = [DeepSeekRequestAdapter.self]
            } else if let directive = configuration.model.reasoningConfiguration
                .requestDirective(for: configuration.reasoningEffort) {
                headers[RemoteReasoningRequestAdapter.adapterHeader] = "token-budget"
                headers[RemoteReasoningRequestAdapter.directiveHeader] = switch directive {
                case .disabled: "disabled"
                case .tokenBudget(let tokens): String(tokens)
                case .effortLevel(let level):
                    RemoteReasoningRequestAdapter.effortPrefix + level
                }
                headers[RemoteReasoningRequestAdapter.formatHeader] =
                    configuration.model.reasoningConfiguration.requestFormat?.rawValue
                sessionConfiguration.protocolClasses = [RemoteReasoningRequestAdapter.self]
            }

            let baseModel = ChatCompletionsLanguageModel(
                name: configuration.model.modelName,
                url: url,
                additionalHeaders: headers,
                supportsGuidedGeneration: configuration.model.supportsGuidedGeneration,
                reasoningStreamRelay: model.reasoningStreamRelay,
                urlSessionConfiguration: sessionConfiguration
            )
            let executor = ChatCompletionsLanguageModel.Executor(
                configuration: baseModel.executorConfiguration
            )
            do {
                try await executor.respond(to: request, model: baseModel, streamingInto: channel)
            } catch {
                // The raw HTTP body does not say what to do about `fm serve`.
                guard configuration.model.role == .pcc,
                      let failure = PCCRequestError(error) else { throw error }
                throw failure
            }
        }

        private func reasoningEffort(_ level: ContextOptions.ReasoningLevel?) -> String {
            switch level {
            case .light: "low"
            case .moderate: "medium"
            case .deep: "high"
            case .custom(let value): value
            case nil: "disabled"
            @unknown default: "medium"
            }
        }
    }
}

/// Transport settings shared by every request sent to a language model.
///
/// A model can legitimately stay silent for minutes: `llama-server` may send no
/// bytes while it processes a prompt, and slow local models make that wait
/// longer than the 60-second `URLSession` default. That silence is normal work,
/// not a network failure, so the application applies no time limit of its own.
/// Real connection failures still surface as errors, and the user ends a slow
/// request with Stop, which cancels the task and closes the connection.
///
/// The tradeoff is deliberate: a host that disappears without closing the
/// connection leaves the request waiting until the user presses Stop.
nonisolated enum ModelRequestTransport {
    /// Returns a new configuration with both `URLSession` time limits disabled.
    ///
    /// Forwarding `URLProtocol` adapters own a second session, and each session
    /// enforces its own limit. The outer session and the adapter's inner session
    /// must both use this configuration, or the 60-second default still applies.
    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = .infinity
        configuration.timeoutIntervalForResource = .infinity
        return configuration
    }
}

/// Failures of the experimental PCC route that the user can act on.
///
/// Apple's `fm serve` refuses PCC outside its Terminal app and enforces a
/// daily limit whose size it does not publish. Any other error, a cancelled
/// request included, is left as it is.
nonisolated enum PCCRequestError: LocalizedError, Equatable {
    case serverNotRunning
    case unavailable
    case dailyLimitReached

    init?(_ error: any Error) {
        switch error {
        case let error as URLError
            where error.code == .cannotConnectToHost || error.code == .networkConnectionLost:
            self = .serverNotRunning
        case ChatCompletionsLanguageModel.RequestError.httpError(statusCode: 429, data: _):
            self = .dailyLimitReached
        case ChatCompletionsLanguageModel.RequestError.httpError(statusCode: 503, data: _):
            self = .unavailable
        // Once the stream has started, the status arrives as the error's code.
        case let error as ChatCompletionsLanguageModel.APIError where error.code == "429":
            self = .dailyLimitReached
        case let error as ChatCompletionsLanguageModel.APIError where error.code == "503":
            self = .unavailable
        default:
            return nil
        }
    }

    var errorDescription: String? {
        switch self {
        case .serverNotRunning:
            "Apple PCC is not reachable. Run `fm serve` in Apple's Terminal app and keep it open."
        case .unavailable:
            "Apple PCC is not available. Check that `fm serve` was started in Apple's Terminal app, not in another terminal."
        case .dailyLimitReached:
            "Apple PCC refused the request because its usage limit was reached. Try again later or choose another model."
        }
    }
}

private enum ProviderModelError: LocalizedError {
    case invalidURL(String)
    case missingCredential(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let value): "Invalid model URL: \(value)"
        case .missingCredential(let name): "No \(name) API key is stored. Add it in Settings > Providers."
        }
    }
}

nonisolated final class DeepSeekRequestAdapter: URLProtocol, URLSessionDataDelegate, @unchecked Sendable {
    static let adapterHeader = "X-TurboCode-Provider-Adapter"
    static let reasoningHeader = "X-TurboCode-Reasoning-Effort"
    private static let handledKey = "TurboCodeDeepSeekRequestHandled"

    private var dataTask: URLSessionDataTask?
    private var session: URLSession?
    private var streamBuffer = Data()
    private var capturedReasoning = ""
    private var capturedToolCalls: [Int: CapturedDeepSeekToolCall] = [:]
    private var promptCacheHitTokens: Int?
    private var promptCacheMissTokens: Int?
    private var promptTokens: Int?

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: adapterHeader) == "deepseek"
            && URLProtocol.property(forKey: handledKey, in: request) == nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let mutable = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        let effort = mutable.value(forHTTPHeaderField: Self.reasoningHeader) ?? "disabled"
        mutable.setValue(nil, forHTTPHeaderField: Self.adapterHeader)
        mutable.setValue(nil, forHTTPHeaderField: Self.reasoningHeader)
        Self.adaptBody(of: mutable, effort: effort)
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: mutable)

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(
            configuration: ModelRequestTransport.sessionConfiguration(),
            delegate: self,
            delegateQueue: queue
        )
        self.session = session
        dataTask = session.dataTask(with: mutable as URLRequest)
        dataTask?.resume()
    }

    override func stopLoading() {
        dataTask?.cancel()
        session?.invalidateAndCancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        streamBuffer.append(data)
        flushCompleteLines()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if !streamBuffer.isEmpty {
            captureResponseMetadata(in: streamBuffer)
            client?.urlProtocol(self, didLoad: Self.adaptUsage(in: streamBuffer))
            streamBuffer.removeAll(keepingCapacity: false)
        }
        DeepSeekToolCallRegistry.shared.store(
            Array(capturedToolCalls.values),
            reasoning: capturedReasoning
        )
        Self.appendDebugCacheUsage(
            hitTokens: promptCacheHitTokens,
            missTokens: promptCacheMissTokens,
            promptTokens: promptTokens,
            toolCallCount: capturedToolCalls.count,
            failed: error != nil
        )
        if let error {
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            client?.urlProtocolDidFinishLoading(self)
        }
        session.finishTasksAndInvalidate()
    }

    private func flushCompleteLines() {
        while let newline = streamBuffer.firstIndex(of: 0x0A) {
            let line = Data(streamBuffer[..<newline])
            streamBuffer.removeSubrange(...newline)
            captureResponseMetadata(in: line)
            var output = Self.adaptUsage(in: line)
            output.append(0x0A)
            client?.urlProtocol(self, didLoad: output)
        }
    }

    private static func adaptBody(of request: NSMutableURLRequest, effort: String) {
        guard let body = requestBody(from: request),
              var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            writeDebugWireSummary(error: "Request body unavailable")
            return
        }

        if effort == "disabled" {
            object["thinking"] = ["type": "disabled"]
            object.removeValue(forKey: "reasoning_effort")
        } else {
            object["thinking"] = ["type": "enabled"]
            object["reasoning_effort"] = effort
            object.removeValue(forKey: "temperature")
            object.removeValue(forKey: "top_p")
            object.removeValue(forKey: "presence_penalty")
            object.removeValue(forKey: "frequency_penalty")
            object.removeValue(forKey: "tool_choice")
            normalizeThinkingToolMessages(in: &object)
            restoreMissingToolCallMessages(in: &object)
            // Restoration happens after the generic transcript has been
            // normalized because it repairs orphan tool outputs using the
            // streamed DeepSeek metadata. The restored assistant tool-call
            // message can itself sit after a separate Foundation Models
            // response fragment, so fold the transcript once more.
            normalizeThinkingToolMessages(in: &object)
        }
        stabilizeCachePrefix(in: &object)
        writeDebugWireSummary(object: object)
        request.httpBodyStream = nil
        // DeepSeek matches cache entries from token zero. Recursively sorting
        // object keys keeps equivalent generated schemas byte-stable instead
        // of relying on Dictionary/JSONEncoder iteration order.
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys]
        )
    }

    private static func requestBody(from request: NSMutableURLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }

        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data.isEmpty ? nil : data
    }

    static func normalizeThinkingToolMessages(in object: inout [String: Any]) {
        guard var messages = object["messages"] as? [[String: Any]] else { return }
        var index = 0
        while index < messages.count {
            guard messages[index]["role"] as? String == "assistant",
                  let toolCalls = messages[index]["tool_calls"] as? [[String: Any]],
                  !toolCalls.isEmpty else {
                index += 1
                continue
            }

            // Foundation Models records visible response text, reasoning, and
            // tool calls as separate transcript entries. DeepSeek emits and
            // expects those values as fields of one assistant message. Replay
            // that original shape so the output-boundary cache prefix remains
            // reusable by the next tool sub-request.
            var fragmentStart = index
            while fragmentStart > 0,
                  messages[fragmentStart - 1]["role"] as? String == "assistant",
                  (messages[fragmentStart - 1]["tool_calls"] as? [[String: Any]])?.isEmpty
                    != false {
                fragmentStart -= 1
            }
            if fragmentStart < index {
                let fragments = messages[fragmentStart...index]
                var merged = messages[index]
                let content = fragments.compactMap { $0["content"] as? String }.joined()
                let reasoning = fragments.compactMap {
                    $0["reasoning_content"] as? String
                }.joined()
                if fragments.contains(where: { $0["content"] is String }) {
                    merged["content"] = content
                }
                if !reasoning.isEmpty {
                    merged["reasoning_content"] = reasoning
                }
                messages.replaceSubrange(fragmentStart...index, with: [merged])
                index = fragmentStart
            }

            // DeepSeek V4 requires an explicit, non-null content value on the
            // assistant message that owns tool calls. The generic OpenAI
            // encoder omits it when the assistant emitted no visible text.
            if messages[index]["content"] == nil || messages[index]["content"] is NSNull {
                messages[index]["content"] = ""
            }

            var outputStart = index + 1
            while outputStart < messages.count,
                  messages[outputStart]["role"] as? String == "assistant",
                  (messages[outputStart]["tool_calls"] as? [[String: Any]])?.isEmpty != false {
                outputStart += 1
            }
            if outputStart > index + 1,
               outputStart < messages.count,
               messages[outputStart]["role"] as? String == "tool" {
                let toolCallMessage = messages.remove(at: index)
                outputStart -= 1
                messages.insert(toolCallMessage, at: outputStart)
                index = outputStart
            }

            var endOfOutputs = index + 1
            while endOfOutputs < messages.count,
                  messages[endOfOutputs]["role"] as? String == "tool" {
                endOfOutputs += 1
            }
            let outputs = Array(messages[(index + 1)..<endOfOutputs])
            guard !outputs.isEmpty else {
#if DEBUG
                print("[DeepSeek] Dropping an incomplete historical tool-call message")
#endif
                messages.remove(at: index)
                continue
            }

            var unusedCalls = toolCalls
            var retainedCalls: [[String: Any]] = []
            var normalizedOutputs: [[String: Any]] = []
            for var output in outputs {
                let outputID = output["tool_call_id"] as? String
                let matchingIndex = outputID.flatMap { id in
                    unusedCalls.firstIndex(where: { $0["id"] as? String == id })
                }
                guard let callIndex = matchingIndex ?? unusedCalls.indices.first else { break }
                let call = unusedCalls.remove(at: callIndex)
                guard let callID = call["id"] as? String else { continue }
                output["tool_call_id"] = callID
                retainedCalls.append(call)
                normalizedOutputs.append(output)
            }

            guard !retainedCalls.isEmpty else {
                messages.removeSubrange(index..<endOfOutputs)
                continue
            }
            messages[index]["tool_calls"] = retainedCalls
            messages.replaceSubrange(
                (index + 1)..<endOfOutputs,
                with: normalizedOutputs
            )
#if DEBUG
            if retainedCalls.count != toolCalls.count || normalizedOutputs.count != outputs.count {
                print(
                    "[DeepSeek] Normalized tool exchange: "
                        + "\(toolCalls.count) calls, \(outputs.count) outputs -> "
                        + "\(retainedCalls.count) complete pairs"
                )
            }
#endif
            index += 1 + normalizedOutputs.count
        }

        // Foundation Models also persists a tool-free DeepSeek response as
        // adjacent reasoning and visible-content assistant entries. DeepSeek
        // emitted those fields in one assistant message, and its output-boundary
        // cache can only be reused when the next request replays that shape.
        // Tool-call groups are already reconstructed above and must remain
        // separate from their tool outputs, so only fold tool-free runs here.
        mergeToolFreeAssistantFragments(in: &messages)
        object["messages"] = messages
    }

    static func stabilizeCachePrefix(in object: inout [String: Any]) {
        guard var tools = object["tools"] as? [[String: Any]] else { return }
        // Tool order is semantically irrelevant to the API but participates in
        // DeepSeek's leading prompt. Foundation Models can rebuild the array as
        // capabilities are resolved, so use the function name as its transport
        // contract while leaving message and tool-call order untouched.
        tools.sort { lhs, rhs in
            let left = (lhs["function"] as? [String: Any])?["name"] as? String ?? ""
            let right = (rhs["function"] as? [String: Any])?["name"] as? String ?? ""
            return left.localizedStandardCompare(right) == .orderedAscending
        }
        object["tools"] = tools
    }

    private static func mergeToolFreeAssistantFragments(
        in messages: inout [[String: Any]]
    ) {
        var start = 0
        while start < messages.count {
            guard messages[start]["role"] as? String == "assistant" else {
                start += 1
                continue
            }

            var end = start + 1
            while end < messages.count,
                  messages[end]["role"] as? String == "assistant" {
                end += 1
            }
            let fragments = messages[start..<end]
            guard fragments.count > 1,
                  fragments.allSatisfy({ message in
                      (message["tool_calls"] as? [[String: Any]])?.isEmpty != false
                  }) else {
                start = end
                continue
            }

            var merged = messages[start]
            let content = fragments.compactMap { $0["content"] as? String }.joined()
            let reasoning = fragments.compactMap {
                $0["reasoning_content"] as? String
            }.joined()
            if fragments.contains(where: { $0["content"] is String }) {
                merged["content"] = content
            }
            if !reasoning.isEmpty {
                merged["reasoning_content"] = reasoning
            }
            messages.replaceSubrange(start..<end, with: [merged])
            start += 1
        }
    }

    private static func restoreMissingToolCallMessages(in object: inout [String: Any]) {
        guard var messages = object["messages"] as? [[String: Any]] else { return }
        var index = 0
        while index < messages.count {
            guard messages[index]["role"] as? String == "tool" else {
                index += 1
                continue
            }

            let groupStart = index
            var groupEnd = index
            while groupEnd < messages.count,
                  messages[groupEnd]["role"] as? String == "tool" {
                groupEnd += 1
            }
            let outputIDs = messages[groupStart..<groupEnd].compactMap {
                $0["tool_call_id"] as? String
            }
            let previousCalls = groupStart > 0
                ? messages[groupStart - 1]["tool_calls"] as? [[String: Any]]
                : nil
            let previousIDs = Set(previousCalls?.compactMap { $0["id"] as? String } ?? [])
            guard !outputIDs.allSatisfy(previousIDs.contains) else {
                index = groupEnd
                continue
            }

            let captured = outputIDs.compactMap(DeepSeekToolCallRegistry.shared.value(for:))
            guard captured.count == outputIDs.count else {
#if DEBUG
                print("[DeepSeek] Missing captured metadata for orphan tool outputs: \(outputIDs)")
#endif
                index = groupEnd
                continue
            }
            let reasoning = captured.lazy.map(\.reasoning).first(where: { !$0.isEmpty })
            var assistant: [String: Any] = [
                "role": "assistant",
                "content": "",
                "tool_calls": captured.map { call in
                    [
                        "id": call.id,
                        "type": "function",
                        "function": ["name": call.name, "arguments": call.arguments]
                    ] as [String: Any]
                }
            ]
            if let reasoning { assistant["reasoning_content"] = reasoning }
            messages.insert(assistant, at: groupStart)
#if DEBUG
            print("[DeepSeek] Restored \(captured.count) missing tool-call message(s)")
#endif
            index = groupEnd + 1
        }
        object["messages"] = messages
    }

    private func captureResponseMetadata(in line: Data) {
        guard let string = String(data: line, encoding: .utf8) else { return }
        let clean = string.hasSuffix("\r") ? String(string.dropLast()) : string
        guard clean.hasPrefix("data: "), clean != "data: [DONE]",
              let data = String(clean.dropFirst(6)).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if let usage = object["usage"] as? [String: Any] {
            promptCacheHitTokens = (usage["prompt_cache_hit_tokens"] as? NSNumber)?.intValue
            promptCacheMissTokens = (usage["prompt_cache_miss_tokens"] as? NSNumber)?.intValue
            promptTokens = (usage["prompt_tokens"] as? NSNumber)?.intValue
        }
        guard
              let choice = (object["choices"] as? [[String: Any]])?.first,
              let delta = choice["delta"] as? [String: Any] else { return }

        if let reasoning = delta["reasoning_content"] as? String {
            capturedReasoning += reasoning
        }
        for item in delta["tool_calls"] as? [[String: Any]] ?? [] {
            guard let index = item["index"] as? Int else { continue }
            var call = capturedToolCalls[index] ?? CapturedDeepSeekToolCall()
            call.id += item["id"] as? String ?? ""
            if let function = item["function"] as? [String: Any] {
                call.name += function["name"] as? String ?? ""
                call.arguments += function["arguments"] as? String ?? ""
            }
            capturedToolCalls[index] = call
        }
    }

    private static func writeDebugWireSummary(
        object: [String: Any]? = nil,
        error: String? = nil
    ) {
#if DEBUG
        var summary: [String: Any] = ["createdAt": ISO8601DateFormatter().string(from: Date())]
        if let error { summary["error"] = error }
        if let object {
            summary["model"] = object["model"]
            summary["thinking"] = object["thinking"]
            summary["hasToolChoice"] = object["tool_choice"] != nil
            summary["messages"] = (object["messages"] as? [[String: Any]] ?? []).map { message in
                let calls = message["tool_calls"] as? [[String: Any]] ?? []
                return [
                    "role": message["role"] as? String ?? "unknown",
                    "toolCallIDs": calls.compactMap { $0["id"] as? String },
                    "toolOutputID": message["tool_call_id"] as? String ?? "",
                    "hasContent": message["content"] != nil && !(message["content"] is NSNull),
                    "hasReasoning": message["reasoning_content"] != nil
                        && !(message["reasoning_content"] is NSNull)
                ] as [String: Any]
            }
        }
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".turbocode/diagnostics", isDirectory: true)
        let url = directory.appendingPathComponent("deepseek-wire-summary.json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(
            withJSONObject: summary,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: url, options: .atomic)
        }
#endif
    }

    private static func appendDebugCacheUsage(
        hitTokens: Int?,
        missTokens: Int?,
        promptTokens: Int?,
        toolCallCount: Int,
        failed: Bool
    ) {
#if DEBUG
        guard hitTokens != nil || missTokens != nil else { return }
        let record: [String: Any] = [
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            // Version the intentionally changed system-prompt prefix so cache
            // comparisons never mix the previous and unified prompt contracts.
            "profileVersion": "premium-deepseek-cache-v12",
            "promptCacheHitTokens": hitTokens ?? 0,
            "promptCacheMissTokens": missTokens ?? 0,
            "promptTokens": promptTokens ?? 0,
            "toolCallCount": toolCallCount,
            "failed": failed
        ]
        guard var data = try? JSONSerialization.data(withJSONObject: record) else { return }
        data.append(0x0A)
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".turbocode/diagnostics", isDirectory: true)
        let url = directory.appendingPathComponent("deepseek-cache-usage.jsonl")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            // Cache telemetry is best-effort diagnostics and must never
            // interrupt a model response when the log cannot be appended.
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
#endif
    }

    private static func adaptUsage(in line: Data) -> Data {
        guard let string = String(data: line, encoding: .utf8) else { return line }
        let carriageReturn = string.hasSuffix("\r")
        let clean = carriageReturn ? String(string.dropLast()) : string
        guard clean.hasPrefix("data: "), clean != "data: [DONE]" else { return line }

        let payload = String(clean.dropFirst(6))
        guard let data = payload.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var usage = object["usage"] as? [String: Any],
              let cacheHits = usage["prompt_cache_hit_tokens"] else { return line }

        var details = usage["prompt_tokens_details"] as? [String: Any] ?? [:]
        details["cached_tokens"] = cacheHits
        usage["prompt_tokens_details"] = details
        object["usage"] = usage
        guard let encoded = try? JSONSerialization.data(withJSONObject: object),
              var transformed = String(data: encoded, encoding: .utf8) else { return line }
        transformed = "data: " + transformed + (carriageReturn ? "\r" : "")
        return Data(transformed.utf8)
    }
}

nonisolated private struct CapturedDeepSeekToolCall: Sendable {
    var id = ""
    var name = ""
    var arguments = ""
    var reasoning = ""
}

nonisolated private final class DeepSeekToolCallRegistry: @unchecked Sendable {
    static let shared = DeepSeekToolCallRegistry()

    private let lock = NSLock()
    private var values: [String: CapturedDeepSeekToolCall] = [:]

    func store(_ calls: [CapturedDeepSeekToolCall], reasoning: String) {
        lock.lock()
        defer { lock.unlock() }
        for var call in calls where !call.id.isEmpty && !call.name.isEmpty {
            call.reasoning = reasoning
            values[call.id] = call
        }
        if values.count > 200 { values.removeAll(keepingCapacity: true) }
    }

    func value(for id: String) -> CapturedDeepSeekToolCall? {
        lock.lock()
        defer { lock.unlock() }
        return values[id]
    }
}
