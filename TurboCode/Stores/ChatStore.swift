import Foundation
import AppKit
import Observation
import OSLog

/// Temporary, non-invasive status shown after a local context compaction.
public struct LocalCompactionNotice: Equatable, Sendable {
    public let sourceCharacters: Int
    public let retainedCharacters: Int

    public init(sourceCharacters: Int, retainedCharacters: Int) {
        self.sourceCharacters = sourceCharacters
        self.retainedCharacters = retainedCharacters
    }
}

/// Application-level façade that composes the independent chat domains.
///
/// State and provider behavior belong to the injected stores/coordinators.
/// This type retains cross-domain use cases and the stable API consumed by
/// existing views while those views migrate to narrower dependencies.
@MainActor
@Observable
public final class ChatStore {
    /// Shared instance used by App Intents (runs in-process on macOS).
    public static var shared: ChatStore!

    // MARK: - Properties
    /// UI projection of runtime-owned work. Response and `/task` operations
    /// arrive as immutable snapshots; the UI never observes the runtime task.
    /// Codex handoff remains a separate transition until that profile boundary
    /// is extracted in a later slice.
    public var busy: Bool {
        agentRuntimeProjectionStore.hasActiveOperation
            || presentationViewModel.isProfileTransitioning
            || demoSessionPlayer.isPlaying
    }

    /// Value-only steering projection for the composer card. Delivery state is
    /// owned by `AgentRuntime`; the facade exposes it without a second queue.
    var steeringRequests: [SteeringRequest] {
        agentRuntimeProjectionStore.snapshot.steering.requests
    }

    /// Keeps detached plugin surfaces associated with their timeline block.
    /// The receipt is intentionally in-memory only: closing a detached window
    /// can restore the exact widget without adding window state to sessions.
    public private(set) var detachedPluginWidgets: [String: TypeScriptPluginWidgetReceipt] = [:]

    public func detachPluginWidget(
        _ widget: TypeScriptPluginWidgetReceipt,
        blockID: String
    ) {
        detachedPluginWidgets[blockID] = widget
    }

    public func restorePluginWidget(blockID: String) {
        detachedPluginWidgets.removeValue(forKey: blockID)
    }

    public func isPluginWidgetDetached(blockID: String) -> Bool {
        detachedPluginWidgets[blockID] != nil
    }

    public func detachedPluginWidget(for blockID: String) -> TypeScriptPluginWidgetReceipt? {
        detachedPluginWidgets[blockID]
    }
#if DEBUG
    public var benchmarkRunning: Bool = false
    public var benchmarkStatus: String?
#endif

    /// Compatibility-internal error channel while send and transition use
    /// cases still migrate out of this facade. Views observe the narrower
    /// presentation model directly.
    private var error: String? {
        get { presentationViewModel.errorMessage }
        set { presentationViewModel.errorMessage = newValue }
    }

    // Orchestrator mode
    public var orchestratorMode: OrchestratorMode {
        modelRuntimeStore.orchestratorMode
    }

    /// Changes the routing mode as one awaited runtime transition. Swift
    /// property setters cannot suspend, so keeping mutation in a method avoids
    /// an untracked Task racing the next profile or send action.
    public func setOrchestratorMode(_ mode: OrchestratorMode) async {
        await profileSelectionCoordinator.setOrchestratorMode(mode)
    }

    /// Compatibility forwarders keep the existing view and intent surface
    /// stable while construction lives in the non-observable assembly.
    private let assembly: ChatApplicationAssembly
    private let workspaceFilePreviewService = WorkspaceFilePreviewService()
    /// Replays scripted marketing sessions (Developer ▸ Demo Sessions). It
    /// feeds the same presentation stores as a real turn and nothing else.
    let demoSessionPlayer: DemoSessionPlayer
    var workspaceStore: WorkspaceStore { assembly.workspaceStore }
    var conversationStore: ConversationStore { assembly.conversationStore }
    var toolInteractionStore: ToolInteractionStore { assembly.toolInteractionStore }
    var agentActivityStore: AgentActivityStore { assembly.agentActivityStore }
    var liveToolCallStore: LiveToolCallStore { assembly.liveToolCallStore }

    /// Side answers to progress questions asked during a turn. Built here
    /// because its input is the facade's own live projection of the turn.
    @ObservationIgnored
    private(set) lazy var turnStatusStore = TurnStatusStore(
        assistant: FoundationModelsTurnStatusAssistant(),
        context: { [weak self] in self?.turnStatusContext() }
    )

    /// Nil when a side answer makes no sense: nothing is running, or the
    /// on-device model is the one working and cannot also be the observer.
    /// Also feeds the live reasoning caption, which has the same limits.
    func turnStatusContext() -> TurnStatusContext? {
        guard busy, activeBackend != .foundationApple else { return nil }
        return TurnStatusContext(
            lastUserMessage: blocks.last { $0.kind == .user }?.text ?? "",
            reasoning: liveReasoning,
            assistantText: liveAssistant,
            toolCalls: liveToolCallStore.calls
        )
    }
    var agentRuntimeProjectionStore: AgentRuntimeProjectionStore {
        assembly.agentRuntimeProjectionStore
    }
    var backgroundTurnStore: BackgroundTurnStore { assembly.backgroundTurnStore }
    var composerViewModel: ComposerViewModel { assembly.composerViewModel }
    var presentationViewModel: ChatPresentationViewModel {
        assembly.presentationViewModel
    }
    var timelineStore: ChatTimelineStore { assembly.timelineStore }
    var workbenchStore: WorkbenchStore { assembly.workbenchStore }
    var reviewDraftStore: ReviewDraftStore { assembly.reviewDraftStore }
    var codexRuntimeStore: CodexRuntimeStore { assembly.codexRuntimeStore }
    var typeScriptPluginActivationStore: TypeScriptPluginActivationStore {
        assembly.typeScriptPluginActivationStore
    }
    var modelRuntimeStore: ModelRuntimeStore { assembly.modelRuntimeStore }
    var agentRuntime: AgentRuntime { assembly.agentRuntime }
    private var llmRuntime: LLMRuntime { assembly.llmRuntime }
    var responseCoordinator: ChatResponseCoordinator {
        assembly.responseCoordinator
    }
    private var sessionCoordinator: ConversationSessionCoordinator {
        assembly.sessionCoordinator
    }
    private var conversationPersistence: ConversationPersistenceService {
        assembly.conversationPersistence
    }
    private var profileSelectionCoordinator: ProfileSelectionCoordinator {
        assembly.profileSelectionCoordinator
    }
    private var conversationLifecycleCoordinator: ConversationLifecycleCoordinator {
        assembly.conversationLifecycleCoordinator
    }
    private var workspaceLifecycleCoordinator: WorkspaceLifecycleCoordinator {
        assembly.workspaceLifecycleCoordinator
    }
    private var independentTaskCoordinator: IndependentTaskCoordinator {
        assembly.independentTaskCoordinator
    }
    private var messageSendCoordinator: MessageSendCoordinator {
        assembly.messageSendCoordinator
    }
    /// Composition-only bridge for the isolated Editorial Desk. The feature
    /// receives its narrow ports rather than the ChatStore facade itself.
    var editorialDeskAssembly: EditorialDeskAssembly {
        assembly.editorialDeskAssembly
    }
    private var reviewCoordinator: ReviewCoordinator {
        assembly.reviewCoordinator
    }

    /// Composition-only command router. Command parsing and dispatch live in
    /// the composer service; this facade property only wires those actions to
    /// the existing application coordinators without owning their logic.
    @ObservationIgnored
    private(set) lazy var composerCommandRouter: ComposerCommandRouter = {
        ComposerCommandRouter(
            actions: ComposerCommandActions(
                openDocumentation: { [weak self] in
                    await self?.openDocumentation()
                },
                compact: { [weak self] in
                    await self?.compactContext()
                },
                reload: { [weak self] in
                    await self?.reloadPluginsPreservingSession()
                },
                runTask: { [weak self] goal in
                    await self?.runIndependentTask(goal)
                },
                reportError: { [weak self] message in
                    self?.presentComposerError(message)
                }
            )
        )
    }()
    // MARK: - Onboarding

    /// Present while `models.json` is missing; the workbench shows it as the
    /// first-launch sheet and clears it when the user finishes or postpones.
    var firstLaunchOnboarding: FirstLaunchOnboardingStore?

    /// Ensures the current `~/.turbocode/` layout exists and applies additive migrations.
    public func ensureOnboarding() async {
        do {
            // Read before onboarding: a missing catalog is the signal for the
            // first-launch sheet, and only the sheet's confirmation writes it.
            let needsModelSetup = TurboCodeConfig.shared.needsModelSetup
            try TurboCodeConfig.shared.performOnboarding(deferModelCatalog: needsModelSetup)
            if needsModelSetup, firstLaunchOnboarding == nil {
                let onboarding = FirstLaunchOnboardingStore(
                    onComplete: { [weak self] _ in
                        self?.firstLaunchOnboarding = nil
                        // Rebind the composer to the chosen endpoint instead
                        // of the in-memory default used until now.
                        await self?.reloadRemoteModels()
                    },
                    onDismiss: { [weak self] in
                        self?.firstLaunchOnboarding = nil
                    }
                )
                firstLaunchOnboarding = onboarding
                // Scan while the welcome page is read.
                onboarding.scan()
            }
            if let sdkSource = TypeScriptPluginProjectService.liveSDKSourceURL() {
                _ = try TypeScriptPluginProjectService.live().bootstrapSDK(
                    from: sdkSource
                )
            }
            modelRuntimeStore.applyOnboarding(
                tuning: try TurboCodeConfig.shared.loadAgentTuning(),
                workspaceRoot: workspaceRoot
            )
            // Keep the process gate and provider snapshot aligned with the
            // persisted setting before any session is rebuilt or used.
            let pluginsEnabled = modelRuntimeStore
                .agentTuning
                .experimental
                .thirdPartyPluginsEnabled
            await typeScriptPluginActivationStore.setEnabled(pluginsEnabled)
        } catch {
            print("[TurboCode] Onboarding failed: \(error.localizedDescription)")
        }
        do {
            try ProductDocumentationStore.live.installBundledDocumentation()
        } catch {
            print("[TurboCode] Documentation installation failed: \(error.localizedDescription)")
        }
    }
    public convenience init() {
        self.init(conversationRepository: DiskConversationRepository())
    }

    init(
        conversationRepository: any ConversationRepository,
        gitService: any GitRepositoryServicing = GitDiffService(),
        diffPatchService: any DiffPatchApplying = DiffPatchService(),
        workspaceDefaults: UserDefaults = .standard
    ) {
        self.assembly = ChatApplicationAssembly(
            conversationRepository: conversationRepository,
            gitService: gitService,
            diffPatchService: diffPatchService,
            workspaceDefaults: workspaceDefaults
        )
        self.demoSessionPlayer = DemoSessionPlayer(
            timeline: assembly.timelineStore,
            tools: assembly.toolInteractionStore
        )
    }

    /// Switch inference backend and rebuild the session, preserving user and
    /// assistant turns while removing model-specific transport entries.
    /// In the experimental compatibility mode the backend is always Apple
    /// on-device, so direct backend switching has no effect.
    public func switchBackend(to backend: ModelBackend) async {
        await profileSelectionCoordinator.switchBackend(to: backend)
    }

    public func switchRemoteModel(to id: String) async {
        await profileSelectionCoordinator.switchRemoteModel(to: id)
    }

    /// Selects Codex immediately, then verifies ChatGPT authentication and
    /// Luna availability in the background. Connection failure is a runtime
    /// state, not a reason to silently revert the user's menu selection.
    func selectCodexProfile(
        modelID: String? = nil,
        dynamicProfileID: UUID? = nil
    ) async {
        await profileSelectionCoordinator.selectCodexProfile(
            modelID: modelID,
            dynamicProfileID: dynamicProfileID
        )
    }

    /// Starts a cancellable Codex selection for UI callers. A later model
    /// choice supersedes the previous request instead of allowing an older
    /// App Server lookup to win after its await completes.
    @discardableResult
    func scheduleCodexProfileSelection(
        modelID: String? = nil,
        dynamicProfileID: UUID? = nil
    ) -> Task<Void, Never> {
        profileSelectionCoordinator.scheduleCodexProfileSelection(
            modelID: modelID,
            dynamicProfileID: dynamicProfileID
        )
    }

    /// Compatibility entry point for callers that only need to request a
    /// selection and do not need to await its completion.
    func requestCodexProfileSelection(
        modelID: String? = nil,
        dynamicProfileID: UUID? = nil
    ) {
        scheduleCodexProfileSelection(
            modelID: modelID,
            dynamicProfileID: dynamicProfileID
        )
    }

    /// Rechecks the App Server and Luna catalog without changing the selected
    /// profile. This is used by the visible Retry action after runtime errors.
    func retryCodexConnection() {
        profileSelectionCoordinator.retryCodexConnection()
    }

    /// Starts ChatGPT OAuth through App Server, opens the system default
    /// browser, and automatically finishes setup when the callback arrives.
    func signInToCodex() {
        profileSelectionCoordinator.signInToCodex()
    }

    func reopenCodexLoginPage() {
        profileSelectionCoordinator.reopenCodexLoginPage()
    }

    func selectBuiltInProfile(
        _ id: ProfileBaseModelID,
        reasoning: ReasoningEffort? = nil,
        codexReasoning: CodexReasoningEffort? = nil
    ) async {
        await profileSelectionCoordinator.selectBuiltInProfile(
            id, reasoning: reasoning, codexReasoning: codexReasoning
        )
    }

    func selectBuiltInProfileWithReasoningOff(_ id: ProfileBaseModelID) async {
        await profileSelectionCoordinator.selectBuiltInProfileWithReasoningOff(id)
    }

    func selectBuiltInProfile(_ id: ProfileBaseModelID, serverReasoningLevel level: String) async {
        await profileSelectionCoordinator.selectBuiltInProfile(id, serverReasoningLevel: level)
    }

    /// Reflect a persisted label edit without rebuilding the provider session.
    func updateRemoteModelDisplayName(id: String, name: String) {
        modelRuntimeStore.updateRemoteModelDisplayName(id: id, name: name)
    }

    func configureCodexDefaultModel(id: String) {
        guard !busy else { return }
        let isDirectCodex = activeBackend == .codex && activeDynamicProfileID == nil
        codexRuntimeStore.configureDefaultModel(id: id, updateActiveModel: isDirectCodex)
        if isDirectCodex {
            modelRuntimeStore.composerModel = "Codex · \(codexRuntimeStore.displayName)"
        }
    }

    func selectDynamicProfile(_ id: UUID) async {
        await profileSelectionCoordinator.selectDynamicProfile(id)
    }

    /// Enables the experimental Llama-only router and rebuilds the released
    /// provider session with the selected capability boundary.
    func setDynamicRoutingEnabled(_ enabled: Bool) async {
        guard !busy, !modelRuntimeStore.isDynamicRouting,
              modelRuntimeStore.dynamicRoutingSupported || !enabled else {
            return
        }
        guard modelRuntimeStore.setDynamicRoutingEnabled(enabled) else { return }
        await profileSelectionCoordinator.rebuildSession(
            discardingCapabilityContext: false
        )
    }

    /// Enables the optional AnchorSignal product surface. Model installation
    /// and specialization are completed by Settings before this command runs.
    func setDynamicRoutingFeatureEnabled(_ enabled: Bool) async {
        guard !busy, !modelRuntimeStore.isDynamicRouting else { return }
        let wasActive = modelRuntimeStore.dynamicRoutingSupported
            && modelRuntimeStore.dynamicRoutingEnabled
        guard modelRuntimeStore.setDynamicRoutingFeatureEnabled(enabled) else {
            return
        }
        if enabled {
            // The Settings switch enables the feature itself. The composer can
            // still return to Profile without uninstalling the prepared model.
            _ = modelRuntimeStore.setDynamicRoutingEnabled(true)
        }
        let isActive = modelRuntimeStore.dynamicRoutingSupported
            && modelRuntimeStore.dynamicRoutingEnabled
        if wasActive || isActive {
            await profileSelectionCoordinator.rebuildSession(
                discardingCapabilityContext: false
            )
        }
    }

    /// Selects a profile with `delegate_task` as one atomic runtime change.
    ///
    /// The historical global "orchestrator" mode is the on-device compatibility
    /// path; production coordinator profiles run in standalone transport mode.
    /// Centralizing this transition keeps that implementation detail out of UI.
    func selectCoordinatorProfile(_ id: UUID) async {
        await profileSelectionCoordinator.selectCoordinatorProfile(id)
    }

    /// Leaves a custom profile and returns to the current built-in model.
    func selectDirectExecution() async {
        await profileSelectionCoordinator.selectDirectExecution()
    }

    func reloadDynamicProfiles(selecting id: UUID? = nil) async {
        await profileSelectionCoordinator.reloadDynamicProfiles(selecting: id)
    }

    /// Refreshes profile metadata without rebuilding the active provider
    /// session. Composer-owned `/reload` uses this non-invalidating path.
    func reloadProfilesPreservingSession() async {
        await profileSelectionCoordinator.reloadDynamicProfilesPreservingSession()
    }

    /// Restarts plugin processes and refreshes their manifest/tool snapshot
    /// without discarding the visible conversation. `/reload` uses this path
    /// so a newly copied or edited plugin becomes available immediately.
    func reloadPluginsPreservingSession() async {
        await profileSelectionCoordinator.reloadDynamicProfilesPreservingSession()
        await typeScriptPluginActivationStore.shutdown()
        await discoverAndActivateTypeScriptPlugins()
        modelRuntimeStore.setActivePluginTools(
            await typeScriptPluginActivationStore.activeTools()
        )
        await profileSelectionCoordinator.rebuildSession(
            discardingCapabilityContext: true
        )
    }

    public func reloadRemoteModels() async {
        await profileSelectionCoordinator.reloadRemoteModels()
    }

    public func isConfigured(_ model: RemoteModelConfig) -> Bool {
        modelRuntimeStore.isConfigured(model)
    }

    func setReasoningEffort(_ effort: ReasoningEffort) async {
        await profileSelectionCoordinator.setReasoningEffort(effort)
    }

    func setCodexReasoningEffort(_ effort: CodexReasoningEffort) {
        codexRuntimeStore.setReasoningEffort(effort)
    }

    /// Rebuild the session preserving conversation history. Capability changes
    /// keep visible turns but discard stale tool, reasoning, and skill state.
    /// Pass `keepingHistory: false` to start a fresh session (new thread).
    private func rebuildSession(
        keepingHistory: Bool = true,
        discardingCapabilityContext: Bool = false,
        restoringHistory: [FoundationModelsTranscriptEntry]? = nil,
        restoringProjection: TranscriptContextProjection? = nil
    ) async {
        await profileSelectionCoordinator.rebuildSession(
            keepingHistory: keepingHistory,
            discardingCapabilityContext: discardingCapabilityContext,
            restoringHistory: restoringHistory,
            restoringProjection: restoringProjection
        )
    }

    // MARK: - Actions

    /// Applies a provider-neutral activity event on the UI actor.
    ///
    /// A new delegation opens the native inspector once. Later phase changes
    /// never reopen a panel the user deliberately closed.
    func handleAgentActivityEvent(_ event: AgentActivityRuntimeEvent) {
        responseCoordinator.agentActivityChanged(event)
        if case .started = event {
            workbenchStore.rightPanelMode = .activity
        }
    }

    public func selectThread(_ id: String) async {
        guard await openWithoutInterruptingTurn(id) else { return }
        await conversationLifecycleCoordinator.selectThread(id)
    }

    /// Opens a conversation as one navigation transition. Restoring first keeps
    /// SwiftUI from building the previous, potentially large timeline merely to
    /// replace it one run-loop later when leaving a utility destination.
    public func openThread(_ id: String) async {
        // A demo replay writes into the visible timeline; leaving its chat
        // must end it, or it would keep writing into the session opened next.
        if id != activeThreadId { demoSessionPlayer.stop() }
        guard await openWithoutInterruptingTurn(id) else { return }
        await conversationLifecycleCoordinator.openThread(id)
        backgroundTurnStore.markSeen(id)
    }

    /// While a turn runs, navigation must not install another chat: that
    /// would cancel the turn. Returns true when the caller should open `id`
    /// normally; otherwise the running chat or a read-only preview is shown.
    private func openWithoutInterruptingTurn(_ id: String) async -> Bool {
        let turns = backgroundTurnStore
        switch BackgroundTurnPolicy.openDecision(target: id, runningThreadID: turns.runningThreadID) {
        case .open:
            turns.endPreview()
            return true
        case .returnToRunning:
            turns.endPreview()
            turns.markSeen(id)
            setRoute(.chat)
            return false
        case .preview:
            guard case .loaded(let snapshot) = await sessionCoordinator.load(id: id) else {
                // A missing or unreadable file must not interrupt the turn
                // either; the user can open it once the turn is done.
                presentationViewModel.errorMessage =
                    "This chat can be opened when the running reply has finished."
                return false
            }
            turns.beginPreview(threadID: id, blocks: snapshot.blocks)
            setRoute(.chat)
            return false
        }
    }

    /// The chat on screen: a read-only preview when one is open, otherwise
    /// the installed chat. The sidebar highlights this one.
    public var displayedThreadID: String? {
        backgroundTurnStore.previewThreadID ?? activeThreadId
    }

    func sidebarActivity(for threadID: String) -> ThreadRowActivity {
        if backgroundTurnStore.runningThreadID == threadID { return .running }
        if backgroundTurnStore.unreadThreadIDs.contains(threadID) { return .unread }
        return .idle
    }

    @ObservationIgnored private var replyNotifications: ReplyNotificationService?

    /// Connects unseen turn endings to system notifications. Called once by
    /// the app after settings load; settings are read when a turn ends, so
    /// toggling them takes effect immediately.
    func attachReplyNotifications(settings: SettingsStore) {
        guard replyNotifications == nil else { return }
        let service = ReplyNotificationService()
        service.openThread = { [weak self] id in
            Task { await self?.revealThreadFromNotification(id) }
        }
        replyNotifications = service
        backgroundTurnStore.isAppActive = { NSApp.isActive }
        backgroundTurnStore.turnFinishedInBackground = { [weak self, weak settings] threadID, outcome in
            guard let self, let settings, settings.replyNotificationsEnabled else { return }
            // The live timeline still belongs to the finished chat: previews
            // never install another one, so its last answer is the reply.
            let reply = self.timelineStore.blocks.last { $0.kind == .assistant }?.text
            let content = ReplyNotificationContent(
                chatTitle: self.conversationStore.conversation(id: threadID)?.title ?? "TurboCode",
                outcome: outcome,
                reply: reply,
                includeExcerpt: settings.replyNotificationExcerptEnabled
            )
            service.post(content, threadID: threadID)
        }
    }

    /// Opens the chat of a clicked notification. The chat may belong to the
    /// other domain (Coding vs Studio) than the sidebar shows; the domain is
    /// switched without opening its most recent chat first, so only this one
    /// is installed.
    func revealThreadFromNotification(_ id: String) async {
        guard let conversation = conversationStore.conversation(id: id) else {
            ReplyNotificationService.log.error("Clicked chat \(id, privacy: .public) no longer exists")
            return
        }
        if conversation.domain != conversationStore.activeDomain {
            conversationStore.activeDomain = conversation.domain
            UserDefaults.standard.set(conversation.domain.rawValue, forKey: Self.activeDomainKey)
            selectedProject = nil
        }
        await openThread(id)
        setRoute(.chat)
        ReplyNotificationService.log.info(
            "Opened \(id, privacy: .public); active is \(self.activeThreadId ?? "none", privacy: .public)"
        )
    }

    /// Leaves a read-only preview and shows the chat whose turn is running.
    public func returnToRunningThread() {
        guard let running = backgroundTurnStore.runningThreadID else {
            backgroundTurnStore.endPreview()
            return
        }
        backgroundTurnStore.endPreview()
        backgroundTurnStore.markSeen(running)
        setRoute(.chat)
    }

    // MARK: Coding | Cowork

    private static let activeDomainKey = "activeSessionDomain"

    public var activeDomain: SessionDomain { conversationStore.activeDomain }

    /// The open session, if any, as an immutable value for presentation.
    public var activeConversation: Conversation? {
        guard let id = conversationStore.activeThreadID else { return nil }
        return conversationStore.threads.first { $0.id == id }
    }

    /// Switches the sidebar domain. The open session belongs to the other
    /// domain, so the most recent session of the new domain opens instead, or
    /// a new empty one when the domain has none yet.
    public func setActiveDomain(_ domain: SessionDomain) async {
        guard domain != conversationStore.activeDomain else { return }
        conversationStore.activeDomain = domain
        UserDefaults.standard.set(domain.rawValue, forKey: Self.activeDomainKey)
        selectedProject = nil
        // The artifact library belongs to Cowork; leaving the domain must not
        // strand the main view on a destination the sidebar no longer offers.
        if route == .artifacts { setRoute(.chat) }
        if domain != .cowork {
            workbenchStore.setCoworkArtifactsExpanded(false)
            if workbenchStore.rightPanelMode == .artifacts {
                workbenchStore.rightPanelMode = nil
            }
        }
        if let recent = sortedThreads.first {
            await openThread(recent.id)
        } else {
            await createThread()
        }
    }

    /// Restores the last sidebar domain at launch; `allowsCowork` is false
    /// when Cowork is disabled or not installed, which forces Coding.
    public func restoreActiveDomain(allowsCowork: Bool) {
        let saved = UserDefaults.standard.string(forKey: Self.activeDomainKey)
            .flatMap(SessionDomain.init(rawValue:)) ?? .coding
        conversationStore.activeDomain = allowsCowork ? saved : .coding
    }

    /// Attaches (or with `nil` detaches) the Mac folder the active Cowork
    /// session shares read-only. The session is rebuilt so its instructions
    /// state whether /work exists; the VM remounts on its next command.
    public func setCoworkFolder(_ folder: URL?) async throws {
        guard let conversation = activeConversation, conversation.domain == .cowork else { return }
        // Remounting restarts the VM, which would kill a running command.
        guard !busy else { throw CoworkFolderError.agentIsWorking }
        let path = try folder.map { try CoworkMountPlan.validatedInputFolder($0) }
        conversationStore.setCoworkFolder(path, for: conversation.id)
        await persistConversationMetadata(for: conversation.id)
        _ = await profileSelectionCoordinator.rebuildSession()
    }

    /// The facade extension lives in another file and cannot reach the
    /// private coordinator, so the session's skill catalog is exposed here.
    var activeSkillCatalog: [TurboCodeSkillDefinition] {
        profileSelectionCoordinator.activeSkillCatalog()
    }

    /// Turns a built-in connector on or off for the active session and
    /// rebuilds the session, because its tool list is fixed when it is built.
    /// Refused while the agent works: a rebuild would cut the running turn.
    /// Returns whether the change was applied.
    ///
    /// A new chat has no session until its first message. The session is
    /// created here instead, so a connector can be chosen before writing
    /// anything rather than after a throwaway first message.
    @discardableResult
    func setConnector(_ id: String, enabled: Bool) async -> Bool {
        guard !busy else { return false }
        if activeConversation == nil { await ensureActiveThread() }
        guard let conversation = activeConversation,
              let connector = MCPConnectorCatalog.connector(id: id),
              connector.domains.contains(conversation.domain) else { return false }
        conversationStore.setConnectors(
            MCPConnectorCatalog.ids(conversation.connectors, setting: id, enabled: enabled),
            for: conversation.id
        )
        await persistConversationMetadata(for: conversation.id)
        _ = await profileSelectionCoordinator.rebuildSession()
        return true
    }

    /// Turns the built-in System Prompt Builder skill on or off for the
    /// active session. Same rules as `setConnector` (no change mid-turn, the
    /// session is rebuilt), but Coding only: its save tool writes to the
    /// prompt library on the Mac, which a Studio session must never do.
    @discardableResult
    func setSystemPromptBuilder(enabled: Bool) async -> Bool {
        guard !busy else { return false }
        if activeConversation == nil { await ensureActiveThread() }
        guard let conversation = activeConversation,
              conversation.domain == .coding else { return false }
        conversationStore.setConnectors(
            MCPConnectorCatalog.ids(
                conversation.connectors,
                setting: SystemPromptBuilderFeature.id,
                enabled: enabled
            ),
            for: conversation.id
        )
        await persistConversationMetadata(for: conversation.id)
        _ = await profileSelectionCoordinator.rebuildSession()
        return true
    }

    /// Turns Web Search on or off for the active session, in Coding and
    /// Studio alike. Same rules as `setConnector`: no change mid-turn, and the
    /// session is rebuilt with or without `web_search`. Refused without a
    /// configured provider, so the stored switch never claims a tool the
    /// session lacks.
    @discardableResult
    func setWebSearch(enabled: Bool) async -> Bool {
        guard !busy else { return false }
        guard !enabled || WebSearchFeature.isAvailable else { return false }
        if activeConversation == nil { await ensureActiveThread() }
        guard let conversation = activeConversation else { return false }
        conversationStore.setConnectors(
            MCPConnectorCatalog.ids(
                conversation.connectors,
                setting: WebSearchFeature.id,
                enabled: enabled
            ),
            for: conversation.id
        )
        await persistConversationMetadata(for: conversation.id)
        _ = await profileSelectionCoordinator.rebuildSession()
        return true
    }

    // MARK: System prompt trials

    /// Opens a new chat, in the kind of session the user is in, that runs a
    /// saved prompt instead of its profile's. Nothing else changes: other
    /// chats and the profile keep their prompt until the user adopts this
    /// one. Refused while a turn runs, because a new chat would cut it.
    @discardableResult
    func startPromptTrial(_ record: SystemPromptRecord) async -> Bool {
        guard !busy, backgroundTurnStore.runningThreadID == nil else { return false }
        await createThread(title: "Try: \(record.name)")
        guard let conversation = activeConversation else { return false }
        conversationStore.setPromptTrial(
            PromptTrial(promptID: record.id.uuidString, version: record.version),
            for: conversation.id
        )
        await persistConversationMetadata(for: conversation.id)
        _ = await profileSelectionCoordinator.rebuildSession()
        setRoute(.chat)
        return true
    }

    /// The saved prompt the active chat is trying, at its current version,
    /// or nil for an ordinary chat or a prompt deleted since.
    var activePromptTrialRecord: SystemPromptRecord? {
        activeConversation?.promptTrial.flatMap { SystemPromptLibrary.live.record(for: $0) }
    }

    /// Records a rating for the version the trial chat runs now. The rating
    /// names this chat, so the evidence for it can be found again.
    @discardableResult
    func ratePromptTrial(stars: Int, tags: [String], note: String) -> Bool {
        guard let conversation = activeConversation,
              let record = activePromptTrialRecord else { return false }
        do {
            try SystemPromptLibrary.live.addRating(SystemPromptRating(
                promptID: record.id,
                version: record.version,
                stars: stars,
                tags: tags,
                note: note,
                conversationID: conversation.id
            ))
            return true
        } catch {
            return false
        }
    }

    /// Makes the prompt under trial the one its kind of session uses.
    @discardableResult
    func adoptPromptTrial() async -> Bool {
        guard let conversation = activeConversation,
              let record = activePromptTrialRecord else { return false }
        let library = SystemPromptLibrary.live
        var assignments = library.assignments()
        assignments.promptIDs[conversation.domain == .cowork ? .studio : .coding] = record.id
        guard (try? library.saveAssignments(assignments)) != nil else { return false }
        await reloadSystemPrompts()
        return true
    }

    /// Opens the export review for the active Cowork session. The default
    /// destination is the session's shared folder when it still exists.
    func presentCoworkExport() {
        guard let conversation = activeConversation, conversation.domain == .cowork,
              let provider = profileSelectionCoordinator.coworkProvider else { return }
        workbenchStore.coworkExport = CoworkExportPresentation(
            sessionTitle: conversation.title,
            outbox: provider.outbox(for: conversation),
            defaultDestination: CoworkStore.shareableFolder(conversation.coworkFolder)
        )
    }

    /// Exportable files in the active Cowork session's outbox, counted off the
    /// main actor with the same exclusions as the export review.
    func coworkDeliverableCount() async -> Int {
        guard let conversation = activeConversation, conversation.domain == .cowork,
              let provider = profileSelectionCoordinator.coworkProvider else { return 0 }
        let outbox = provider.outbox(for: conversation)
        return await Task.detached(priority: .utility) {
            CoworkExportPlanner.deliverables(in: outbox).count
        }.value
    }

    /// The active Cowork session's artifacts for the inspector, listed off the
    /// main actor. `nil` when the active conversation is not a Cowork session,
    /// so the inspector can tell "nothing yet" from "not applicable".
    func coworkArtifacts() async -> CoworkArtifactListing? {
        guard let conversation = activeConversation, conversation.domain == .cowork,
              let provider = profileSelectionCoordinator.coworkProvider else { return nil }
        let outbox = provider.outbox(for: conversation)
        return await Task.detached(priority: .utility) {
            CoworkArtifactListing(outbox: outbox, artifacts: CoworkArtifactCatalog.artifacts(in: outbox))
        }.value
    }

    /// What the Artifacts inspector shows for the active session: an
    /// artifact's path or a live preview's ID.
    var coworkArtifactSelection: String? {
        get { activeThreadId.flatMap { workbenchStore.coworkArtifactSelection[$0] } }
        set {
            guard let id = activeThreadId else { return }
            workbenchStore.coworkArtifactSelection[id] = newValue
        }
    }

    /// Whether the Artifacts preview currently covers the chat.
    var coworkArtifactsExpanded: Bool { workbenchStore.coworkArtifactsExpanded }

    /// Shows the Artifacts preview over the chat, or returns it to the
    /// inspector. The session underneath is not touched either way.
    func setCoworkArtifactsExpanded(_ expanded: Bool) {
        workbenchStore.setCoworkArtifactsExpanded(expanded)
    }

    /// Goes from the library to the session that made an artifact, with that
    /// artifact open beside the chat.
    func showCoworkArtifact(_ artifactID: String, inSession sessionID: String) async {
        workbenchStore.coworkArtifactSelection[sessionID] = artifactID
        await openThread(sessionID)
        workbenchStore.rightPanelMode = .artifacts
    }

    /// Servers the agent left listening in the VM that the Mac can open.
    ///
    /// Asked only while the VM already runs with this session's configuration:
    /// running a command boots the VM, or restarts it when another session's
    /// configuration is active, and looking at the inspector must never do
    /// either. A stopped VM has no servers anyway.
    func coworkLivePreviews() async -> [CoworkLivePreview] {
        guard let conversation = activeConversation, conversation.domain == .cowork,
              let context = profileSelectionCoordinator.coworkProvider?.sessionContext(for: conversation),
              await context.runtime.state() == .running(context.configuration),
              let result = try? await context.run(CoworkLivePreviewProbe.script, timeout: .seconds(10)),
              result.exitCode == 0 else { return [] }
        return CoworkLivePreviewProbe.parse(String(decoding: result.stdout, as: UTF8.self))
    }

    /// Every Cowork session that has artifacts, most recently used first, for
    /// the Artifacts library. Archived sessions are left out like in the
    /// sidebar; outboxes are read off the main actor.
    func coworkArtifactLibrary() async -> [CoworkArtifactGroup] {
        guard let provider = profileSelectionCoordinator.coworkProvider else { return [] }
        let sessions = conversationStore.threads
            .filter { $0.domain == .cowork && !$0.isArchived }
            .sorted { $0.updatedAt > $1.updatedAt }
            .map { (id: $0.id, title: $0.title, updatedAt: $0.updatedAt, outbox: provider.outbox(for: $0)) }
        return await Task.detached(priority: .utility) {
            sessions.compactMap { session in
                let artifacts = CoworkArtifactCatalog.displayOrdered(
                    CoworkArtifactCatalog.artifacts(in: session.outbox)
                )
                guard !artifacts.isEmpty else { return nil }
                return CoworkArtifactGroup(
                    sessionID: session.id,
                    sessionTitle: session.title,
                    updatedAt: session.updatedAt,
                    outbox: session.outbox,
                    artifacts: artifacts
                )
            }
        }.value
    }

    var coworkExportPresentation: CoworkExportPresentation? {
        get { workbenchStore.coworkExport }
        set { workbenchStore.coworkExport = newValue }
    }

    /// Set when New Chat was asked for while a turn runs. A new chat must be
    /// installed, which cancels that turn, so the user confirms it first.
    var pendingNewChatInterruption: (title: String, mode: ConversationMode)?

    public func createThread(title: String = "New Chat", mode: ConversationMode = .agent) async {
        if backgroundTurnStore.runningThreadID != nil {
            pendingNewChatInterruption = (title, mode)
            return
        }
        await installNewThread(title: title, mode: mode)
    }

    /// Opens a new chat titled after `script` and replays it for a screen
    /// recording, then saves it so the finished session can be reopened.
    /// Refused while a real turn runs, so a demo never cancels user work.
    func playDemoSession(_ script: DemoScript) async {
        guard !busy, backgroundTurnStore.runningThreadID == nil else { return }
        if script.domain == .cowork {
            guard canPlayStudioDemo else { return }
            // Set the domain directly: `setActiveDomain` would first open the
            // most recent Studio session, which the new demo chat replaces.
            if conversationStore.activeDomain != .cowork {
                conversationStore.activeDomain = .cowork
                UserDefaults.standard.set(SessionDomain.cowork.rawValue, forKey: Self.activeDomainKey)
                selectedProject = nil
            }
        }
        await installNewThread(title: script.title, mode: .agent)
        guard let threadID = activeThreadId else { return }
        await demoSessionPlayer.play(
            script,
            model: composerModel,
            effects: demoEffects(for: threadID)
        )
        // The user may have left the demo chat while it played (that stops
        // it). Persistence only accepts the visible thread and asserts
        // otherwise; navigation already saved the outgoing demo.
        guard activeThreadId == threadID else { return }
        await persistSession(for: threadID)
    }

    /// Studio demos need the Studio domain to be activated, because the
    /// Artifacts inspector reads the session outbox that Studio owns.
    var canPlayStudioDemo: Bool {
        profileSelectionCoordinator.coworkProvider != nil
    }

    /// Host side of a Studio demo. The artifact is written only into the demo
    /// session's own outbox, the folder the VM would have written to, so the
    /// inspector previews a real file; nothing reaches the workspace, and
    /// exporting it still goes through the approval-gated Review & Export.
    /// The VM is never started.
    private func demoEffects(for threadID: String) -> DemoEffects {
        DemoEffects(
            writeArtifact: { [weak self] path, contents in
                guard let self,
                      let conversation = self.conversationStore.conversation(id: threadID),
                      conversation.domain == .cowork,
                      let provider = self.profileSelectionCoordinator.coworkProvider else { return }
                let outbox = provider.outbox(for: conversation)
                let fileURL = outbox.appending(path: path)
                // Script paths are literals, but keep the outbox boundary anyway.
                guard fileURL.standardizedFileURL.path.hasPrefix(outbox.standardizedFileURL.path + "/") else { return }
                try? FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? Data(contents.utf8).write(to: fileURL, options: .atomic)
            },
            showArtifact: { [weak self] path in
                guard let self, self.activeThreadId == threadID else { return }
                self.workbenchStore.coworkArtifactSelection[threadID] = path
                // The inspector lists the outbox when it appears; closing an
                // already open one first makes it list the new file now.
                if self.workbenchStore.rightPanelMode == .artifacts {
                    self.workbenchStore.rightPanelMode = nil
                    await Task.yield()
                }
                self.workbenchStore.rightPanelMode = .artifacts
            }
        )
    }

    /// Confirmed from the alert: stops the running turn and opens the chat.
    func confirmNewChatInterruption() async {
        guard let request = pendingNewChatInterruption else { return }
        pendingNewChatInterruption = nil
        await installNewThread(title: request.title, mode: request.mode)
    }

    private func installNewThread(title: String, mode: ConversationMode) async {
        demoSessionPlayer.stop()
        backgroundTurnStore.endPreview()
        await conversationLifecycleCoordinator.createThread(
            title: title,
            mode: mode
        )
    }

    /// Makes every message entry point safe to use without requiring the user
    /// to press New Chat first. If an older buggy flow already produced blocks
    /// without a thread, attach them to the new metadata instead of discarding
    /// the visible conversation.
    private func ensureActiveThread() async {
        await conversationLifecycleCoordinator.ensureActiveThread()
    }

    /// Generates a concise title from the first user prompt using the Apple
    /// on-device model, then applies it to the thread that initiated the request.
    public func generateTitle(from prompt: String, for threadID: String? = nil) async {
        await messageSendCoordinator.generateTitle(
            from: prompt,
            threadID: threadID
        )
    }

    /// Commits an asynchronously generated title by stable identity. Re-finding
    /// the value prevents array insertions or sorting changes from targeting a
    /// different conversation, and preserves a title the user renamed meanwhile.
    func applyGeneratedTitle(_ title: String, to threadID: String) {
        conversationStore.applyGeneratedTitle(title, to: threadID)
    }

    // MARK: - Session Persistence

    /// Saves the active thread and its blocks to `~/.turbocode/sessions/<id>.json`.
    public func persistSession(for threadId: String) async {
        await sessionCoordinator.persistActiveSession(id: threadId)
    }

    /// Persists catalog-only changes without replacing a non-active thread's
    /// timeline. Active drafts use the full session snapshot; older threads
    /// retain their durable blocks and transcript while only metadata changes.
    private func persistConversationMetadata(for threadID: String) async {
        await sessionCoordinator.persistMetadata(id: threadID)
    }

    /// Loads all session files and populates the thread list. Unreadable
    /// files are reported rather than silently missing from the sidebar.
    public func restoreSessions() async {
        let unreadable = await sessionCoordinator.restoreCatalog()
        guard !unreadable.isEmpty else { return }
        let subject = unreadable.count == 1
            ? "1 saved conversation could not be read and was"
            : "\(unreadable.count) saved conversations could not be read and were"
        presentationViewModel.errorMessage = subject
            + " left untouched in ~/.turbocode/sessions."
    }

    /// Fully restores a past session with its blocks.
    public func restoreSession(id: String) async {
        guard await openWithoutInterruptingTurn(id) else { return }
        await conversationLifecycleCoordinator.restoreSession(id: id)
    }

    public func renameThread(id: String, title: String) async {
        conversationStore.renameThread(id: id, title: title)
        await persistConversationMetadata(for: id)
    }

    public func pinThread(id: String, pinned: Bool) async {
        conversationStore.pinThread(id: id, pinned: pinned)
        await persistConversationMetadata(for: id)
    }

    public func archiveThread(id: String) async {
        conversationStore.archiveThread(id: id)
        await persistConversationMetadata(for: id)
    }

    public func deleteThread(id: String) async {
        if backgroundTurnStore.previewThreadID == id { backgroundTurnStore.endPreview() }
        await conversationLifecycleCoordinator.deleteThread(id: id)
    }

    /// Exports only durable JSON snapshots; no workspace directory is read or
    /// modified by the sidebar sharing flow.
    func exportConversationJSON(ids: [String]) async throws -> [ConversationExportItem] {
        try await conversationPersistence.exportJSON(ids: ids)
    }

    /// Removes a workspace from TurboCode and deletes only its persisted chats.
    /// The workspace directory and all project files are left untouched.
    public func removeWorkspace(_ path: String) async {
        await workspaceLifecycleCoordinator.removeWorkspace(path)
    }

    public func restoreThread(id: String) async {
        conversationStore.restoreThread(id: id)
        await persistConversationMetadata(for: id)
    }

    /// Open a folder picker and set workspaceRoot.
    public func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.message = "Choose a workspace folder for the AI agent"
        if !workspaceRoot.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: workspaceRoot)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await switchToWorkspace(url.path) }
    }

    /// Switch to a previously opened workspace by path.
    public func switchToWorkspace(_ path: String) async {
        await workspaceLifecycleCoordinator.selectWorkspace(path)
    }

    /// Clear the workspace selection.
    public func clearWorkspace() async {
        await workspaceLifecycleCoordinator.clearWorkspace()
    }

    /// Returns whether the turn was admitted. False means nothing was sent,
    /// so a caller that already cleared its draft can put the text back.
    @discardableResult
    public func sendMessage(_ text: String) async -> Bool {
        presentationViewModel.clearCompactionNotice()
        guard let promptText = await messageSendCoordinator.preparePrompt(
            for: text
        ) else { return false }
        return await sendMessage(text, promptText: promptText, visibleInTimeline: true)
    }

    /// Sends a composer turn carrying images. Callers check
    /// `activeModelSupportsImages()` first, or have the images described by
    /// `AppleImageReader`, so the draft survives a refusal.
    @discardableResult
    func sendMessage(_ text: String, images: [ComposerImageAttachment]) async -> Bool {
        presentationViewModel.clearCompactionNotice()
        guard let promptText = await messageSendCoordinator.preparePrompt(
            for: text
        ) else { return false }
        return await sendMessage(
            text,
            promptText: ChatImageReading.appending(images.compactMap(\.reading), to: promptText),
            imageAttachments: images,
            visibleInTimeline: true
        )
    }

    /// Asked at drop and again at send, since the user can switch model or the
    /// local server can restart with another one while images wait in the draft.
    func activeModelSupportsImages() async -> Bool {
        await ModelVisionSupport.resolve(
            backend: activeBackend,
            remoteModel: activeRemoteModel,
            systemModelSupportsVision: { ModelVisionSupport.systemModelSupportsVision() },
            probeServer: { await LlamaServerRuntimeProbe.supportsVision(from: $0) }
        )
    }

    /// Whether an Apple model may describe images for the active model. Codex
    /// is excluded because its turns carry no composer images at all.
    func canReadImages(enabled: Bool) -> Bool {
        enabled && activeBackend != .codex
    }

    /// Captures a correction for the active conversational turn. The runtime
    /// decides whether the current operation is steerable; `busy` is not used
    /// as an admission shortcut.
    func enqueueSteering(
        _ text: String
    ) async -> SteeringEnqueueResult {
        let result = await assembly.steeringCoordinator.enqueue(text: text)
        if case .rejected(let rejection) = result {
            presentationViewModel.errorMessage = switch rejection {
            case .emptyText: "Enter steering text first."
            case .noActiveConversation: "Steering is unavailable without an active conversation."
            case .independentOperation: "Steering will be available after the independent operation finishes."
            case .staleContext: "The conversation changed; keep this draft for the new context."
            case .quiescing: "Steering is paused while the conversation changes."
            }
        }
        return result
    }

    /// Entry point for text sent from the composer while a turn runs.
    /// A pure progress question is answered on the side by the on-device
    /// model; everything else is queued as steering. Returns true when the
    /// text was taken either way and the composer may be cleared.
    func submitDuringTurn(_ text: String) async -> Bool {
        if await turnStatusStore.intercept(text) { return true }
        if case .accepted = await enqueueSteering(text) { return true }
        return false
    }

    /// Delivers a question that was answered on the side to the working
    /// model after all, or as a normal message if the turn has ended.
    func sendTurnStatusQuestionToModel() async {
        guard let question = turnStatusStore.takeQuestion() else { return }
        if busy {
            _ = await enqueueSteering(question)
        } else {
            await sendMessage(question)
        }
    }

    func showSteeringUnavailableMessage() {
        presentationViewModel.errorMessage =
            "Commands are unavailable while a response is running."
    }

    /// Requests immediate delivery of the currently queued steering batch.
    public func sendSteeringNow() async {
        await assembly.steeringCoordinator.sendNow()
    }

    func removeSteering(_ id: SteeringRequestID) async {
        _ = await agentRuntime.removeSteering(id)
    }

    /// Recovers a paused or failed steering request. During a live turn it is
    /// rebound to that turn. With no turn running there is nothing to steer,
    /// so the text is sent as an ordinary message instead; if that send is not
    /// admitted the text returns to the composer rather than being lost.
    func recoverSteering(_ id: SteeringRequestID) async {
        if await agentRuntime.recoverSteering(id) { return }
        guard !busy,
              let request = await agentRuntime.steeringSnapshot.requests
                .first(where: { $0.id == id }),
              [.paused, .failed].contains(request.state),
              await agentRuntime.removeSteering(id) else { return }
        // The admitted turn persists the session, including the shorter queue.
        guard let promptText = await messageSendCoordinator.preparePrompt(
            for: request.text
        ), await messageSendCoordinator.send(
            displayText: request.text,
            promptText: promptText,
            visibleInTimeline: true
        ) else {
            if composerViewModel.messageText.isEmpty {
                composerViewModel.messageText = request.text
            }
            return
        }
    }

    /// Sends all valid inline annotations as one explicit user request. The
    /// compact timeline text remains readable while the model receives stable
    /// reviewed excerpts and sides through the provider-neutral prompt path.
    func sendReviewComments() async {
        let comments = reviewDraftStore.comments.filter {
            $0.anchor.origin == .gitDiff
        }
        await sendReviewComments(comments, closesChangesInspector: true)
    }

    /// Sends only the annotations belonging to one live Markdown preview. Git
    /// review drafts remain untouched so the two surfaces can coexist safely.
    func sendWorkspaceFileReviewComments(relativePath: String) async {
        guard canUseLiveWorkspaceListing() else { return }
        let comments = reviewDraftStore.comments.filter {
            $0.anchor.origin == .workspaceFile
                && $0.anchor.filePath == relativePath
        }
        await sendReviewComments(comments, closesChangesInspector: false)
    }

    /// Sends the annotations of one applied-edit receipt. The availability
    /// check is the same one that enables the sheet's button.
    func sendAppliedEditReviewComments(receiptID: String) async {
        guard canSendAppliedEditReviewComments(receiptID: receiptID) else { return }
        await sendReviewComments(
            appliedEditReviewComments(receiptID: receiptID),
            closesChangesInspector: false
        )
    }

    private func sendReviewComments(
        _ comments: [ReviewComment],
        closesChangesInspector: Bool
    ) async {
        guard !busy, activeProfileCanSend else { return }
        guard !comments.contains(where: \.isOutdated) else {
            error = "Refresh or remove outdated review comments before sending."
            return
        }
        guard let request = ReviewRequestBuilder.make(comments: comments) else { return }

        guard let promptText = await messageSendCoordinator.preparePrompt(
            for: request.promptText
        ) else { return }

        // The visible user block is now the durable receipt for this ephemeral
        // draft, so clearing before inference cannot lose the authored review.
        reviewDraftStore.discard(ids: Set(comments.map(\.id)))
        if closesChangesInspector {
            workbenchStore.rightPanelMode = nil
        }
        await sendMessage(
            request.displayText,
            promptText: promptText,
            visibleInTimeline: true
        )
    }

    /// Presents the official guide without starting a model response. The
    /// fixed overview query mirrors the guide tool's normal broad product
    /// question while retaining its native structured widget and source chips.
    public func openDocumentation() async {
        guard !busy else { return }
        do {
            let documentation = ProductDocumentationStore.live
            try documentation.installBundledDocumentation()
            let resolution = try TurboCodeGuideTool(store: documentation)
                .resolve(query: "What can TurboCode do?")
            await ensureActiveThread()
            timelineStore.presentProductGuide(
                resolution.presentation,
                markdown: resolution.markdown
            )
            if let threadID = activeThreadId {
                conversationStore.touchThread(id: threadID)
                await persistSession(for: threadID)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Compacts the active local Llama or Anthropic conversation. Apple
    /// on-device compaction has its own automatic path and is untouched.
    func compactContext() async {
        guard !busy else { return }
        guard supportsContextCompaction else {
            error = "/compact is available only for local Llama and Anthropic models."
            return
        }

        // The same compaction runs automatically before a send once the
        // context passes the threshold in Settings; both share one path.
        switch await messageSendCoordinator.compactLocalContext() {
        case .noTranscript:
            error = "The active model session has no transcript checkpoint."
            return
        case .nothingToCompact:
            error = "Nothing to compact yet."
            return
        case .compacted:
            error = nil
        }

        if let threadID = activeThreadId {
            conversationStore.touchThread(id: threadID)
            await persistSession(for: threadID)
        }
    }

    /// Builds the read-only sheet model from the canonical transcript. The
    /// provider session remains encapsulated by the runtime actor and the view
    /// receives no capability to mutate raw transcript entries directly.
    func transcriptContextPresentation() async -> TranscriptContextPresentation {
        guard activeBackend != .codex else {
            return TranscriptContextProjector.presentation(blocks: blocks)
        }
        guard let transcript = await sessionCoordinator
            .foundationModelsCanonicalTranscript() else {
            return TranscriptContextProjector.presentation(blocks: blocks)
        }
        let projection = await sessionCoordinator.foundationModelsContextProjection()
        return TranscriptContextProjector.presentation(
            transcript: transcript,
            projection: projection
        )
    }

    /// Parts of the active session's context for the composer popover. Nil for
    /// Codex, which keeps its transcript outside TurboCode, and before a
    /// session exists.
    func contextBreakdown(measuredTokens: Int?) async -> ContextBreakdown? {
        guard activeBackend != .codex,
              let transcript = await sessionCoordinator
                  .foundationModelsTranscript() else { return nil }
        // A long transcript is a lot of text to measure; keep it off the main
        // actor so opening the popover never stalls the window.
        return await Task.detached {
            ContextBreakdown(sessionTranscript: transcript, measuredTokens: measuredTokens)
        }.value
    }

    /// Whether `/compact` works with the active model.
    var supportsContextCompaction: Bool {
        SessionRebuildHistory.supportsSummaryCompaction(
            backend: activeBackend,
            provider: modelRuntimeStore.activeRemoteModel?.provider
        )
    }

    /// Fill percentage that compacts automatically; 0 when it is turned off.
    var autoCompactThresholdPercent: Int {
        modelRuntimeStore.agentTuning.agent.autoCompactThresholdPercent
    }

    /// Rebuilds one released provider session from canonical history plus a
    /// reversible context projection. Visible timeline blocks and persisted raw
    /// history remain unchanged, while prompt cache state after the changed
    /// boundary may be recreated by the selected backend.
    @discardableResult
    func applyTranscriptContextSelection(_ groupIDs: Set<String>) async -> Bool {
        guard !busy else {
            error = "Context cannot change while a response is running."
            return false
        }
        guard activeBackend != .codex,
              let transcript = await sessionCoordinator
            .foundationModelsCanonicalTranscript() else {
            error = "This session does not expose an editable transcript."
            return false
        }

        let projection = TranscriptContextProjector.projection(
            selecting: groupIDs,
            in: transcript
        )
        let history = SessionRebuildHistory.prepare(
            transcript,
            keepingHistory: true,
            discardingCapabilityContext: false
        )
        await rebuildSession(
            keepingHistory: false,
            restoringHistory: history,
            restoringProjection: projection
        )

        let applied = await sessionCoordinator.foundationModelsContextProjection()
            == projection
        guard applied else {
            error = "The transcript context could not be updated."
            return false
        }

        error = nil
        if let threadID = activeThreadId {
            conversationStore.touchThread(id: threadID)
            await persistSession(for: threadID)
        }
        return true
    }

    /// Runs `/task <instructions>` through the configured worker directly.
    /// The active profile does not need to advertise `delegate_task`, because
    /// this is an explicit application command rather than model tool use.
    func runIndependentTask(_ goal: String) async {
        await independentTaskCoordinator.run(goal: goal)
    }

    func presentComposerError(_ message: String) {
        error = message
    }

    public func reloadSkills() async {
        await messageSendCoordinator.reloadSkills()
    }

    /// App composition connects the Settings-owned Cowork store here, the same
    /// way it synchronizes agent tuning, so chat code never reaches Settings.
    func attachCowork(_ provider: any CoworkSessionProviding) {
        profileSelectionCoordinator.coworkProvider = provider
    }

    func applyAgentTuning(_ value: AgentTuningConfig) async {
        await messageSendCoordinator.applyAgentTuning(value)
        let enabled = modelRuntimeStore.agentTuning.experimental.thirdPartyPluginsEnabled
        await typeScriptPluginActivationStore.setEnabled(enabled)
        await discoverAndActivateTypeScriptPlugins()
        modelRuntimeStore.setActivePluginTools(
            await typeScriptPluginActivationStore.activeTools()
        )
        await profileSelectionCoordinator.rebuildSession(
            discardingCapabilityContext: true
        )
    }

    /// Re-reads the saved system prompts after a Settings change and rebuilds
    /// the session once if a profile's prompt changed. The rebuild discards
    /// the provider's prompt cache, which the next reply recomputes.
    func reloadSystemPrompts() async {
        guard modelRuntimeStore.applySystemPrompts(SystemPromptLibrary.live.resolved()) else { return }
        await profileSelectionCoordinator.rebuildSession(discardingCapabilityContext: false)
    }

    /// Loads every valid installed plugin when the global setting permits it.
    /// Discovery failures and individual handshake failures are logged per
    /// plugin so one bad extension never blocks the rest of startup.
    private func discoverAndActivateTypeScriptPlugins() async {
        guard modelRuntimeStore.agentTuning.experimental.thirdPartyPluginsEnabled else {
            return
        }
        let discovery = TypeScriptPluginRegistry.live().discover()
        for failure in discovery.failures {
            print(
                "[TurboCode] Ignoring TypeScript plugin at \(failure.rootURL.path): "
                    + failure.message
            )
        }
        let activationFailures = await typeScriptPluginActivationStore.activateAll(
            discovery.plugins
        )
        for failure in activationFailures {
            print("[TurboCode] Ignoring TypeScript plugin: \(failure)")
        }
    }

    /// Starts a discovered plugin only after the global Settings/Agents trust
    /// switch is enabled. Activation updates the immutable provider snapshot
    /// and rebuilds the current session through the normal profile boundary.
    func activateTypeScriptPlugin(
        _ descriptor: TypeScriptPluginDescriptor
    ) async throws {
        _ = try await typeScriptPluginActivationStore.activate(descriptor)
        modelRuntimeStore.setActivePluginTools(
            await typeScriptPluginActivationStore.activeTools()
        )
        await profileSelectionCoordinator.rebuildSession(
            discardingCapabilityContext: true
        )
    }

    /// Deactivation terminates the child process before removing its tools
    /// from the next provider session snapshot.
    func deactivateTypeScriptPlugin(pluginID: String) async throws {
        try await typeScriptPluginActivationStore.deactivate(pluginID: pluginID)
        modelRuntimeStore.setActivePluginTools(
            await typeScriptPluginActivationStore.activeTools()
        )
        await profileSelectionCoordinator.rebuildSession(
            discardingCapabilityContext: true
        )
    }

    private func refreshSkillsIfNeeded(forceRebuild: Bool = false) async {
        await messageSendCoordinator.refreshSkillsIfNeeded(
            forceRebuild: forceRebuild
        )
    }

    @discardableResult
    private func sendMessage(
        _ text: String,
        promptText: String? = nil,
        imageAttachments: [ComposerImageAttachment] = [],
        visibleInTimeline: Bool
    ) async -> Bool {
        await messageSendCoordinator.send(
            displayText: text,
            promptText: promptText ?? text,
            imageAttachments: imageAttachments,
            visibleInTimeline: visibleInTimeline
        )
    }

    public func interrupt() async {
        // Stop also ends a demo replay; the runtime below has nothing running.
        demoSessionPlayer.stop()
        await assembly.steeringCoordinator.pause()
        await agentRuntime.requestOperationCancellation()
        let shouldInterruptCodex = activeBackend == .codex
        let approvals = toolInteractionStore.takeAllApprovals()
        toolInteractionStore.clearActivities()
        if shouldInterruptCodex {
            await codexRuntimeStore.interrupt()
        }
        // A cancellation request is only advisory for the detached provider
        // operation. Await its unwind before returning so the runtime
        // projection clears `busy` atomically with the Stop action.
        await agentRuntime.cancelAndWaitForOperation()
        // Stop is terminal for the current response. Reject every approval
        // removed from its transient UI so neither a native continuation
        // nor a Codex server request remains orphaned.
        for request in approvals {
            do {
                if try await codexRuntimeStore.resolveApproval(
                    id: request.id,
                    approved: false
                ) {
                    continue
                }
            } catch {
                // The local registry remains the fallback when the request
                // did not originate from Codex or its turn already ended.
            }
            _ = await ToolApprovalRegistry.shared.reject(id: request.id)
        }
    }

    /// Stops one detached worker without cancelling its siblings. A task owned
    /// by the foreground response still uses the existing response-wide Stop
    /// path because its provider turn cannot be interrupted independently.
    func cancelAgentActivity(_ activity: AgentActivity) async {
        if await assembly.backgroundDelegationCoordinator.cancel(
            taskID: activity.taskID,
            attemptID: activity.attemptID
        ) {
            return
        }
        if busy {
            await interrupt()
        }
    }

#if DEBUG
    public func runActiveEditingBenchmark() async {
        guard !benchmarkRunning, !busy else { return }
        benchmarkRunning = true
        benchmarkStatus = "Running \(activeBackend.rawValue) editing benchmark..."
        defer { benchmarkRunning = false }

        let summary = await llmRuntime.runEditingBenchmark(
            configuration: modelRuntimeStore.foundationModelsBootstrapConfiguration,
            reasoningEffort: modelRuntimeStore.reasoningEffort
        )
        benchmarkStatus = summary
        print("[Benchmark] \(summary)")
    }

    public func printToolFailureSummary() async {
        let summary = await AgentDiagnosticsRecorder.shared.failureSummary()
        print("[Diagnostics] \(summary)")
    }

    public func printRuntimeBaselineSummary() async {
        let summary = await AgentDiagnosticsRecorder.shared.runtimeBaselineSummary()
        print("[Diagnostics] Runtime baseline 0.3.4\n\(summary.summary)")
    }
#endif

    /// Approve a pending tool operation, execute the exact registered action,
    /// then inform the model that the action completed.
    public func approveAction() {
        guard let request = toolInteractionStore.takePendingApproval() else { return }
        let conversationID = activeThreadId

        Task {
            do {
                if try await codexRuntimeStore.resolveApproval(
                    id: request.id,
                    approved: true
                ) {
                    return
                }
            } catch {
                self.error = error.localizedDescription
                return
            }
            let resolution = await ToolApprovalRegistry.shared.approve(id: request.id)
            if resolution.requiresModelFollowUp {
                await sendInternalMessageWhenIdle(
                    conversationID: conversationID,
                    text: """
                [User approved tool action]
                Operation: \(request.operation)
                Path: \(request.path)
                Result:
                \(resolution.result)
                """
                )
            }
        }
    }

    /// Reject a pending tool operation.
    public func rejectAction() {
        guard let request = toolInteractionStore.takePendingApproval() else { return }
        let conversationID = activeThreadId
        Task {
            do {
                if try await codexRuntimeStore.resolveApproval(
                    id: request.id,
                    approved: false
                ) {
                    return
                }
            } catch {
                self.error = error.localizedDescription
                return
            }
            if request.operation == "diffPatch" {
                updateDiffPatchBlock(id: request.id, status: .rejected)
            }
            let resolution = await ToolApprovalRegistry.shared.reject(id: request.id)
            if resolution.requiresModelFollowUp {
                await sendInternalMessageWhenIdle(
                    conversationID: conversationID,
                    text: "[User rejected tool action: \(request.summary). Do NOT perform this action.]"
                )
            }
        }
    }

    /// Receives approval requests directly from ToolApprovalRegistry. Transcript
    /// parsing remains a compatibility fallback for external model adapters.
    public func presentApproval(_ request: ApprovalRequest) {
        toolInteractionStore.enqueueApproval(request)
    }

    public func dismissApproval(id: String) {
        toolInteractionStore.dismissApproval(id: id)
    }

    private func sendInternalMessageWhenIdle(
        conversationID: String?,
        text: String
    ) async {
        await agentRuntime.waitUntilIdle()
        guard !Task.isCancelled,
              activeThreadId == conversationID else { return }
        await sendMessage(text, visibleInTimeline: false)
    }

    public func beginDiffPatchBlock(
        id: String,
        patch: String,
        files: [DiffPatchFileChange],
        reviewFiles: [DiffReviewFileSnapshot] = [],
        workspaceRoot transactionRoot: String? = nil,
        status: DiffPatchStatus
    ) {
        reviewCoordinator.beginDiffPatch(
            id: id,
            editGroupID: responseCoordinator.activeEditGroupID,
            workspaceRoot: transactionRoot ?? workspaceRoot,
            patch: patch,
            files: files,
            reviewFiles: reviewFiles,
            status: status
        )
    }

    public func updateDiffPatchBlock(
        id: String,
        status: DiffPatchStatus,
        errorMessage: String? = nil
    ) {
        reviewCoordinator.updateDiffPatch(
            id: id,
            status: status,
            errorMessage: errorMessage
        )
    }

    public func reviewDiffPatch(_ id: String) {
        reviewCoordinator.reviewDiffPatch(id)
    }

    /// Opens a native full-file review from stable workbench state. The
    /// timeline fallback remains available through `reviewDiffPatch(_:)`.
    func presentDiffPatchReview(_ id: String) {
        reviewCoordinator.presentDiffPatchReview(id)
    }

    public func presentGitCommit(_ receipt: GitCommitBlock) {
        reviewCoordinator.presentGitCommit(receipt)
    }

    /// Publishes the immutable status snapshot produced by an explicit model
    /// tool call; background workspace refreshes deliberately remain silent.
    public func presentGitStatus(_ status: GitStatusBlock) {
        timelineStore.presentGitStatus(status)
    }

    public func reviewGitCommit(_ id: String) {
        reviewCoordinator.reviewGitCommit(id)
    }

    /// Shows the immutable snapshot associated with one timeline receipt. The
    /// inspector never rereads the filesystem, preserving conversational history.
    public func reviewWorkspaceListing(_ id: String) {
        reviewCoordinator.reviewWorkspaceListing(id)
    }

    /// Recognizes a live workspace entry without changing the immutable tool
    /// receipt or exposing Editorial Desk service internals to SwiftUI.
    func editorialDraftSummary(relativePath: String) async -> EditorialDraftSummary? {
        guard canUseLiveWorkspaceListing() else { return nil }
        return await editorialDeskAssembly.draftSummary(
            relativePath: relativePath,
            workspaceRoot: workspaceRoot
        )
    }

    /// Loads current file content only when the active conversation still owns
    /// the selected workspace. Editorial front matter is decoded at the facade,
    /// keeping both the generic file service and SwiftUI free of that protocol.
    func workspaceFilePreview(relativePath: String) async throws -> WorkspaceFilePreview {
        guard canUseLiveWorkspaceListing() else {
            throw WorkspaceFilePreviewError.inactiveWorkspace
        }
        let preview = try await workspaceFilePreviewService.load(
            relativePath: relativePath,
            workspaceRoot: workspaceRoot
        )
        guard preview.kind == .markdown,
              EditorialMarkdownCodec.authenticDraftID(in: preview.content) != nil else {
            return preview
        }
        let decoded = EditorialMarkdownCodec.decode(preview.content)
        let bodyStartLine = EditorialMarkdownCodec
            .splitFrontMatter(preview.content)?
            .bodyStartLine ?? 1
        return WorkspaceFilePreview(
            relativePath: preview.relativePath,
            fileName: preview.fileName,
            content: decoded.draft.body,
            kind: preview.kind,
            sizeBytes: preview.sizeBytes,
            previewedByteCount: preview.previewedByteCount,
            isTruncated: preview.isTruncated,
            contentStartLine: bodyStartLine,
            isEditorialDraft: true,
            editorialTitle: decoded.draft.title
        )
    }

    /// Historical receipts may outlive their workspace selection. Requiring
    /// the active conversation's persisted root to match prevents a same-named
    /// file in another workspace from being read or opened through the widget.
    func canUseLiveWorkspaceListing() -> Bool {
        guard !workspaceRoot.isEmpty,
              let activeThreadId,
              let conversationRoot = conversationStore.conversation(id: activeThreadId)?.workspace else {
            return false
        }
        return URL(fileURLWithPath: conversationRoot).standardizedFileURL.path
            == URL(fileURLWithPath: workspaceRoot).standardizedFileURL.path
    }

    func presentEditorialDesk(draftRelativePath: String? = nil) {
        guard !workspaceRoot.isEmpty else { return }
        workbenchStore.presentEditorialDesk(draftRelativePath: draftRelativePath)
    }

    func presentEditorialDesk(importingMarkdown relativePath: String) {
        guard canUseLiveWorkspaceListing() else { return }
        workbenchStore.presentEditorialDesk(importingMarkdown: relativePath)
    }

    /// Returns whether a structured result references a receipt that still
    /// exists in the current conversation timeline.
    func canOpenActivityReceipt(_ receiptID: String) -> Bool {
        activityReceiptBlock(for: receiptID) != nil
    }

    /// Opens an existing receipt through its native review surface. Activity
    /// holds identifiers only and never copies receipt content into its state.
    @discardableResult
    func openActivityReceipt(_ receiptID: String) -> Bool {
        guard let block = activityReceiptBlock(for: receiptID) else {
            return false
        }
        if block.diffPatch != nil {
            reviewDiffPatch(block.id)
            return true
        }
        if block.gitCommit != nil {
            reviewGitCommit(block.id)
            return true
        }
        if block.workspaceListing != nil {
            reviewWorkspaceListing(block.id)
            return true
        }
        return false
    }

    /// Dismisses only the transient workspace snapshot. Other inspectors are
    /// persistent workbench modes and must not close when the canvas is clicked.
    func dismissWorkspaceListingInspector() {
        workbenchStore.dismissWorkspaceListingInspector()
    }

    public func undoGitCommit(_ id: String) {
        reviewCoordinator.undoGitCommit(id) { [weak self] in
            guard let self,
                  let threadID = self.activeThreadId else { return }
            await self.persistSession(for: threadID)
        }
    }

    public func undoDiffPatch(_ id: String) {
        reviewCoordinator.undoDiffPatch(id) { [weak self] in
            guard let self,
                  let threadID = self.activeThreadId else { return }
            await self.persistSession(for: threadID)
        }
    }

    public func setRoute(_ route: AppRoute) {
        workbenchStore.setRoute(route)
    }

    /// Opens the profile editor. Delegation is configured by including the
    /// `delegate_task` capability rather than by selecting a separate route.
    func requestProfileCreation() {
        workbenchStore.requestProfileCreation(role: .direct)
    }

    /// Compatibility entry point for older callers that want the delegation
    /// capability preselected in the creation sheet.
    func requestCoordinatorProfileCreation() {
        workbenchStore.requestProfileCreation(role: .coordinatorWorker)
    }

    func consumeProfileCreationRequest() -> ProfileExecutionRole? {
        workbenchStore.consumeProfileCreationRequest()
    }

    public func toggleRightPanel(_ mode: RightPanelMode) {
        // The Changes panel renders a snapshot of workspace diffs, so refresh it
        // whenever the panel opens. Files staged or modified outside TurboCode
        // would otherwise stay invisible until a manual refresh or workspace
        // switch. Toggling the panel closed must not trigger a reload.
        // The default view has no explicit mode, so toggling it means closing.
        if mode == .changes, presentedInspectorMode == .changes {
            closeRightPanel()
            return
        }
        if mode == .changes { workbenchStore.inspectorDismissed = false }
        let opensChangesPanel = mode == .changes && workbenchStore.rightPanelMode != .changes
        workbenchStore.toggleRightPanel(mode)
        if opensChangesPanel {
            Task { await reloadDiffs() }
        }
    }

    /// Toggles the user-owned project terminal. This presentation command is
    /// intentionally unrelated to model tool availability or delegation.
    public func toggleTerminal() {
        workbenchStore.toggleTerminal()
    }

    /// Closes the system inspector without discarding its conversation-local
    /// data, allowing the user to reopen the completed Activity summary.
    func closeRightPanel() {
        workbenchStore.inspectorDismissed = true
        workbenchStore.rightPanelMode = nil
    }

    var diffPatchReviewPresentation: DiffPatchReviewPresentation? {
        get { workbenchStore.inspectedDiffPatchReview }
        set { workbenchStore.inspectedDiffPatchReview = newValue }
    }

    func dismissDiffPatchReview() {
        workbenchStore.dismissDiffPatchReview()
    }

    var editorialDeskPresentation: EditorialDeskPresentation? {
        get { workbenchStore.editorialDeskPresentation }
        set { workbenchStore.editorialDeskPresentation = newValue }
    }

    func dismissEditorialDesk() {
        workbenchStore.dismissEditorialDesk()
    }

    var transcriptSheetPresentation: TranscriptSheetPresentation? {
        get { workbenchStore.transcriptSheetPresentation }
        set { workbenchStore.transcriptSheetPresentation = newValue }
    }

    func presentTranscript() {
        guard let activeThreadId else { return }
        workbenchStore.presentTranscript(threadID: activeThreadId)
    }

    func dismissTranscript() {
        workbenchStore.dismissTranscript()
    }

    public func toggleLeftSidebar() {
        workbenchStore.toggleLeftSidebar()
    }

    /// Projects only events accepted by the runtime owner. `/task` is an app
    /// command rather than a backend session, so the facade is its adapter and
    /// must still pass through the same stale-TurnID gate as native and Codex.
    @discardableResult
    private func projectRuntimeEvent(_ event: AgentRuntimeEvent) async -> Bool {
        await agentRuntime.apply(event)
    }

    private func activityReceiptBlock(for receiptID: String) -> ChatBlock? {
        blocks.first { block in
            block.id == receiptID
                || block.workspaceListing?.toolCallID == receiptID
                || block.gitCommit?.hash == receiptID
        }
    }

}
