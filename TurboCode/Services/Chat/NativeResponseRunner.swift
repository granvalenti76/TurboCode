import Foundation
import FoundationModels
import FoundationModelsUtilities

/// Runs one FoundationModels turn and reports domain-neutral streaming state.
///
/// The runner owns provider streaming and diagnostics only. It deliberately
/// does not know about conversations, timeline blocks, workspace mutations, or
/// navigation; ChatStore decides how the returned outcome is presented.
nonisolated final class NativeResponseRunner: NativeResponseRunning, Sendable {
    /// Normalizes reasoning updates that may arrive either as a cumulative
    /// snapshot or as an incremental fragment, depending on the provider
    /// bridge and Foundation Models runtime.
    nonisolated static func accumulatedReasoning(
        previous: String,
        incoming: String
    ) -> String {
        guard !incoming.isEmpty else { return previous }
        guard !previous.isEmpty else { return incoming }

        // Cumulative snapshots supersede the previous value. A shorter stale
        // snapshot is ignored so a transient runtime rollback cannot truncate
        // the reasoning already visible to the user.
        if incoming.hasPrefix(previous) || previous.hasPrefix(incoming) {
            return incoming.count >= previous.count ? incoming : previous
        }

        // Providers that expose deltas need the new fragment appended.
        return previous + incoming
    }

    struct Request {
        let prompt: String
        let backend: ModelBackend
        let mode: OrchestratorMode
        let workspaceKind: String
        /// Llama's runtime context is discovered from the server rather than
        /// trusting the profile JSON, which may describe a different launch.
        let serverURL: String?
        /// Session-owned relay installed for this request only.
        let reasoningStreamRelay: ReasoningStreamRelay?
        /// Images belonging to this prompt only. Empty keeps the plain text path.
        var imageAttachments: [ComposerImageAttachment] = []
    }

    enum Outcome {
        case completed(content: String, reasoning: String)
        case repetitiveOutput(partialContent: String, reasoning: String)
        case cancelled(partialContent: String, reasoning: String)
        /// `endedByToolCall` is true when FoundationModels ended the turn with
        /// a `ToolCallError` (the tool threw, or its arguments could not be
        /// decoded). The request itself reached the model, so the caller may
        /// keep the turn in history; provider failures stay false.
        case failed(
            message: String,
            partialContent: String,
            reasoning: String,
            endedByToolCall: Bool = false
        )
    }

    struct Events: Sendable {
        let diagnosticsChanged: @MainActor @Sendable (String?) async -> Void
        /// Published once after a turn so context discovery never adds a
        /// per-snapshot hop to the main actor.
        let contextChanged: @MainActor @Sendable (
            LlamaContextUsage?
        ) async -> Void
        let usageChanged: @MainActor @Sendable (
            Usage?, ContextUsage?
        ) async -> Void
        let liveContentChanged: @MainActor @Sendable (String) async -> Void
        let liveReasoningChanged: @MainActor @Sendable (String) async -> Void
        /// Tool calls as the model writes them, before the session exposes
        /// the completed call. Presentation only.
        let liveToolCallsChanged: @MainActor @Sendable (
            NativeToolCallStreamEvent
        ) async -> Void
        let approvalRequested: @MainActor @Sendable (
            ApprovalRequest
        ) async -> Void

        init(
            diagnosticsChanged: @escaping @MainActor @Sendable (
                String?
            ) async -> Void,
            contextChanged: @escaping @MainActor @Sendable (
                LlamaContextUsage?
            ) async -> Void,
            usageChanged: @escaping @MainActor @Sendable (
                Usage?, ContextUsage?
            ) async -> Void = { _, _ in },
            liveContentChanged: @escaping @MainActor @Sendable (
                String
            ) async -> Void,
            liveReasoningChanged: @escaping @MainActor @Sendable (
                String
            ) async -> Void,
            liveToolCallsChanged: @escaping @MainActor @Sendable (
                NativeToolCallStreamEvent
            ) async -> Void = { _ in },
            approvalRequested: @escaping @MainActor @Sendable (
                ApprovalRequest
            ) async -> Void
        ) {
            self.diagnosticsChanged = diagnosticsChanged
            self.contextChanged = contextChanged
            self.usageChanged = usageChanged
            self.liveContentChanged = liveContentChanged
            self.liveReasoningChanged = liveReasoningChanged
            self.liveToolCallsChanged = liveToolCallsChanged
            self.approvalRequested = approvalRequested
        }
    }

    func run(
        session: LanguageModelSession,
        request: Request,
        events: Events
    ) async -> Outcome {
        let runID = await AgentDiagnosticsRecorder.shared.startRun(
            backend: request.backend,
            mode: request.mode,
            profileVersion: AgentProfileVersion.value(
                for: request.backend,
                mode: request.mode
            ),
            workspaceKind: request.workspaceKind,
            promptCharacters: request.prompt.count
        )
        await events.diagnosticsChanged(runID)

        let llamaContextSize = request.backend == .llamaServer
            ? await LlamaServerRuntimeProbe.contextSize(
                from: request.serverURL
            )
            : nil

        enum CompletionDisposition {
            case completed
            case repetitiveOutput
            case cancelled
            case failed(String, endedByToolCall: Bool)
        }

        var outcome: AgentRunOutcome = .success
        var recordedError: Error?
        var generatedCharacters = 0
        var disposition = CompletionDisposition.completed
        var didRecordFirstToken = false
        var content = ""
        var reasoning = ""
        var latestInputTokenCount: Int?
        var latestUsage: LanguageModelSession.Usage?
        let reasoningRelayID: UUID?
        let relayProjection = ReasoningStreamProjection()

        if request.backend == .llamaServer,
           let reasoningStreamRelay = request.reasoningStreamRelay {
            reasoningRelayID = await reasoningStreamRelay.install { event in
                guard await relayProjection.isActive else { return }
                await events.liveReasoningChanged(
                    await relayProjection.append(event.delta)
                )
            }
        } else {
            reasoningRelayID = nil
        }

        // Tool calls use the relay on every chat-completions backend, not
        // only llama-server: unlike reasoning there is no snapshot fallback,
        // because the session exposes a tool call only once it is complete.
        // The on-device model has no relay and reports nothing here.
        await events.liveToolCallsChanged(.started)
        let toolCallRelayID = await request.reasoningStreamRelay?
            .installToolCallSink { updates in
                await events.liveToolCallsChanged(.updated(updates))
            }

        do {
            // A described image is already in the prompt as text, and its model
            // rejects image parts.
            let modelImages = request.imageAttachments.filter { $0.reading == nil }
            let stream = modelImages.isEmpty
                ? session.streamResponse(to: request.prompt)
                : session.streamResponse(
                    to: ComposerImageAttachment.prompt(
                        text: request.prompt,
                        attachments: modelImages
                    )
                )
            for try await snapshot in stream {
                try Task.checkCancellation()

                if request.backend == .foundationApple, let runID {
                    await AgentDiagnosticsRecorder.shared.recordUsage(
                        runID: runID,
                        usage: snapshot.usage
                    )
                } else {
                    // Llama reports cumulative usage on the stream's trailing
                    // snapshot. Keep only the latest value locally so metrics
                    // collection cannot add one actor hop per token. The same
                    // replacement rule also protects remote provider samples.
                    latestUsage = snapshot.usage
                    latestInputTokenCount = snapshot.usage.input.totalTokenCount
                }

                if !snapshot.content.isEmpty {
                    if !didRecordFirstToken, let runID {
                        didRecordFirstToken = true
                        await AgentDiagnosticsRecorder.shared.markFirstToken(
                            runID: runID
                        )
                    }
                    content = snapshot.content
                    if request.backend == .foundationApple,
                       OnDeviceStreamingGuard.isPathological(content) {
                        throw OnDeviceStreamingGuard.Failure.repetitiveOutput
                    }
                    generatedCharacters = max(generatedCharacters, content.count)
                    await events.liveContentChanged(content)
                }

                var snapshotReasoning = ""
                for entry in snapshot.transcriptEntries {
                    switch entry {
                    case .reasoning(let value):
                        for segment in value.segments {
                            guard case .text(let text) = segment else { continue }
                            snapshotReasoning += text.content
                        }
                    default:
                        break
                    }
                }

                if !snapshotReasoning.isEmpty {
                    if !didRecordFirstToken, let runID {
                        didRecordFirstToken = true
                        await AgentDiagnosticsRecorder.shared.markFirstToken(
                            runID: runID
                        )
                    }
                    reasoning = Self.accumulatedReasoning(
                        previous: reasoning,
                        incoming: snapshotReasoning
                    )
                    generatedCharacters = max(
                        generatedCharacters,
                        reasoning.count
                    )
                    if request.backend != .llamaServer {
                        await events.liveReasoningChanged(reasoning)
                    }
                }
            }
            try Task.checkCancellation()
        } catch OnDeviceStreamingGuard.Failure.repetitiveOutput {
            outcome = .failed
            disposition = .repetitiveOutput
        } catch where error is CancellationError || Task.isCancelled {
            outcome = .cancelled
            disposition = .cancelled
        } catch {
            outcome = .failed
            recordedError = error
            disposition = .failed(
                ToolFailureMessage.describe(error),
                endedByToolCall: error is LanguageModelSession.ToolCallError
            )
        }

        // A cancelled or failed stream may not yield a final Foundation Models
        // transcript snapshot. Resolve the request-scoped transport projection
        // before constructing the outcome so callers receive the recovered text.
        if let relay = request.reasoningStreamRelay {
            reasoning = Self.accumulatedReasoning(
                previous: reasoning,
                incoming: await relay.textSnapshot()
            )
        }
        if reasoning.isEmpty {
            reasoning = await relayProjection.text
        }
        generatedCharacters = max(generatedCharacters, reasoning.count)

        let result: Outcome = switch disposition {
        case .completed:
            .completed(content: content, reasoning: reasoning)
        case .repetitiveOutput:
            .repetitiveOutput(partialContent: content, reasoning: reasoning)
        case .cancelled:
            .cancelled(partialContent: content, reasoning: reasoning)
        case .failed(let message, let endedByToolCall):
            .failed(
                message: message,
                partialContent: content,
                reasoning: reasoning,
                endedByToolCall: endedByToolCall
            )
        }

        if request.backend == .llamaServer,
           let llamaContextSize,
           let latestInputTokenCount {
            await events.contextChanged(
                LlamaContextUsage(
                    usedTokens: latestInputTokenCount,
                    contextSize: llamaContextSize
                )
            )
        }

        if let latestUsage {
            let context = request.backend == .llamaServer
                ? llamaContextSize.flatMap { size in
                    latestInputTokenCount.map {
                        ContextUsage(usedTokens: $0, contextSize: size)
                    }
                }
                : nil
            await events.usageChanged(
                Usage(
                    inputTokens: latestUsage.input.totalTokenCount,
                    cachedInputTokens: latestUsage.input.cachedTokenCount,
                    outputTokens: latestUsage.output.totalTokenCount
                ),
                context
            )
        }

        if let runID {
            if request.backend == .foundationApple {
                let model = SystemLanguageModel.default
                // Beta runtimes may transiently report zero while assets load.
                let reportedContextSize = model.contextSize
                let contextSize = reportedContextSize > 0
                    ? reportedContextSize
                    : 8_192
                let contextTokens = try? await model.tokenCount(
                    for: session.transcript
                )
                await AgentDiagnosticsRecorder.shared.recordContext(
                    runID: runID,
                    tokenCount: contextTokens,
                    contextSize: contextSize
                )
            } else if request.backend == .llamaServer {
                if let latestUsage {
                    await AgentDiagnosticsRecorder.shared.recordUsage(
                        runID: runID,
                        usage: latestUsage
                    )
                }
                if let llamaContextSize {
                    await AgentDiagnosticsRecorder.shared.recordContext(
                        runID: runID,
                        tokenCount: latestInputTokenCount,
                        contextSize: llamaContextSize
                    )
                }
            }
            await AgentDiagnosticsRecorder.shared.finishRun(
                runID: runID,
                outcome: outcome,
                generatedCharacters: generatedCharacters,
                error: recordedError
            )
        }
        // Stop transport projection before returning so no delayed reasoning
        // delta can cross the terminal event owned by the backend session.
        await relayProjection.deactivate()
        if let reasoningRelayID, let relay = request.reasoningStreamRelay {
            await relay.remove(reasoningRelayID)
        }
        if let toolCallRelayID, let relay = request.reasoningStreamRelay {
            await relay.removeToolCallSink(toolCallRelayID)
        }
        await events.liveToolCallsChanged(.finished)
        await events.diagnosticsChanged(nil)
        return result
    }
}

/// Builds the text shown or reported when a model turn ends with an error.
///
/// FoundationModels wraps an error thrown by a tool in `ToolCallError`, whose
/// own description interpolates the complete tool value. For a tool that holds
/// its session context, such as `DelegateTaskTool`, that prints the system
/// prompt, every skill body, and the provider configuration into the chat and
/// into worker results. Only the tool name and the underlying reason are
/// useful to the user or to a coordinating model.
///
/// It lives in this file, not its own, because the ACP helper target lists its
/// sources by hand and already compiles this file together with the task runner.
nonisolated enum ToolFailureMessage {
    static func describe(_ error: any Error) -> String {
        guard let toolError = error as? LanguageModelSession.ToolCallError else {
            return error.localizedDescription
        }
        return "The \(toolError.tool.name) tool failed: "
            + toolError.underlyingError.localizedDescription
    }
}

extension TurnFailure {
    /// A native turn that FoundationModels ended with a `ToolCallError`. The
    /// response coordinator keeps such a turn in history, unlike a provider
    /// failure, because the request reached the model and the user's message
    /// must survive into the next turn.
    nonisolated static let nativeToolCallCode = "native.toolCall"
}

/// Lifecycle of the streamed tool calls of one native model request.
nonisolated enum NativeToolCallStreamEvent: Sendable {
    /// A request started; calls from the previous request are obsolete.
    case started
    case updated([ReasoningStreamRelay.ToolCallUpdate])
    /// The request ended, normally or not.
    case finished
}

/// Reconstructs the cumulative live reasoning value from request-scoped
/// transport deltas. The projection is deliberately separate from the relay;
/// the vendor emits ordered events while the app owns presentation text.
private actor ReasoningStreamProjection {
    private(set) var text = ""
    private(set) var isActive = true

    func append(_ delta: String) -> String {
        guard isActive else { return text }
        text += delta
        return text
    }

    func deactivate() {
        isActive = false
    }
}

/// What Fermion's `GET /health` says about the loaded model. Fermion has no
/// `/props`; this is its only source for the context it was started with.
nonisolated struct FermionServerStatus: Equatable, Sendable {
    let modelID: String
    let contextSize: Int

    /// The levels Fermion documents for `reasoning_effort`. `/health` reports
    /// only the current default, so the list cannot be read from the server.
    static let reasoningEffortLevels = ["none", "low", "medium", "high", "xhigh"]

    /// Nil unless the body is Fermion's: other servers also answer `/health`,
    /// so the brand is required besides the two values used.
    init?(health object: [String: Any]) {
        guard let brand = object["brand_name"] as? String, brand.hasPrefix("Fermion"),
              let model = object["model"] as? String, !model.isEmpty,
              let context = (object["max_seq"] as? NSNumber)?.intValue, context > 0 else {
            return nil
        }
        modelID = model
        contextSize = context
    }
}

/// Reasoning levels a server accepts and the request fields that carry them.
nonisolated struct ServerReasoningContract: Equatable, Sendable {
    let levels: [String]
    let format: RemoteReasoningRequestFormat
}

/// Reads only server-owned runtime metadata. A failed probe is intentionally
/// ignored: inference must remain available when an older llama-server build
/// omits the endpoint or the local server is restarting.
nonisolated enum LlamaServerRuntimeProbe {
    static func contextSize(from baseURL: String?) async -> Int? {
        if let object = await metadata("props", from: baseURL),
           let settings = object["default_generation_settings"] as? [String: Any],
           let value = settings["n_ctx"] as? NSNumber {
            return value.intValue > 0 ? value.intValue : nil
        }
        // Asked second, so llama-server turns never pay for another request.
        return await fermionStatus(from: baseURL)?.contextSize
    }

    /// A failed probe reports no vision: an unreachable server could not accept
    /// the image anyway, and the failure mode is a notice rather than a bad turn.
    static func supportsVision(from baseURL: String?) async -> Bool {
        guard let object = await metadata("props", from: baseURL) else { return false }
        return supportsVision(inProps: object)
    }

    static func supportsVision(inProps object: [String: Any]) -> Bool {
        let modalities = object["modalities"] as? [String: Any]
        return (modalities?["vision"] as? Bool) ?? false
    }

    /// Reasoning-effort levels the loaded chat template accepts, in the
    /// server's own spelling (for example `["low", "medium", "xhigh"]`).
    /// Nil when the server is unreachable or the template does not declare
    /// `supports_reasoning_effort`; callers must then not send the field,
    /// because a template may reject unknown levels with an exception.
    static func reasoningContract(from baseURL: String?) async -> ServerReasoningContract? {
        if let object = await metadata("props", from: baseURL) {
            return reasoningEffortLevels(inProps: object).map {
                ServerReasoningContract(levels: $0, format: .templateArguments)
            }
        }
        guard await fermionStatus(from: baseURL) != nil else { return nil }
        return ServerReasoningContract(
            levels: FermionServerStatus.reasoningEffortLevels,
            format: .fermion
        )
    }

    static func reasoningEffortLevels(inProps object: [String: Any]) -> [String]? {
        guard let caps = object["chat_template_caps"] as? [String: Any],
              (caps["supports_reasoning_effort"] as? Bool) == true,
              let levels = caps["reasoning_effort_levels"] as? [String] else {
            return nil
        }
        let cleaned = levels.filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func fermionStatus(from baseURL: String?) async -> FermionServerStatus? {
        await metadata("health", from: baseURL).flatMap(FermionServerStatus.init(health:))
    }

    private static func metadata(_ path: String, from baseURL: String?) async -> [String: Any]? {
        guard let baseURL,
              let base = URL(string: baseURL) else { return nil }

        let endpoint = base.deletingLastPathComponent()
            .appendingPathComponent(path)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.5

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// Injectable boundary for one native response lifecycle.
///
/// Production uses ``NativeResponseRunner``. Keeping the coordinator dependent
/// on this narrow protocol lets release scenarios exercise the complete chat,
/// delegation, and cancellation path without starting a variable model stream.
nonisolated protocol NativeResponseRunning: Sendable {
    func run(
        session: LanguageModelSession,
        request: NativeResponseRunner.Request,
        events: NativeResponseRunner.Events
    ) async -> NativeResponseRunner.Outcome
}

/// First concrete adapter for the provider-neutral backend boundary.
///
/// The adapter owns only lifecycle translation. Foundation Models session
/// construction, streaming guards, diagnostics, and provider-specific
/// reasoning behavior remain in ``NativeResponseRunner`` and its caller.
actor NativeBackendSession: BackendSession {
    nonisolated let backend: ModelBackend

    private let runner: any NativeResponseRunning
    private let session: LanguageModelSession
    private let mode: OrchestratorMode
    private let workspaceKind: String
    private let serverURL: String?
    private let reasoningStreamRelay: ReasoningStreamRelay?
    private let imageAttachments: [ComposerImageAttachment]
    private let diagnosticsChanged: @MainActor @Sendable (String?) async -> Void
    private let contextChanged: @MainActor @Sendable (
        LlamaContextUsage?
    ) async -> Void
    private let usageChanged: @MainActor @Sendable (
        Usage?, ContextUsage?
    ) async -> Void
    private let toolCallStreamChanged: @MainActor @Sendable (
        NativeToolCallStreamEvent
    ) async -> Void
    private let approvalRequested: @MainActor @Sendable (
        ApprovalRequest
    ) async -> Void
    private var activeRun: Task<BackendSessionResult, Never>?

    init(
        backend: ModelBackend,
        runner: any NativeResponseRunning,
        session: LanguageModelSession,
        mode: OrchestratorMode,
        workspaceKind: String,
        serverURL: String? = nil,
        reasoningStreamRelay: ReasoningStreamRelay? = nil,
        imageAttachments: [ComposerImageAttachment] = [],
        diagnosticsChanged: @escaping @MainActor @Sendable (
            String?
        ) async -> Void = { _ in },
        contextChanged: @escaping @MainActor @Sendable (
            LlamaContextUsage?
        ) async -> Void = { _ in },
        usageChanged: @escaping @MainActor @Sendable (
            Usage?, ContextUsage?
        ) async -> Void = { _, _ in },
        toolCallStreamChanged: @escaping @MainActor @Sendable (
            NativeToolCallStreamEvent
        ) async -> Void = { _ in },
        approvalRequested: @escaping @MainActor @Sendable (
            ApprovalRequest
        ) async -> Void = { _ in }
    ) {
        self.backend = backend
        self.runner = runner
        self.session = session
        self.mode = mode
        self.workspaceKind = workspaceKind
        self.serverURL = serverURL
        self.reasoningStreamRelay = reasoningStreamRelay
        self.imageAttachments = imageAttachments
        self.diagnosticsChanged = diagnosticsChanged
        self.contextChanged = contextChanged
        self.usageChanged = usageChanged
        self.toolCallStreamChanged = toolCallStreamChanged
        self.approvalRequested = approvalRequested
    }

    func run(
        request: TurnRequest,
        events: BackendSessionEvents
    ) async -> BackendSessionResult {
        activeRun?.cancel()
        let runner = self.runner
        let session = self.session
        let mode = self.mode
        let workspaceKind = self.workspaceKind
        let serverURL = self.serverURL
        let reasoningStreamRelay = self.reasoningStreamRelay
        let imageAttachments = self.imageAttachments
        let diagnosticsChanged = self.diagnosticsChanged
        let contextChanged = self.contextChanged
        let usageChanged = self.usageChanged
        let toolCallStreamChanged = self.toolCallStreamChanged
        let approvalRequested = self.approvalRequested

        // The child inherits this actor only long enough to capture immutable
        // request state; provider streaming is not pinned to MainActor.
        let task = Task {
            await events.emit(.started(request))
            await events.emit(
                .phaseChanged(
                    turnID: request.id,
                    phase: .streaming,
                    at: Date()
                )
            )

            let outcome = await runner.run(
                session: session,
                request: NativeResponseRunner.Request(
                    prompt: request.prompt,
                    backend: request.backend,
                    mode: mode,
                    workspaceKind: workspaceKind,
                    serverURL: serverURL,
                    reasoningStreamRelay: reasoningStreamRelay,
                    imageAttachments: imageAttachments
                ),
                events: NativeResponseRunner.Events(
                    diagnosticsChanged: diagnosticsChanged,
                    contextChanged: contextChanged,
                    usageChanged: usageChanged,
                    liveContentChanged: { content in
                        await events.emit(
                            .assistantTextChanged(
                                turnID: request.id,
                                text: content
                            )
                        )
                    },
                    liveReasoningChanged: { reasoning in
                        await events.emit(
                            .reasoningTextChanged(
                                turnID: request.id,
                                text: reasoning
                            )
                        )
                    },
                    liveToolCallsChanged: toolCallStreamChanged,
                    approvalRequested: approvalRequested
                )
            )
            let result = Self.result(from: outcome)
            await events.emit(
                .completed(
                    turnID: request.id,
                    outcome: result.outcome,
                    at: Date()
                )
            )
            return result
        }
        activeRun = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeRun != nil {
            activeRun = nil
        }
        return result
    }

    func interrupt() async {
        activeRun?.cancel()
    }

    func steer(input: String) async -> BackendSteeringResult {
        .unsupported
    }

    nonisolated private static func result(
        from outcome: NativeResponseRunner.Outcome
    ) -> BackendSessionResult {
        switch outcome {
        case .completed(let content, let reasoning):
            return BackendSessionResult(
                assistantText: content,
                reasoningText: reasoning,
                outcome: .succeeded
            )
        case .repetitiveOutput(let content, let reasoning):
            return BackendSessionResult(
                assistantText: content,
                reasoningText: reasoning,
                outcome: .failed(
                    TurnFailure(
                        code: "native.repetitiveOutput",
                        message: "The model produced repetitive output."
                    )
                )
            )
        case .cancelled(let content, let reasoning):
            return BackendSessionResult(
                assistantText: content,
                reasoningText: reasoning,
                outcome: .cancelled(reason: "The turn was interrupted.")
            )
        case .failed(let message, let content, let reasoning, let endedByToolCall):
            return BackendSessionResult(
                assistantText: content,
                reasoningText: reasoning,
                outcome: .failed(
                    TurnFailure(
                        code: endedByToolCall
                            ? TurnFailure.nativeToolCallCode
                            : "native.provider",
                        message: message
                    )
                )
            )
        }
    }
}
