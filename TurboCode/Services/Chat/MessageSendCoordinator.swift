import Foundation

/// Owns ordinary native and Codex message turns from prompt preparation through
/// post-release title persistence. Provider execution remains behind
/// `ChatResponseCoordinator`/`LLMRuntime`; this application coordinator captures
/// UI inputs once and never makes a provider task depend on repaint cadence.
@MainActor
final class MessageSendCoordinator {
    private enum InterruptedHistoryRestore {
        case pending([FoundationModelsTranscriptEntry])
        case restoring(
            entries: [FoundationModelsTranscriptEntry],
            task: Task<Bool, Never>
        )
    }

    private let runtime: AgentRuntime
    private let llmRuntime: LLMRuntime
    private let titleGenerator: any ConversationTitleGenerating
    private let invokerFactory: AgentTaskInvokerFactory
    private let runtimeProjection: AgentRuntimeProjectionStore
    private let responseCoordinator: ChatResponseCoordinator
    private let modelRuntime: ModelRuntimeStore
    private let codexRuntime: CodexRuntimeStore
    private let conversations: ConversationStore
    private let timeline: ChatTimelineStore
    private let workspace: WorkspaceStore
    private let presentation: ChatPresentationViewModel
    private let sessions: ConversationSessionCoordinator
    private let profiles: ProfileSelectionCoordinator
    private let lifecycle: ConversationLifecycleCoordinator
    private let steering: SteeringCoordinator
    private let statistics: ComposerSessionStatisticsStore
    /// Captured before runtime ownership is released, then consumed exactly
    /// once by either the release callback or an immediate steering delivery.
    private var interruptedHistoryRestores: [TurnID: InterruptedHistoryRestore] = [:]
    private var currentDateStamp = CurrentDatePromptStamp()
    private let taskListAdvisor: any TaskListAdvising

    init(
        runtime: AgentRuntime,
        llmRuntime: LLMRuntime,
        titleGenerator: any ConversationTitleGenerating,
        invokerFactory: AgentTaskInvokerFactory,
        runtimeProjection: AgentRuntimeProjectionStore,
        responseCoordinator: ChatResponseCoordinator,
        modelRuntime: ModelRuntimeStore,
        codexRuntime: CodexRuntimeStore,
        conversations: ConversationStore,
        timeline: ChatTimelineStore,
        workspace: WorkspaceStore,
        presentation: ChatPresentationViewModel,
        sessions: ConversationSessionCoordinator,
        profiles: ProfileSelectionCoordinator,
        lifecycle: ConversationLifecycleCoordinator,
        steering: SteeringCoordinator,
        statistics: ComposerSessionStatisticsStore,
        taskListAdvisor: any TaskListAdvising = FoundationModelsTaskListAdvisor()
    ) {
        self.runtime = runtime
        self.llmRuntime = llmRuntime
        self.titleGenerator = titleGenerator
        self.invokerFactory = invokerFactory
        self.runtimeProjection = runtimeProjection
        self.responseCoordinator = responseCoordinator
        self.modelRuntime = modelRuntime
        self.codexRuntime = codexRuntime
        self.conversations = conversations
        self.timeline = timeline
        self.workspace = workspace
        self.presentation = presentation
        self.sessions = sessions
        self.profiles = profiles
        self.lifecycle = lifecycle
        self.steering = steering
        self.statistics = statistics
        self.taskListAdvisor = taskListAdvisor
    }

    func preparePrompt(for text: String) async -> String? {
        await refreshSkillsIfNeeded()
        // Cowork configurations never load AGENTS.md and therefore never
        // update the stored revision. Checking them would report a change on
        // every send, rebuilding the session and blanking composer context.
        if modelRuntime.activeBackend != .codex,
           !profiles.isActiveThreadCowork,
           modelRuntime.workspaceInstructionsChanged(in: workspace.root) {
            // Session instructions are immutable. Replace only the stale
            // capability prefix while preserving visible conversation history.
            await profiles.rebuildSession()
        }
        // Resolved against the conversation's catalog, not the global one,
        // so `/name` also activates a skill offered by an enabled connector.
        return ModelRuntimeStore.resolvedPrompt(for: text, skills: profiles.activeSkillCatalog())
    }

    /// Records an application-owned file receipt without entering the model
    /// runtime. Editorial publication is a filesystem event, not a user turn;
    /// persisting it here keeps the widget available after session restore.
    func presentEditorialPublication(_ publication: EditorialPublicationBlock) async {
        await lifecycle.ensureActiveThread()
        timeline.presentEditorialPublication(publication)
        guard let threadID = conversations.activeThreadID else { return }
        conversations.touchThread(id: threadID)
        await sessions.persistActiveSession(id: threadID)
    }

    /// Returns whether the turn was admitted. Keeping admission explicit lets
    /// feature adapters report a rejected handoff instead of treating a
    /// silent guard return as a successful publish.
    func send(
        displayText: String,
        promptText: String,
        imageAttachments: [ComposerImageAttachment] = [],
        visibleInTimeline: Bool
    ) async -> Bool {
        guard !displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !modelRuntime.isDynamicRouting,
              !runtimeProjection.hasActiveOperation,
              !presentation.isProfileTransitioning,
              modelRuntime.activeBackend != .codex || codexRuntime.canSend else {
            return false
        }

        await compactOnDeviceContextIfNeeded()
        await compactLocalContextIfNeeded()
        await lifecycle.ensureActiveThread()
        if case .rejected(let message) = profiles.coworkAdmission() {
            presentation.errorMessage = message
            return false
        }
        // Route after thread/session initialization and before turn admission.
        // This also covers callers that already provide a resolved prompt.
        // Cowork sessions have a fixed VM tool plan and are never routed.
        if modelRuntime.dynamicRoutingEnabled, modelRuntime.dynamicRoutingSupported,
           !profiles.isActiveThreadCowork {
            do {
                if try await modelRuntime.routeDynamicTools(for: promptText) {
                    // Keep the last valid context/cache/session snapshot visible
                    // while the routed tool boundary is rebuilt. The provider
                    // publishes the fresh values when this turn completes.
                    guard await profiles.rebuildSession(
                        invalidatingComposerContext: false
                    ) else {
                        modelRuntime.resetDynamicRoutingSnapshot()
                        presentation.errorMessage = "Dynamic could not update the tools. Please retry."
                        return false
                    }
                }
            } catch {
                return false
            }
        }
        let turnID = TurnID()
        let titleThreadID = conversations.activeThreadID
        // Routing is immutable for the accepted turn. A later menu selection
        // cannot redirect this operation after provider execution begins.
        let responseBackend = modelRuntime.activeBackend
        // Stamped after the checks above but before the runtime's own
        // admission, which can still refuse the turn; the note is withdrawn
        // below in that case. Codex gets the date from its own runtime. The
        // visible message keeps `displayText`; only the model sees the note.
        let unstampedPromptText = promptText
        let promptText = responseBackend == .codex
            ? promptText
            : currentDateStamp.stamped(promptText, conversationID: titleThreadID)
        let steering = self.steering
        let admitted = await runtime.runOperation(
            turnID: turnID,
            operation: { [weak self] in
                guard let self else { return }
                if responseBackend == .codex {
                    await performCodex(
                        displayText: displayText,
                        promptText: promptText,
                        visibleInTimeline: visibleInTimeline,
                        turnID: turnID
                    )
                } else {
                    let advisedText = await advisedPrompt(
                        promptText,
                        unstamped: unstampedPromptText
                    )
                    await performNative(
                        displayText: displayText,
                        promptText: advisedText,
                        imageAttachments: imageAttachments,
                        visibleInTimeline: visibleInTimeline,
                        turnID: turnID
                    )
                }
            },
            afterRelease: { [weak self] in
                guard let self else { return }
                _ = await reconcileInterruptedTurnIfNeeded(turnID)
                await steering.deliverAutomatically(after: turnID)
                guard visibleInTimeline,
                      let titleThreadID else { return }
                // Optional title inference starts only after response ownership
                // is released, so it can never leave the composer on Stop.
                await generateTitle(from: displayText, threadID: titleThreadID)
                await sessions.persistGeneratedTitle(id: titleThreadID)
            }
        )
        // The guard at the top of this method only reads a projection, and
        // the awaits since then let another operation or a context change
        // take the runtime first. The runtime is the authority: a refused
        // turn never ran, so report it and let the next message carry the
        // date this one would have stated.
        if !admitted, promptText != unstampedPromptText {
            currentDateStamp.withdraw(conversationID: titleThreadID)
        }
        return admitted
    }

    /// Adds the optional task_list reminder to the model-facing text when
    /// Behavior enables it and the on-device model reads `unstamped` as
    /// multi-step work. It runs inside the admitted operation, so the
    /// composer already shows the turn as busy while the on-device model
    /// answers. The note goes before the date note so the date stays last,
    /// where `CurrentDatePromptStamp` puts it. Codex never reaches this
    /// path; steering batches go through `deliverSteering` and are never
    /// advised.
    private func advisedPrompt(_ stamped: String, unstamped: String) async -> String {
        await TaskListAdvicePrompts.advisedPrompt(
            stamped: stamped,
            unstamped: unstamped,
            enabled: modelRuntime.agentTuning.agent.suggestsTaskList,
            advisor: taskListAdvisor
        )
    }

    /// Runs one native continuation for a claimed steering batch. The batch is
    /// already owned by `SteeringCoordinator`; this method only starts a new
    /// operation after the previous provider session has fully unwound.
    func deliverSteering(
        batch: SteeringDeliveryBatch,
        requests: [SteeringRequest]
    ) async -> SteeringCoordinator.DeliveryResult {
        let backend = batch.context.providerSelection.backend
        guard conversations.activeThreadID == batch.context.conversationID,
              modelRuntime.activeBackend == backend,
              await runtime.ownsSteeringDelivery(batch) else {
            return .failed(
                TurnFailure(
                    code: "steering.stale_context",
                    message: "The conversation context changed before delivery.",
                    isRecoverable: true
                )
            )
        }
        guard await reconcileInterruptedTurnIfNeeded(
            batch.context.originTurnID
        ) else {
            return .failed(
                TurnFailure(
                    code: "steering.history_restore_failed",
                    message: "The interrupted response could not be restored before steering.",
                    isRecoverable: true
                )
            )
        }

        let ordered = requests.sorted { $0.sequence < $1.sequence }
        let displayText = ordered.map(\.text).joined(separator: "\n\n")
        let promptText = ordered.map { request in
            "Steering instruction \(request.sequence):\n\(request.text)"
        }.joined(separator: "\n\n")
        let turnID = TurnID()
        let modelName = batch.context.providerSelection.modelName
            ?? modelRuntime.composerModel
        let request = TurnRequest(
            id: turnID,
            prompt: promptText,
            backend: backend,
            modelName: modelName,
            workspaceRoot: batch.context.workspaceRoot
        )
        let metadata = SteeringDeliveryMetadata(
            requestIDs: batch.requestIDs,
            deliveryID: batch.id,
            providerTurnID: turnID.rawValue
        )
        timeline.presentSteeringDelivery(
            displayText: displayText,
            metadata: metadata
        )
        guard await runtime.apply(.started(request)) else {
            return .failed(
                TurnFailure(
                    code: "steering.continuation_not_admitted",
                    message: "The steering continuation could not be admitted.",
                    isRecoverable: true
                )
            )
        }

        let responseCoordinator = self.responseCoordinator
        let timeline = self.timeline
        let mode = modelRuntime.orchestratorMode
        let workspaceKind = self.workspaceKind
        let serverURL = backend == .llamaServer
            ? modelRuntime.activeRemoteModel?.url
            : nil
        let resultBox = SteeringResultBox()
        let admitted = await runtime.runOperation(
            turnID: turnID,
            operationKind: .conversational,
            operation: { [weak self] in
                guard let self else { return }
                let result: ChatResponseCoordinator.Result
                if backend == .codex {
                    // `presentSteeringDelivery` above already shows the
                    // message, with its delivery metadata.
                    await self.performCodex(
                        displayText: displayText,
                        promptText: promptText,
                        visibleInTimeline: false,
                        turnID: turnID
                    )
                    switch await self.runtime.currentTurnState?.outcome {
                    case .succeeded:
                        result = ChatResponseCoordinator.Result(
                            errorMessage: nil,
                            touchedConversation: true
                        )
                    case .failed(let failure):
                        result = ChatResponseCoordinator.Result(
                            errorMessage: failure.message,
                            touchedConversation: false
                        )
                    case .cancelled:
                        result = ChatResponseCoordinator.Result(
                            errorMessage: "The steering continuation was cancelled.",
                            touchedConversation: false
                        )
                    case nil:
                        result = ChatResponseCoordinator.Result(
                            errorMessage: "The steering continuation did not settle.",
                            touchedConversation: false
                        )
                    }
                } else {
                    let baselineHistory = await self.foundationModelsHistory()
                    result = await responseCoordinator.performNative(
                        displayText: displayText,
                        promptText: promptText,
                        visibleInTimeline: false,
                        turnID: turnID,
                        blocks: timeline.blocks,
                        backend: backend,
                        mode: mode,
                        workspaceKind: workspaceKind,
                        workspaceRoot: batch.context.workspaceRoot,
                        modelName: modelName,
                        serverURL: serverURL,
                        contextChanged: { usage in
                            guard backend == .llamaServer else {
                                return
                            }
                            self.presentation.setLlamaContextUsage(usage)
                        },
                        usageChanged: { [weak self] usage, context in
                            guard let self, let usage,
                                  self.conversations.activeThreadID
                                    == batch.context.conversationID else {
                                return
                            }
                            self.statistics.record(
                                requestID: turnID.rawValue,
                                backend: backend.rawValue,
                                usage: usage,
                                context: context ?? SessionRebuildHistory.providerContextUsage(
                                    inputTokens: usage.inputTokens,
                                    model: self.modelRuntime.activeRemoteModel
                                )
                            )
                        }
                    )
                    await self.stageInterruptedTurn(
                        from: result,
                        baseline: baselineHistory,
                        turnID: turnID
                    )
                }
                await resultBox.set(result)
            },
            afterRelease: { [weak self] in
                guard let self else { return }
                _ = await reconcileInterruptedTurnIfNeeded(turnID)
                await steering.deliverAutomatically(after: turnID)
            }
        )
        guard admitted, let result = await resultBox.value else {
            return .failed(
                TurnFailure(
                    code: "steering.continuation_not_admitted",
                    message: "The steering continuation could not start.",
                    isRecoverable: true
                )
            )
        }
        guard result.errorMessage == nil, result.touchedConversation else {
            return .failed(
                TurnFailure(
                    code: "steering.continuation_failed",
                    message: result.errorMessage
                        ?? "The steering continuation did not complete.",
                    isRecoverable: true
                )
            )
        }
        if let conversationID = conversations.activeThreadID {
            await sessions.persistActiveSession(id: conversationID)
        }
        return .accepted(providerTurnID: turnID.rawValue)
    }

    func generateTitle(from prompt: String, threadID: String? = nil) async {
        guard let threadID = threadID ?? conversations.activeThreadID,
              conversations.threads.contains(where: {
                  $0.id == threadID && $0.title == "New Chat"
              }) else { return }
        if let title = await titleGenerator.generateTitle(from: prompt) {
            conversations.applyGeneratedTitle(title, to: threadID)
        }
    }

    func reloadSkills() async {
        await refreshSkillsIfNeeded(forceRebuild: true)
    }

    func applyAgentTuning(_ value: AgentTuningConfig) async {
        // The facade owns the complete settings boundary: it updates the
        // plugin snapshot and performs one rebuild after all capabilities are
        // known. Rebuilding here first would race plugin activation during app
        // startup and could leave the first turn in a permanent busy state.
        _ = modelRuntime.applyAgentTuning(value)
    }

    func refreshSkillsIfNeeded(forceRebuild: Bool = false) async {
        await profiles.refreshSkillsIfNeeded(forceRebuild: forceRebuild)
    }

    enum LocalCompactionOutcome: Equatable {
        case noTranscript
        case nothingToCompact
        case compacted
    }

    /// Replaces the active local Llama conversation with its deterministic
    /// handoff summary. Shared by `/compact` and the automatic threshold, so
    /// both produce the same summary, notice and diagnostics. Callers check
    /// the backend and that no turn is running.
    func compactLocalContext() async -> LocalCompactionOutcome {
        guard let transcript = await llmRuntime.foundationModelsTranscript() else {
            return .noTranscript
        }
        let turnCount = SessionRebuildHistory.userTurnCount(in: transcript)
        let maximumCharacters = SessionRebuildHistory.localCompactionCharacterLimit(
            contextWindowTokens: modelRuntime.activeRemoteModel?.contextWindowTokens
        )
        guard let compaction = SessionRebuildHistory.localCompaction(
            from: timeline.blocks,
            toolEntries: Array(transcript),
            maximumCharacters: maximumCharacters
        ) else {
            return .nothingToCompact
        }

        await lifecycle.ensureActiveThread()
        timeline.presentCompaction(compaction.summary)
        presentation.presentCompactionNotice(
            LocalCompactionNotice(
                sourceCharacters: compaction.sourceCharacters,
                retainedCharacters: compaction.retainedCharacters
            )
        )
        await profiles.rebuildSession(
            restoringHistory: compaction.history,
            restoringProjection: .empty
        )

        await AgentDiagnosticsRecorder.shared.recordLocalCompaction(
            backend: modelRuntime.activeBackend,
            turnCount: turnCount,
            sourceCharacters: compaction.sourceCharacters,
            retainedCharacters: compaction.retainedCharacters
        )
        return .compacted
    }

    /// Compacts before the next message once the previous turn filled the
    /// llama-server context past the threshold set in Settings. The rebuild
    /// clears the reported usage, so the following send cannot compact again.
    private func compactLocalContextIfNeeded() async {
        guard SessionRebuildHistory.shouldAutoCompact(
            backend: modelRuntime.activeBackend,
            provider: modelRuntime.activeRemoteModel?.provider,
            usage: presentation.llamaContextUsage,
            thresholdPercent: modelRuntime.agentTuning.agent.autoCompactThresholdPercent
        ) else { return }
        _ = await compactLocalContext()
    }

    private func compactOnDeviceContextIfNeeded() async {
        guard modelRuntime.activeBackend == .foundationApple else { return }
        guard let transcript = await llmRuntime.foundationModelsTranscript() else {
            return
        }
        let turnCount = SessionRebuildHistory.userTurnCount(in: transcript)
        guard turnCount >= SessionRebuildHistory.onDeviceCompactionThreshold,
              let compaction = SessionRebuildHistory.onDeviceCompaction(
                  from: timeline.blocks
              ) else { return }

        timeline.presentCompaction(compaction.summary)
        await profiles.rebuildSession(
            restoringHistory: compaction.history,
            restoringProjection: .empty
        )
        Task {
            await AgentDiagnosticsRecorder.shared.recordCompaction(
                turnCount: turnCount,
                retainedCharacters: compaction.summary.count
            )
        }
    }

    private func performCodex(
        displayText: String,
        promptText: String,
        visibleInTimeline: Bool,
        turnID: TurnID
    ) async {
        presentation.errorMessage = nil
        guard let threadID = conversations.activeThreadID else {
            presentation.errorMessage = "TurboCode could not create the conversation."
            return
        }
        let profile = modelRuntime.activeDynamicProfile
        let tuning = modelRuntime.agentTuning
        // Worker construction belongs to the application factory. The
        // observable store contributes only one immutable configuration value.
        let delegationConfiguration = profile?.usesDelegation == true
            ? modelRuntime.makeSessionConfiguration(workspaceRoot: workspace.root)
            : nil
        let result = await responseCoordinator.performCodex(
            displayText: displayText,
            promptText: promptText,
            visibleInTimeline: visibleInTimeline,
            turnID: turnID,
            turboThreadID: threadID,
            workspaceRoot: workspace.root,
            workspaceName: workspace.root.isEmpty ? nil : workspace.label,
            mode: modelRuntime.orchestratorMode,
            workspaceKind: workspaceKind,
            agentTuning: tuning,
            availableSkills: modelRuntime.resolvedMarkdownSkills,
            pluginTools: modelRuntime.activePluginTools,
            selectedToolIDs: profile?.resolvedToolIDs,
            codexModelID: profile?.codexModelID,
            codexReasoningEffort: profile?.codexReasoningEffort,
            delegationInvoker: invokerFactory.makeDelegateInvoker(
                configuration: delegationConfiguration,
                events: responseCoordinator.modelSessionEvents
            ),
            modelName: modelRuntime.composerModel
        )
        modelRuntime.composerModel = profile?.name
            ?? "Codex · \(codexRuntime.displayName)"
        presentation.errorMessage = result.errorMessage
        if result.touchedConversation {
            conversations.touchThread(id: threadID)
        }
        await refreshSkillsIfNeeded()
        await sessions.persistActiveSession(id: threadID)
    }

    private func performNative(
        displayText: String,
        promptText: String,
        imageAttachments: [ComposerImageAttachment],
        visibleInTimeline: Bool,
        turnID: TurnID
    ) async {
        let conversationID = conversations.activeThreadID
        presentation.runtimeStatus = .ready
        presentation.errorMessage = nil
        let backend = modelRuntime.activeBackend
        let baselineHistory = await foundationModelsHistory()
        let result = await responseCoordinator.performNative(
            displayText: displayText,
            promptText: promptText,
            visibleInTimeline: visibleInTimeline,
            turnID: turnID,
            blocks: timeline.blocks,
            backend: backend,
            mode: modelRuntime.orchestratorMode,
            workspaceKind: workspaceKind,
            workspaceRoot: workspace.root,
            modelName: modelRuntime.composerModel,
            serverURL: backend == .llamaServer
                ? modelRuntime.activeRemoteModel?.url
                : nil,
            imageAttachments: imageAttachments,
            contextChanged: { [weak self] usage in
                guard let self, modelRuntime.activeBackend == .llamaServer else { return }
                presentation.setLlamaContextUsage(usage)
            },
            usageChanged: { [weak self] usage, context in
                guard let self, let usage,
                      conversations.activeThreadID == conversationID else {
                    return
                }
                statistics.record(
                    requestID: turnID.rawValue,
                    backend: backend.rawValue,
                    usage: usage,
                    // Anthropic has no `/props`: its usage is the context.
                    context: context ?? SessionRebuildHistory.providerContextUsage(
                        inputTokens: usage.inputTokens,
                        model: modelRuntime.activeRemoteModel
                    )
                )
            }
        )
        await stageInterruptedTurn(
            from: result,
            baseline: baselineHistory,
            turnID: turnID
        )
        presentation.errorMessage = result.errorMessage
        if result.touchedConversation, let conversationID {
            conversations.touchThread(id: conversationID)
        }
        await refreshSkillsIfNeeded()
        if let conversationID,
           conversations.activeThreadID == conversationID {
            await sessions.persistActiveSession(id: conversationID)
        }
    }

    /// Reads only portable history. Session instructions are rebuilt from the
    /// current profile and must never be copied into a replacement session.
    /// The canonical view is required here so interrupted-turn repair cannot
    /// accidentally make a reversible context exclusion permanent.
    private func foundationModelsHistory() async -> [FoundationModelsTranscriptEntry] {
        guard let transcript = await llmRuntime.foundationModelsCanonicalTranscript() else {
            return []
        }
        return SessionRebuildHistory.prepare(
            transcript,
            keepingHistory: true,
            discardingCapabilityContext: false
        )
    }

    private func stageInterruptedTurn(
        from result: ChatResponseCoordinator.Result,
        baseline: [FoundationModelsTranscriptEntry],
        turnID: TurnID
    ) async {
        guard let interrupted = result.interruptedNativeTurn else { return }
        let current = await foundationModelsHistory()
        interruptedHistoryRestores[turnID] = .pending(
            SessionRebuildHistory.reconcilingInterruptedTurn(
                baseline: baseline,
                current: current,
                prompt: interrupted.prompt,
                reasoning: interrupted.reasoning,
                response: interrupted.assistantText
            )
        )
    }

    /// Rebuilds after the provider adapter releases its session. Removing the
    /// pending value before awaiting would let a concurrent send-now path race
    /// the rebuild, so both callers join the same retained task instead.
    private func reconcileInterruptedTurnIfNeeded(_ turnID: TurnID) async -> Bool {
        guard let restore = interruptedHistoryRestores[turnID] else {
            return true
        }
        let entries: [FoundationModelsTranscriptEntry]
        let task: Task<Bool, Never>
        switch restore {
        case .pending(let pendingEntries):
            entries = pendingEntries
            task = Task { [profiles] in
                await profiles.restoreInterruptedTurnHistory(pendingEntries)
            }
            interruptedHistoryRestores[turnID] = .restoring(
                entries: pendingEntries,
                task: task
            )
        case .restoring(let restoringEntries, let restoringTask):
            entries = restoringEntries
            task = restoringTask
        }

        let restored = await task.value
        if restored {
            interruptedHistoryRestores.removeValue(forKey: turnID)
        } else {
            interruptedHistoryRestores[turnID] = .pending(entries)
        }
        return restored
    }

    private var workspaceKind: String {
        guard !workspace.root.isEmpty else { return "none" }
        let marker = URL(fileURLWithPath: workspace.root).appendingPathComponent(".git")
        return FileManager.default.fileExists(atPath: marker.path) ? "git" : "nonGit"
    }

}

/// Sendable handoff for the result produced inside the detached runtime
/// operation. The coordinator remains the only owner of provider execution.
private actor SteeringResultBox {
    private var storedResult: ChatResponseCoordinator.Result?

    func set(_ result: ChatResponseCoordinator.Result) {
        storedResult = result
    }

    var value: ChatResponseCoordinator.Result? {
        storedResult
    }
}
