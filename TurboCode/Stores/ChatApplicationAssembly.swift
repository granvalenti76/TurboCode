import Foundation

/// Non-observable composition root for the chat application domains.
///
/// Keeping construction here lets `ChatStore` remain a compatibility façade
/// without making its observable lifetime responsible for assembling provider,
/// workspace, persistence, and coordinator graphs.
@MainActor
final class ChatApplicationAssembly {
    let workspaceStore: WorkspaceStore
    let conversationStore: ConversationStore
    let toolInteractionStore: ToolInteractionStore
    let liveToolCallStore: LiveToolCallStore
    let agentActivityStore: AgentActivityStore
    let agentRuntimeProjectionStore: AgentRuntimeProjectionStore
    let backgroundTurnStore: BackgroundTurnStore
    let composerViewModel: ComposerViewModel
    let presentationViewModel: ChatPresentationViewModel
    let timelineStore: ChatTimelineStore
    let workbenchStore: WorkbenchStore
    let reviewDraftStore: ReviewDraftStore
    let codexRuntimeStore: CodexRuntimeStore
    let typeScriptPluginActivationStore: TypeScriptPluginActivationStore
    let modelRuntimeStore: ModelRuntimeStore
    let agentRuntime: AgentRuntime
    let llmRuntime: LLMRuntime
    let responseCoordinator: ChatResponseCoordinator
    let sessionCoordinator: ConversationSessionCoordinator
    let conversationPersistence: ConversationPersistenceService
    let profileSelectionCoordinator: ProfileSelectionCoordinator
    let conversationLifecycleCoordinator: ConversationLifecycleCoordinator
    let workspaceLifecycleCoordinator: WorkspaceLifecycleCoordinator
    let backgroundDelegationCoordinator: BackgroundDelegationCoordinator
    let independentTaskCoordinator: IndependentTaskCoordinator
    let messageSendCoordinator: MessageSendCoordinator
    let steeringCoordinator: SteeringCoordinator
    let editorialDeskAssembly: EditorialDeskAssembly
    let reviewCoordinator: ReviewCoordinator

    /// `llmSessionFactory` replaces the live provider adapters in tests, so
    /// complete turns run through this graph without a server or Codex.
    init(
        conversationRepository: any ConversationRepository,
        gitService: any GitRepositoryServicing,
        diffPatchService: any DiffPatchApplying,
        workspaceDefaults: UserDefaults,
        llmSessionFactory: (any LLMBackendSessionBuilding)? = nil
    ) {
        let toolInteractions = ToolInteractionStore()
        let agentActivity = AgentActivityStore()
        let timeline = ChatTimelineStore()
        let codexRuntime = CodexRuntimeStore()
        let nativeRunner = NativeResponseRunner()
        let reviewDraft = ReviewDraftStore()
        let modelRuntime = ModelRuntimeStore()
        let runtimeProjection = AgentRuntimeProjectionStore()
        let backgroundTurns = BackgroundTurnStore()
        let composer = ComposerViewModel()
        let presentation = ChatPresentationViewModel()
        let statistics = ComposerSessionStatisticsStore(
            presentation: presentation
        )
        let agentRuntime = AgentRuntime { snapshot in
            await runtimeProjection.apply(snapshot)
            await timeline.applyRuntimeSnapshot(snapshot)
            await backgroundTurns.runtimeSnapshotChanged(snapshot)
        }
        timeline.applyRuntimeSnapshot(runtimeProjection.snapshot)
        let liveToolCalls = LiveToolCallStore()
        let llmSessionFactory = llmSessionFactory ?? LiveLLMBackendSessionFactory(
            nativeRunner: nativeRunner,
            codexRuntime: codexRuntime,
            toolCallStreamChanged: { [weak liveToolCalls] event in
                liveToolCalls?.handle(event)
            }
        )
        let llmRuntime = LLMRuntime(
            sessionFactory: llmSessionFactory,
            foundationModelsBootstrap:
                modelRuntime.foundationModelsBootstrapConfiguration
        )
        let titleGenerator = FoundationModelsConversationTitleGenerator()
        let invokerFactory = AgentTaskInvokerFactory()
        let workspace = WorkspaceStore(
            gitService: gitService,
            reviewDraftStore: reviewDraft,
            defaults: workspaceDefaults
        )
        let workbench = WorkbenchStore()
        let conversations = ConversationStore()
        let typeScriptPluginActivation = TypeScriptPluginActivationStore(
            sdkPackageURL: TurboCodeConfig.shared.sdkDirectoryURL
                .appendingPathComponent("@granvalenti", isDirectory: true)
                .appendingPathComponent("turbocode-sdk", isDirectory: true),
            sessionTranscript: {
                let thread = conversations.activeThreadID.flatMap {
                    conversations.conversation(id: $0)
                }
                return TypeScriptPluginSessionTranscript(
                    sessionID: thread?.id,
                    title: thread?.title,
                    blocks: timeline.blocks
                ).jsonValue
            }
        )
        let conversationPersistence = ConversationPersistenceService(
            repository: conversationRepository
        )
        let sessionCoordinator = ConversationSessionCoordinator(
            conversations: conversations,
            timeline: timeline,
            modelRuntime: modelRuntime,
            llmRuntime: llmRuntime,
            runtime: agentRuntime,
            persistence: conversationPersistence,
            statistics: statistics
        )
        let reviewCoordinator = ReviewCoordinator(
            timeline: timeline,
            workbench: workbench,
            workspace: workspace,
            gitService: gitService,
            diffPatchService: diffPatchService
        )
        let responseCoordinator = ChatResponseCoordinator(
            timeline: timeline,
            toolInteractions: toolInteractions,
            agentActivity: agentActivity,
            agentRuntime: agentRuntime,
            llmRuntime: llmRuntime,
            reviewCoordinator: reviewCoordinator,
            workspaceNameProvider: {
                workspace.label.isEmpty ? nil : workspace.label
            },
            activityPresentationRequested: {
                workbench.rightPanelMode = .activity
            }
        )
        let steeringCoordinator = SteeringCoordinator(
            runtime: agentRuntime,
            llmRuntime: llmRuntime,
            interrupt: { [weak llmRuntime] turnID in
                await llmRuntime?.interrupt(turnID: turnID)
            },
            prepareNativeDelivery: { [weak responseCoordinator] turnID, text, metadata, model in
                responseCoordinator?.beginSteeringSegment(
                    turnID: turnID,
                    displayText: text,
                    metadata: metadata,
                    model: model
                ) ?? false
            },
            persist: { [weak sessionCoordinator, weak conversations] in
                guard let sessionCoordinator,
                      let threadID = conversations?.activeThreadID else { return }
                await sessionCoordinator.persistActiveSession(id: threadID)
            }
        )
        responseCoordinator.steeringAtToolBoundary = { [weak steeringCoordinator] in
            await steeringCoordinator?.claimAtToolBoundary()
        }
        let profileSelectionCoordinator = ProfileSelectionCoordinator(
            modelRuntime: modelRuntime,
            codexRuntime: codexRuntime,
            conversations: conversations,
            timeline: timeline,
            workspace: workspace,
            presentation: presentation,
            agentRuntime: agentRuntime,
            llmRuntime: llmRuntime,
            runtimeProjection: runtimeProjection,
            responseCoordinator: responseCoordinator,
            statistics: statistics
        )
        let backgroundDelegationCoordinator = BackgroundDelegationCoordinator(
            supervisor: DelegatedTaskSupervisor(),
            runtime: agentRuntime,
            responseCoordinator: responseCoordinator,
            modelRuntime: modelRuntime,
            conversations: conversations,
            timeline: timeline,
            codexRuntime: codexRuntime,
            persistence: conversationPersistence,
            sessions: sessionCoordinator,
            profiles: profileSelectionCoordinator
        )
        responseCoordinator.setBackgroundTaskSubmission {
            [weak backgroundDelegationCoordinator] envelope, invoker, parentTurnID in
            guard let backgroundDelegationCoordinator else {
                throw DelegatedTaskSupervisorError.missingOriginatingConversation
            }
            return try await backgroundDelegationCoordinator.submitToolTask(
                envelope: envelope,
                invoker: invoker,
                parentTurnID: parentTurnID
            )
        }
        let transitionBarrier = RuntimeTransitionBarrier(
            runtime: agentRuntime,
            profiles: profileSelectionCoordinator,
            checkpoint: { [weak sessionCoordinator, weak conversations] in
                guard let sessionCoordinator,
                      let threadID = conversations?.activeThreadID else { return }
                await sessionCoordinator.persistActiveSession(id: threadID)
            }
        )
        // Weak back edge: the barrier checkpoints through the session
        // coordinator, which in turn must refuse saves during a change.
        sessionCoordinator.observeContextChanges { [weak transitionBarrier] in
            ConversationSessionCoordinator.ContextChangeState(
                isChanging: transitionBarrier?.isChangingContext ?? false,
                generation: transitionBarrier?.contextGeneration ?? 0
            )
        }
        let conversationLifecycleCoordinator = ConversationLifecycleCoordinator(
            conversations: conversations,
            timeline: timeline,
            activity: agentActivity,
            workbench: workbench,
            workspace: workspace,
            composer: composer,
            reviewDrafts: reviewDraft,
            presentation: presentation,
            runtime: agentRuntime,
            profiles: profileSelectionCoordinator,
            sessions: sessionCoordinator,
            transitionBarrier: transitionBarrier,
            statistics: statistics
        )
        let workspaceLifecycleCoordinator = WorkspaceLifecycleCoordinator(
            workspace: workspace,
            conversations: conversations,
            timeline: timeline,
            activity: agentActivity,
            workbench: workbench,
            presentation: presentation,
            runtime: agentRuntime,
            profiles: profileSelectionCoordinator,
            sessions: sessionCoordinator,
            transitionBarrier: transitionBarrier
        )
        let independentTaskCoordinator = IndependentTaskCoordinator(
            runtime: agentRuntime,
            runtimeProjection: runtimeProjection,
            responseCoordinator: responseCoordinator,
            invokerFactory: invokerFactory,
            modelRuntime: modelRuntime,
            conversations: conversations,
            timeline: timeline,
            codexRuntime: codexRuntime,
            workspace: workspace,
            presentation: presentation,
            sessions: sessionCoordinator,
            profiles: profileSelectionCoordinator,
            lifecycle: conversationLifecycleCoordinator,
            background: backgroundDelegationCoordinator
        )
        let messageSendCoordinator = MessageSendCoordinator(
            runtime: agentRuntime,
            llmRuntime: llmRuntime,
            titleGenerator: titleGenerator,
            invokerFactory: invokerFactory,
            runtimeProjection: runtimeProjection,
            responseCoordinator: responseCoordinator,
            modelRuntime: modelRuntime,
            codexRuntime: codexRuntime,
            conversations: conversations,
            timeline: timeline,
            workspace: workspace,
            presentation: presentation,
            sessions: sessionCoordinator,
            profiles: profileSelectionCoordinator,
            lifecycle: conversationLifecycleCoordinator,
            steering: steeringCoordinator,
            statistics: statistics
        )
        steeringCoordinator.setDeliveryHandler { [weak messageSendCoordinator] batch, requests in
            guard let messageSendCoordinator else { return .uncertain }
            return await messageSendCoordinator.deliverSteering(
                batch: batch,
                requests: requests
            )
        }

        self.workspaceStore = workspace
        self.conversationStore = conversations
        self.toolInteractionStore = toolInteractions
        self.liveToolCallStore = liveToolCalls
        self.agentActivityStore = agentActivity
        self.agentRuntimeProjectionStore = runtimeProjection
        self.backgroundTurnStore = backgroundTurns
        self.composerViewModel = composer
        self.presentationViewModel = presentation
        self.timelineStore = timeline
        self.workbenchStore = workbench
        self.reviewDraftStore = reviewDraft
        self.codexRuntimeStore = codexRuntime
        self.typeScriptPluginActivationStore = typeScriptPluginActivation
        self.modelRuntimeStore = modelRuntime
        self.agentRuntime = agentRuntime
        self.llmRuntime = llmRuntime
        self.responseCoordinator = responseCoordinator
        self.sessionCoordinator = sessionCoordinator
        self.conversationPersistence = conversationPersistence
        self.profileSelectionCoordinator = profileSelectionCoordinator
        self.conversationLifecycleCoordinator = conversationLifecycleCoordinator
        self.workspaceLifecycleCoordinator = workspaceLifecycleCoordinator
        self.backgroundDelegationCoordinator = backgroundDelegationCoordinator
        self.independentTaskCoordinator = independentTaskCoordinator
        self.messageSendCoordinator = messageSendCoordinator
        self.steeringCoordinator = steeringCoordinator
        self.editorialDeskAssembly = EditorialDeskAssembly(
            runtime: llmRuntime,
            modelRuntime: modelRuntime,
            codexRuntime: codexRuntime,
            messageSender: messageSendCoordinator
        )
        self.reviewCoordinator = reviewCoordinator
    }
}
