import Foundation
import FoundationModels
import FoundationModelsUtilities
import Testing
@testable import TurboCode

/// Runs complete turns against scripted backends, because each of these bugs
/// lived between two correct halves: the segment split and its settlement,
/// or a save and the end of the turn that follows it.
@MainActor
@Suite("Steering segments and mid-turn saves", .serialized)
struct SteeringTranscriptTests {
    // MARK: - Native settlement

    @Test("A native answer after tool-boundary steering stays below the steering")
    func nativeAnswerFollowsSteering() async throws {
        let harness = Harness()
        let turnID = TurnID()
        harness.script = { events in
            await events.emit(.reasoningTextChanged(turnID: turnID, text: "Plan."))
            await harness.waitForLive(reasoning: "Plan.")
            harness.steer("Use tabs", turnID: turnID)
            return BackendSessionResult(
                assistantText: "Done with tabs.",
                reasoningText: "Plan. Tabs then.",
                outcome: .succeeded
            )
        }

        await harness.performNative(turnID: turnID)

        // No text preceded the tool, so the original placeholder is gone:
        // settling on it used to drop the answer from the chat.
        #expect(harness.transcript == [
            "user: Request", "reasoning: Plan.", "user: Use tabs",
            "reasoning:  Tabs then.", "assistant: Done with tabs."
        ])
        #expect(harness.timeline.activeAssistantPlaceholderID == nil)
    }

    @Test("Text written before native steering survives the final answer")
    func nativeTextBeforeSteeringIsKept() async throws {
        let harness = Harness()
        let turnID = TurnID()
        harness.script = { events in
            await events.emit(.assistantTextChanged(turnID: turnID, text: "Let me check."))
            await harness.waitForLive(assistant: "Let me check.")
            harness.steer("Use tabs", turnID: turnID)
            // A new model request restarts the text. It may open with the
            // same words and must still be shown whole.
            return BackendSessionResult(
                assistantText: "Let me check. All good.",
                outcome: .succeeded
            )
        }

        await harness.performNative(turnID: turnID)

        #expect(harness.transcript == [
            "user: Request", "assistant: Let me check.", "user: Use tabs",
            "assistant: Let me check. All good."
        ])
    }

    @Test("Stopping a steered native turn does not repeat earlier text")
    func cancelledNativeTurnKeepsSegments() async throws {
        let harness = Harness()
        let turnID = TurnID()
        harness.script = { events in
            await events.emit(.assistantTextChanged(turnID: turnID, text: "Let me check."))
            await harness.waitForLive(assistant: "Let me check.")
            harness.steer("Use tabs", turnID: turnID)
            return BackendSessionResult(
                assistantText: "Let me check.",
                outcome: .cancelled(reason: nil)
            )
        }

        await harness.performNative(turnID: turnID)

        #expect(harness.transcript == [
            "user: Request", "assistant: Let me check.", "user: Use tabs",
            "assistant: Response interrupted."
        ])
    }

    // MARK: - Codex segments

    @Test("Two steering messages in one Codex turn never repeat earlier text")
    func repeatedCodexSteeringSplitsCumulativeText() async throws {
        let harness = Harness()
        let turnID = TurnID()
        harness.script = { events in
            await events.emit(.assistantTextChanged(turnID: turnID, text: "One. "))
            await harness.waitForLive(assistant: "One. ")
            harness.steer("First", turnID: turnID)
            await events.emit(.assistantTextChanged(turnID: turnID, text: "One. Two. "))
            await harness.waitForLive(assistant: "Two. ")
            harness.steer("Second", turnID: turnID)
            return BackendSessionResult(
                assistantText: "One. Two. Three.",
                outcome: .succeeded
            )
        }

        await harness.performCodex(turnID: turnID)

        #expect(harness.transcript == [
            "user: Request", "assistant: One. ", "user: First",
            "assistant: Two. ", "user: Second", "assistant: Three."
        ])
    }

    @Test("Steering queued during a Codex turn is shown once when it is delivered")
    func queuedCodexSteeringIsShownOnce() async throws {
        let factory = ScriptedSessionFactory()
        factory.script = { _ in
            BackendSessionResult(assistantText: "Answer", outcome: .succeeded)
        }
        let assembly = ChatApplicationAssembly(
            conversationRepository: DiscardingConversationRepository(),
            gitService: GitDiffService(),
            diffPatchService: DiffPatchService(),
            workspaceDefaults: try #require(UserDefaults(suiteName: "SteeringTranscriptTests")),
            llmSessionFactory: factory
        )
        assembly.modelRuntimeStore.activeBackend = .codex
        let thread = assembly.conversationStore.createThread(
            title: "Steering", workspace: nil, mode: .agent
        )
        let runtime = assembly.agentRuntime
        _ = await runtime.apply(.switchThread(threadID: thread.id))
        let origin = TurnRequest(
            id: TurnID(), prompt: "Request", backend: .codex,
            modelName: "Codex", workspaceRoot: ""
        )
        _ = await runtime.apply(.started(origin))
        guard case .accepted = await assembly.steeringCoordinator.enqueue(text: "Use tabs") else {
            Issue.record("Steering was not queued")
            return
        }
        // The runtime accepts success only from the settling phase.
        for phase in [TurnPhase.preparing, .streaming, .settling] {
            _ = await runtime.apply(
                .phaseChanged(turnID: origin.id, phase: phase, at: Date())
            )
        }
        #expect(await runtime.apply(
            .completed(turnID: origin.id, outcome: .succeeded, at: Date())
        ))

        await assembly.steeringCoordinator.deliverAutomatically(after: origin.id)

        #expect(factory.runCount == 1)
        #expect(describe(assembly.timelineStore.blocks) == [
            "user: Use tabs", "assistant: Answer"
        ])
        #expect(assembly.timelineStore.blocks.first?.steeringDelivery != nil)
    }

    // MARK: - Canonical history

    @Test("Saving while an answer streams does not record the partial answer")
    func midTurnSaveDoesNotDuplicateTheAnswer() async throws {
        let runtime = LLMRuntimeHistoryFixture.makeRuntime()
        let session = await runtime.resources(for: .llamaServer).session

        var midTurn: [String] = []
        for try await snapshot in session.streamResponse(to: "Request") {
            guard midTurn.isEmpty, snapshot.content.contains("w2") else { continue }
            midTurn = await runtime.canonicalTranscript(turnInProgress: true).map(historyLine)
        }

        // The save still holds the running turn, so a crash loses little.
        #expect(midTurn.first == "prompt: Request")
        #expect(midTurn.count == 2)
        #expect(midTurn.last != "response: w1 w2 w3 w4 ")
        // Once ended, the turn is recorded exactly once, also on later reads.
        let expected = ["prompt: Request", "response: w1 w2 w3 w4 "]
        #expect(await runtime.canonicalTranscript().map(historyLine) == expected)
        #expect(await runtime.canonicalTranscript().map(historyLine) == expected)
    }
}

// MARK: - Harness

private func describe(_ blocks: [ChatBlock]) -> [String] {
    blocks.map { "\($0.kind.rawValue): \($0.text)" }
}

private func historyLine(_ entry: Transcript.Entry) -> String {
    func text(_ segments: [Transcript.Segment]) -> String {
        segments.map { segment in
            if case .text(let value) = segment { value.content } else { "" }
        }.joined()
    }
    return switch entry {
    case .prompt(let value): "prompt: " + text(value.segments)
    case .response(let value): "response: " + text(value.segments)
    default: "other"
    }
}

/// The production response coordinator over a scripted backend session.
@MainActor
private final class Harness {
    let timeline = ChatTimelineStore()
    private let factory = ScriptedSessionFactory()
    private let coordinator: ChatResponseCoordinator

    var script: ScriptedSessionFactory.Script {
        get { factory.script }
        set { factory.script = newValue }
    }

    var transcript: [String] { describe(timeline.blocks) }

    init() {
        coordinator = ChatResponseCoordinator(
            timeline: timeline,
            toolInteractions: ToolInteractionStore(),
            agentActivity: AgentActivityStore(),
            agentRuntime: AgentRuntime(),
            llmRuntime: LLMRuntime(
                sessionFactory: factory,
                foundationModelsBootstrap: FoundationModelsBootstrapConfiguration(
                    backend: .foundationApple,
                    usesSystemModel: true,
                    remoteModel: .fallbackLlama
                )
            )
        )
    }

    func steer(_ text: String, turnID: TurnID) {
        #expect(coordinator.beginSteeringSegment(
            turnID: turnID,
            displayText: text,
            metadata: SteeringDeliveryMetadata(
                requestIDs: [],
                deliveryID: SteeringDeliveryID(),
                providerTurnID: nil
            ),
            model: "Scripted"
        ))
    }

    /// Live text is coalesced, so a script waits until it is on screen, as it
    /// is when the user steers. The bound turns a missed update into a failed
    /// expectation instead of a hung suite.
    func waitForLive(assistant: String = "", reasoning: String = "") async {
        for _ in 0..<500 where timeline.liveAssistant != assistant
            || timeline.liveReasoning != reasoning {
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(timeline.liveAssistant == assistant)
        #expect(timeline.liveReasoning == reasoning)
    }

    func performNative(turnID: TurnID) async {
        _ = await coordinator.performNative(
            displayText: "Request",
            promptText: "Request",
            visibleInTimeline: true,
            turnID: turnID,
            blocks: [],
            backend: .llamaServer,
            mode: .standalone,
            workspaceKind: "none",
            workspaceRoot: "",
            modelName: "Scripted"
        )
    }

    func performCodex(turnID: TurnID) async {
        _ = await coordinator.performCodex(
            displayText: "Request",
            promptText: "Request",
            visibleInTimeline: true,
            turnID: turnID,
            turboThreadID: "thread",
            workspaceRoot: "",
            workspaceName: nil,
            mode: .standalone,
            workspaceKind: "none",
            agentTuning: .default,
            availableSkills: [],
            codexModelID: nil,
            codexReasoningEffort: nil,
            delegationInvoker: nil,
            modelName: "Scripted"
        )
    }
}

@MainActor
private final class ScriptedSessionFactory: LLMBackendSessionBuilding {
    typealias Script = @MainActor @Sendable (BackendSessionEvents) async -> BackendSessionResult

    var script: Script = { _ in BackendSessionResult(outcome: .succeeded) }
    private(set) var runCount = 0

    func makeNativeSession(
        request: TurnRequest,
        configuration: NativeLLMExecutionConfiguration,
        session: LanguageModelSession,
        reasoningStreamRelay: ReasoningStreamRelay?
    ) async -> any BackendSession {
        makeSession(request.backend)
    }

    func makeCodexSession(
        request: TurnRequest,
        configuration: CodexLLMExecutionConfiguration
    ) async -> any BackendSession {
        makeSession(request.backend)
    }

    func recordCodexFailure(_ failure: TurnFailure) {}

    private func makeSession(_ backend: ModelBackend) -> ScriptedSession {
        runCount += 1
        return ScriptedSession(backend: backend, script: script)
    }
}

private actor ScriptedSession: BackendSession {
    nonisolated let backend: ModelBackend
    private let script: ScriptedSessionFactory.Script

    init(backend: ModelBackend, script: @escaping ScriptedSessionFactory.Script) {
        self.backend = backend
        self.script = script
    }

    func run(
        request: TurnRequest,
        events: BackendSessionEvents
    ) async -> BackendSessionResult {
        await script(events)
    }

    func interrupt() async {}

    func steer(input: String) async -> BackendSteeringResult { .unsupported }
}

private struct DiscardingConversationRepository: ConversationRepository {
    func save(_ snapshot: ConversationSnapshot) async throws {}
    func load(id: String) async throws -> ConversationSnapshot? { nil }
    func list() async throws -> [ConversationSnapshot] { [] }
    func delete(id: String) async throws {}
}

private enum LLMRuntimeHistoryFixture {
    static func makeRuntime() -> FoundationModelsSessionRuntime {
        FoundationModelsSessionRuntime(backend: .llamaServer) { _ in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SlowAnswerURLProtocol.self]
            return ChatCompletionsLanguageModel(
                name: "wire-model",
                url: URL(string: "https://slow-answer.invalid")!,
                supportsGuidedGeneration: false,
                urlSessionConfiguration: configuration
            )
        }
    }
}

/// Streams four words with pauses, so a test can read the history while the
/// answer is still incomplete.
private nonisolated final class SlowAnswerURLProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var isStopped = false

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "slow-answer.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let words = (1...4).map {
            #"{"id":"r","model":"wire-model","choices":[{"delta":{"role":"assistant","content":"w\#($0) "}}]}"#
        }
        Thread.detachNewThread { [self] in
            for payload in words + ["[DONE]"] {
                guard !lock.withLock({ isStopped }) else { return }
                client?.urlProtocol(self, didLoad: Data("data: \(payload)\n\n".utf8))
                Thread.sleep(forTimeInterval: 0.15)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        lock.withLock { isStopped = true }
    }
}
