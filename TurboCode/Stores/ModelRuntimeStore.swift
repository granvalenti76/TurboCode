import Foundation
import Observation

/// Owns observable model configuration and profile selection.
///
/// This store resolves models, skills, sampling options, and rebuild policy into
/// immutable values. Concrete models, sessions, reasoning relays, and transcript
/// checkpoints belong to the application execution runtime.
@MainActor
@Observable
final class ModelRuntimeStore {
    private(set) var agentTuning: AgentTuningConfig = .default
    /// Read from `~/.turbocode/prompts` at launch and after every change made
    /// in Settings, so building a session never reads the disk.
    private(set) var systemPrompts: ResolvedSystemPrompts = .builtIn
    private(set) var remoteModels: [RemoteModelConfig]
    private(set) var activeRemoteModelID: String
    private(set) var dynamicProfiles: [UserDynamicProfile]
    private(set) var activeDynamicProfileID: UUID?
    private(set) var availableSkills: [TurboCodeSkillDefinition] = []
    private(set) var activePluginTools: [TypeScriptPluginToolBinding] = []
    private(set) var dynamicRoutingFeatureEnabled: Bool
    private(set) var dynamicRoutingEnabled: Bool
    private(set) var dynamicRoutingDecision: DynamicRoutingDecision?
    private(set) var isDynamicRouting = false
    private(set) var dynamicRoutingPhase: DynamicRoutingPhase = .idle
    private(set) var dynamicRoutingPromptPreview = ""
    private(set) var dynamicRoutingPreviewToolIDs: [ToolCapabilityID] = []
    private(set) var dynamicRoutingPresentationRevision = 0
    /// Read back from the constructed session, not from the requested package.
    private(set) var dynamicRoutingToolNames: [String] = []
    private var dynamicRoutingRevision = UUID()
    private var dynamicRoutingToolIDs: Set<ToolCapabilityID>?
    private var workspaceInstructionsRevision: String?
    private let preferences: UserDefaults
    private let dynamicRouter: AnchorSignalClassifier

    var composerModel: String
    var activeBackend: ModelBackend
    /// "Off" for models whose levels come from the server's `/props`. Kept
    /// apart from the shared `reasoningEffort` preference so turning thinking
    /// off on llama-server never changes the level other backends use; any
    /// explicit level selection clears it.
    private(set) var serverReasoningOff: Bool
    /// A level picked by its server name for a model that declares levels
    /// (llama-server `/props`), such as `minimal` or `max`. Kept apart from
    /// the shared product preference for the same reason as Off; selecting a
    /// product level elsewhere clears it.
    private(set) var serverReasoningLevel: String?
    var orchestratorMode: OrchestratorMode
    private var skillsWorkspaceRoot: String?

    var activeDynamicProfile: UserDynamicProfile? {
        activeDynamicProfileID.flatMap { id in
            dynamicProfiles.first(where: { $0.id == id })
        }
    }

    /// Native standalone sessions share the router; tool construction still
    /// applies the selected backend's capability tier and profile permissions.
    var dynamicRoutingSupported: Bool {
        dynamicRoutingFeatureEnabled
            && orchestratorMode == .standalone
            && (activeBackend == .foundationApple
                || (activeBackend == .llamaServer && activeBaseModelID == .llama))
    }

    /// The single Markdown catalog shared by the prompt, `load_skill`, slash
    /// activation, composer suggestions, and Codex handoffs.
    var resolvedMarkdownSkills: [TurboCodeSkillDefinition] {
        DynamicProfileRuntimeSelection.skills(
            from: availableSkills,
            profile: activeDynamicProfile
        )
    }

    var activeBaseModelID: ProfileBaseModelID {
        if activeBackend == .codex { return .codex }
        if activeBackend == .foundationApple { return .onDevice }
        return ProfileBaseModelID(rawValue: activeRemoteModelID) ?? .llama
    }

    var activeRemoteModel: RemoteModelConfig? {
        remoteModels.first(where: { $0.id == activeRemoteModelID })
    }

    /// Captures only the selection needed to build the initial provider
    /// session. `LLMRuntime` consumes this once and creates all concrete
    /// Foundation Models objects behind its execution boundary.
    var foundationModelsBootstrapConfiguration:
        FoundationModelsBootstrapConfiguration {
        FoundationModelsBootstrapConfiguration(
            backend: activeBackend,
            usesSystemModel: activeBackend == .foundationApple,
            remoteModel: sessionModel(activeRemoteModel) ?? RemoteModelConfig.fallbackLlama,
            reasoningEffort: reasoningEffort
        )
    }

    var enabledRemoteModels: [RemoteModelConfig] {
        remoteModels.filter(\.enabled)
    }

    var activeModelSupportsReasoning: Bool {
        activeBackend == .codex
            || activeBackend == .foundationApple
            || (
                activeRemoteModel?.supportsReasoning ?? false
            )
    }

    /// Separates reasoning output capability from user-adjustable effort. A
    /// server-managed endpoint may stream reasoning while intentionally
    /// ignoring the composer's effort selector.
    var activeModelOffersReasoningControl: Bool {
        if activeBackend == .codex || activeBackend == .foundationApple {
            return true
        }
        guard let model = activeRemoteModel, model.supportsReasoning else {
            return false
        }
        return model.reasoningTransport == .deepseekThinking
            || model.reasoningConfiguration.mode == .requestTokenBudget
            || !model.reasoningConfiguration.supportedEfforts.isEmpty
    }

    var reasoningEffort: ReasoningEffort? {
        guard activeBackend != .codex else { return nil }
        if activeBackend == .foundationApple {
            return persistedReasoningEffort
        }
        return reasoningEffort(for: activeRemoteModel)
    }

    var persistedModelIdentifier: String {
        if let activeDynamicProfileID {
            return "profile:\(activeDynamicProfileID.uuidString)"
        }
        if activeBackend == .codex {
            return ModelBackend.codex.rawValue
        }
        return activeBackend == .foundationApple
            ? activeBackend.rawValue
            : activeRemoteModelID
    }

    /// Optional snapshots and a preferences domain keep selection tests away
    /// from the user's provider configuration and saved profile choices.
    init(
        models: [RemoteModelConfig]? = nil,
        profiles: [UserDynamicProfile]? = nil,
        preferences: UserDefaults = .standard,
        dynamicRoutingAssetsPrepared: Bool? = nil,
        systemPrompts: ResolvedSystemPrompts? = nil
    ) {
        self.preferences = preferences
        self.systemPrompts = systemPrompts ?? SystemPromptLibrary.live.resolved()
        self.serverReasoningOff = preferences.bool(forKey: "serverReasoningOff")
        self.serverReasoningLevel = preferences.string(forKey: "serverReasoningLevel")
        self.dynamicRouter = AnchorSignalClassifier()
        let assetsPrepared = dynamicRoutingAssetsPrepared
            ?? AnchorSignalAssetDescriptor.current.isPrepared()
        let featureEnabled = preferences.bool(
            forKey: "dynamicRoutingFeatureEnabled"
        ) && assetsPrepared
        self.dynamicRoutingFeatureEnabled = featureEnabled
        self.dynamicRoutingEnabled = featureEnabled
            && preferences.bool(forKey: "dynamicRoutingEnabled")
        self.dynamicRoutingToolIDs = nil
        self.dynamicRoutingDecision = nil
        let loadedProfiles = profiles ?? (try? DynamicProfileStore.live.load()) ?? []
        let configuredRemoteModels = models ?? (try? TurboCodeConfig.shared.loadRemoteModels())
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? RemoteModelConfig.defaults
        // PCC-RETIREMENT: keep this defensive gate until the legacy backend
        // and role are removed from persisted/runtime compatibility code.
        // The experimental setting adds PCC back for the composer only.
        let selectableRemoteModels = RemoteModelConfig.addingExperimentalPCC(
            to: configuredRemoteModels,
            preferences: preferences
        )
        let savedProfileID = preferences.string(
            forKey: "activeDynamicProfileID"
        ).flatMap(UUID.init(uuidString:))
        let savedProfile = loadedProfiles.first {
            $0.id == savedProfileID
        }
        let savedMode = preferences.string(forKey: "orchestratorMode")
            ?? OrchestratorMode.standalone.rawValue
        let mode = OrchestratorMode(rawValue: savedMode) ?? .standalone
        let selectedID = savedProfile?.baseModelID.remoteModelID
            ?? preferences.string(forKey: "activeRemoteModelID")
            ?? "llama"
        // Restore the selected provider from configuration only. Credential
        // availability is checked when the user selects the model or sends a
        // request, never while the application is bootstrapping.
        let initialRemote = Self.initialRemoteModel(
            from: selectableRemoteModels,
            selectedID: selectedID
        )
        let restoredProfile = savedProfile.flatMap { profile in
            if profile.baseModelID == .codex { return profile }
            if profile.baseModelID == .onDevice { return profile }
            return profile.baseModelID.remoteModelID == initialRemote.id
                ? profile
                : nil
        }

        remoteModels = selectableRemoteModels
        activeRemoteModelID = initialRemote.id
        dynamicProfiles = loadedProfiles
        activeDynamicProfileID = mode == .standalone
            ? restoredProfile?.id
            : nil
        let initialBackend: ModelBackend = restoredProfile?.baseModelID == .codex
            ? .codex
            : mode == .orchestrator || restoredProfile?.baseModelID == .onDevice
            ? .foundationApple
            : Self.backend(for: initialRemote.role)
        activeBackend = initialBackend
        orchestratorMode = mode
        composerModel = mode == .orchestrator
            ? "Apple · Orchestrator"
            : (restoredProfile?.name ?? initialRemote.name)

        if savedProfile != nil, restoredProfile == nil {
            preferences.removeObject(
                forKey: "activeDynamicProfileID"
            )
        }
    }

    /// Enables the experimental per-turn capability router. The selected
    /// package is cleared so the next request always starts from a toolless
    /// session and is classified against the current profile.
    @discardableResult
    func setDynamicRoutingEnabled(_ enabled: Bool) -> Bool {
        guard !enabled || dynamicRoutingFeatureEnabled else { return false }
        let changed = dynamicRoutingEnabled != enabled || dynamicRoutingToolIDs != nil
        dynamicRoutingEnabled = enabled
        resetDynamicRoutingSnapshot()
        preferences.set(enabled, forKey: "dynamicRoutingEnabled")
        return changed
    }

    /// Publishes the installed feature to the composer only after CoreAI has a
    /// cached specialization. Disabling the feature also closes any active
    /// routed tool boundary so later sessions return to their profile tools.
    @discardableResult
    func setDynamicRoutingFeatureEnabled(_ enabled: Bool) -> Bool {
        guard !enabled || AnchorSignalAssetDescriptor.current.isPrepared() else {
            return false
        }
        let changed = dynamicRoutingFeatureEnabled != enabled
            || (!enabled && dynamicRoutingEnabled)
        dynamicRoutingFeatureEnabled = enabled
        preferences.set(enabled, forKey: "dynamicRoutingFeatureEnabled")
        if !enabled {
            _ = setDynamicRoutingEnabled(false)
        }
        return changed
    }

    /// Classifies one prompt and stores only the resolved capability IDs. The
    /// caller owns the one required session rebuild when that set changes.
    func routeDynamicTools(for prompt: String) async throws -> Bool {
        guard dynamicRoutingEnabled, dynamicRoutingSupported else { return false }
        let revision = dynamicRoutingRevision
        let previouslyUsedProfileDefaults = dynamicRoutingDecision?.source == .fallback
        dynamicRoutingPresentationRevision &+= 1
        dynamicRoutingPromptPreview = Self.routingPromptPreview(for: prompt)
        // Clear the previous visual receipt before classifying the new prompt;
        // the active tool boundary remains in `dynamicRoutingToolIDs` until the
        // new decision is ready, so presentation state cannot alter execution.
        dynamicRoutingDecision = nil
        dynamicRoutingPreviewToolIDs = []
        dynamicRoutingPhase = .analyzing
        isDynamicRouting = true
        defer { isDynamicRouting = false }
        let allowedToolIDs = activeDynamicProfile?.resolvedToolIDs
            ?? Set(ToolCapabilityID.allCases)
        let decision = await dynamicRouter.classify(
            prompt: prompt,
            allowedToolIDs: allowedToolIDs
        )
        // A profile/thread transition during lazy model loading invalidates
        // this result; never install the old profile's capabilities afterward.
        try Task.checkCancellation()
        guard revision == dynamicRoutingRevision else { throw CancellationError() }
        let usesProfileDefaults = decision.source == .fallback
        let selectedToolIDs: Set<ToolCapabilityID>? = usesProfileDefaults ? nil : decision.toolIDs
        // A first failure must rebuild the initially toolless session even
        // though both selections are nil. Later failures reuse profile defaults.
        let changed = dynamicRoutingToolIDs != selectedToolIDs
            || previouslyUsedProfileDefaults != usesProfileDefaults
        if changed {
            // Names belong to the previous session until the rebuilt session
            // reports its definitions. The selected IDs below are the interim
            // presentation source, preventing stale package/tool combinations.
            dynamicRoutingToolNames = []
        }
        dynamicRoutingToolIDs = selectedToolIDs
        dynamicRoutingDecision = decision
        dynamicRoutingPreviewToolIDs = orderedToolIDs(decision.toolIDs)
        dynamicRoutingPhase = .selecting
        // Give SwiftUI a chance to render the selection stage without adding
        // a wall-clock delay to classification or session construction.
        await Task.yield()
        dynamicRoutingPhase = changed ? .assembling : .ready
        return changed
    }

    /// Selects the first session model from persisted configuration before a
    /// `LanguageModelSession` is created. This prevents startup from briefly
    /// binding Llama to the built-in localhost fallback when `models.json`
    /// points at another server.
    nonisolated static func initialRemoteModel(
        from models: [RemoteModelConfig],
        selectedID: String
    ) -> RemoteModelConfig {
        models.first(where: { $0.id == selectedID && $0.enabled })
            ?? models.first(where: { $0.enabled && $0.role == .local })
            ?? models.first(where: \.enabled)
            ?? RemoteModelConfig.fallbackLlama
    }

    func applyOnboarding(
        tuning: AgentTuningConfig,
        workspaceRoot: String? = nil
    ) {
        agentTuning = tuning
        skillsWorkspaceRoot = workspaceRoot
        availableSkills = configuredSkills()
    }

    func setOrchestratorMode(_ mode: OrchestratorMode) {
        orchestratorMode = mode
        preferences.set(mode.rawValue, forKey: "orchestratorMode")
        if mode == .orchestrator {
            resetDynamicRoutingSnapshot()
            activeBackend = .foundationApple
            clearDynamicProfileSelection()
            composerModel = "Apple · Orchestrator"
        } else {
            composerModel = activeBackend.rawValue
        }
    }

    func selectCodex(displayName: String, profileID: UUID? = nil) {
        resetDynamicRoutingSnapshot()
        clearDynamicProfileSelection()
        if let profileID,
           let profile = dynamicProfiles.first(where: {
               $0.id == profileID && $0.baseModelID == .codex
           }) {
            activeDynamicProfileID = profile.id
            preferences.set(
                profile.id.uuidString,
                forKey: "activeDynamicProfileID"
            )
            composerModel = profile.name
        } else {
            composerModel = "Codex · \(displayName)"
        }
        activeBackend = .codex
    }

    @discardableResult
    func selectBackend(_ backend: ModelBackend) -> Bool {
        clearDynamicProfileSelection()
        if backend == .foundationApple {
            resetDynamicRoutingSnapshot()
            activeBackend = .foundationApple
            composerModel = backend.rawValue
            return true
        }
        guard let model = remoteModels.first(where: {
            $0.enabled && isConfigured($0)
                && Self.backend(for: $0.role) == backend
        }) else { return false }
        selectRemoteModel(model)
        return true
    }

    @discardableResult
    func selectRemoteModel(id: String) -> Bool {
        guard let model = remoteModels.first(where: {
            $0.id == id && $0.enabled && isConfigured($0)
        }) else { return false }
        clearDynamicProfileSelection()
        selectRemoteModel(model)
        return true
    }

    @discardableResult
    func selectBuiltInProfile(_ id: ProfileBaseModelID, reasoning: ReasoningEffort? = nil) -> Bool {
        guard applyBaseModel(id) else { return false }
        // Old conversations may restore the retired orchestrator mode. A
        // successful explicit selection always returns to a standalone route.
        orchestratorMode = .standalone
        preferences.set(OrchestratorMode.standalone.rawValue, forKey: "orchestratorMode")
        clearDynamicProfileSelection()
        if let reasoning,
           ComposerProfileMenu.reasoningOptions(for: id, models: remoteModels).contains(reasoning) {
            setReasoningEffort(reasoning)
        }
        return true
    }

    @discardableResult
    func selectDynamicProfile(_ id: UUID) -> Bool {
        guard let profile = dynamicProfiles.first(where: { $0.id == id }),
              applyBaseModel(profile.baseModelID) else { return false }
        orchestratorMode = .standalone
        preferences.set(OrchestratorMode.standalone.rawValue, forKey: "orchestratorMode")
        activeDynamicProfileID = profile.id
        preferences.set(
            profile.id.uuidString,
            forKey: "activeDynamicProfileID"
        )
        composerModel = profile.name
        return true
    }

    func reloadDynamicProfiles(selecting id: UUID? = nil) throws -> Bool {
        dynamicProfiles = try DynamicProfileStore.live.load()
        let requestedID = id ?? activeDynamicProfileID
        if let requestedID,
           dynamicProfiles.contains(where: { $0.id == requestedID }) {
            return selectDynamicProfile(requestedID)
        }
        if activeDynamicProfileID != nil {
            clearDynamicProfileSelection()
            composerModel = activeBaseModelID.displayName
            return true
        }
        return false
    }

    /// Refreshes the profile catalog without selecting a profile or changing
    /// the active provider session. `/reload` uses this path so disk changes do
    /// not rebuild the open conversation or disturb its KV-cache prefix.
    func reloadDynamicProfilesPreservingSession() throws {
        dynamicProfiles = try DynamicProfileStore.live.load()
    }

    /// A display-name edit is metadata only: preserve the active configuration
    /// snapshot and KV cache until a real model/configuration selection occurs.
    func updateRemoteModelDisplayName(id: String, name: String) {
        guard let index = remoteModels.firstIndex(where: { $0.id == id }) else { return }
        remoteModels[index].name = name
        if activeRemoteModelID == id, activeDynamicProfileID == nil,
           activeBackend != .foundationApple, activeBackend != .codex,
           orchestratorMode == .standalone {
            composerModel = name
        }
    }

    func reloadRemoteModels() -> Bool {
        guard let configured = try? TurboCodeConfig.shared.loadRemoteModels(),
              !configured.isEmpty else { return false }
        // PCC-RETIREMENT: this compatibility gate can go with the backend.
        let loaded = RemoteModelConfig.addingExperimentalPCC(
            to: configured,
            preferences: preferences
        )
        remoteModels = loaded
        // Loading model metadata is safe at startup; credential validation is
        // deliberately deferred to an explicit model selection or request.
        let selected = loaded.first(where: {
            $0.id == activeRemoteModelID && $0.enabled
        }) ?? loaded.first(where: {
            $0.enabled && $0.role == .local
        }) ?? loaded.first(where: { $0.enabled })
        if let selected {
            activeRemoteModelID = selected.id
            if orchestratorMode == .standalone,
               activeBackend != .foundationApple,
               activeBackend != .codex {
                selectRemoteModel(selected)
            }
        }
        if let activeDynamicProfile {
            composerModel = activeDynamicProfile.name
        }
        return true
    }

    func applyAgentTuning(_ value: AgentTuningConfig) -> Bool {
        guard let validated = try? value.validated() else { return false }
        agentTuning = validated
        availableSkills = configuredSkills()
        return true
    }

    func refreshSkills(
        force: Bool = false,
        workspaceRoot: String? = nil
    ) -> Bool {
        if let workspaceRoot {
            skillsWorkspaceRoot = workspaceRoot
        }
        let discovered = configuredSkills()
        guard force || discovered != availableSkills else { return false }
        availableSkills = discovered
        return true
    }

    func resolvedPrompt(for displayText: String) -> String? {
        Self.resolvedPrompt(for: displayText, skills: resolvedMarkdownSkills)
    }

    /// Resolves host-owned Markdown slash syntax against an already-resolved
    /// catalog. Keeping this pure makes the catalog boundary testable without
    /// coupling prompt tests to the user's on-disk configuration.
    nonisolated static func resolvedPrompt(
        for displayText: String,
        skills: [TurboCodeSkillDefinition]
    ) -> String? {
        let trimmed = displayText.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard trimmed != "/skill" else { return nil }
        if trimmed == "/skills" {
            guard !skills.isEmpty else {
                return """
                The active profile has no Markdown skills selected. Report that
                no disk-backed `SKILL.md` skills are available. Do not list MCP
                integrations, Foundation Skills, plugins, or ordinary tools.
                """
            }
            let entries = skills
                .map { "- \($0.name): \($0.description)" }
                .joined(separator: "\n")
            return """
            The user asked for the Markdown skills available to the active profile.
            Reproduce only this exact catalog and do not add MCP integrations,
            Foundation Skills, plugins, or ordinary tools:

            Markdown skills (SKILL.md):
            \(entries)
            """
        }
        guard trimmed.hasPrefix("/") else { return displayText }

        let parts = trimmed.split(separator: " ", maxSplits: 2).map(String.init)
        let skillName: String
        let request: String
        if parts.first == "/skill" {
            guard parts.count >= 2 else { return nil }
            skillName = parts[1]
            request = parts.count == 3 ? parts[2] : ""
        } else {
            skillName = String((parts.first ?? "").dropFirst())
            request = parts.count >= 2
                ? parts.dropFirst().joined(separator: " ")
                : ""
        }
        guard let skill = skills.first(where: {
            $0.name == skillName
        }) else { return displayText }
        let userRequest = request.isEmpty
            ? "Apply this skill and respond appropriately to the selected command."
            : request
        return """
        The user explicitly selected the Markdown skill '\(skill.name)'. Its instructions follow.

        <skill name="\(skill.name)">
        \(skill.prompt)
        </skill>

        User request:
        \(userRequest)
        """
    }

    func setReasoningEffort(_ effort: ReasoningEffort) {
        preferences.set(effort.rawValue, forKey: "reasoningEffort")
        setServerReasoningOff(false)
        setServerReasoningLevel(nil)
    }

    /// Records a level the model's server declared, by its server name. The
    /// shared product preference moves to the nearest product level so other
    /// models follow the intent; "none" is the same choice as Off.
    func selectServerReasoningLevel(_ level: String, for id: ProfileBaseModelID) {
        guard let model = remoteModels.first(where: { $0.id == id.remoteModelID }),
              model.reasoningConfiguration.declaredServerLevels.contains(level) else { return }
        if level == RemoteReasoningConfiguration.serverLevelOff {
            setServerReasoningLevel(nil)
            setServerReasoningOff(true)
            return
        }
        if let effort = model.reasoningConfiguration.productEffort(forServerLevel: level) {
            setReasoningEffort(effort)
        }
        setServerReasoningOff(false)
        setServerReasoningLevel(level)
    }

    /// The server level a request to `model` sends, or nil when the model
    /// does not declare levels. Shown in the composer as the active choice.
    func serverLevel(for model: RemoteModelConfig?) -> String? {
        guard let model, model.supportsReasoning else { return nil }
        let configuration = model.reasoningConfiguration
        let levels = configuration.declaredServerLevels
        guard !levels.isEmpty else { return nil }
        if serverReasoningOff {
            return levels.contains(RemoteReasoningConfiguration.serverLevelOff)
                ? RemoteReasoningConfiguration.serverLevelOff : nil
        }
        if let serverReasoningLevel, levels.contains(serverReasoningLevel) {
            return serverReasoningLevel
        }
        guard !configuration.supportedEfforts.isEmpty else { return nil }
        return configuration.resolvedEffort(persistedReasoningEffort).serverLevelName
    }

    /// The copy of `model` a session receives: it carries the server level
    /// chosen in the composer, which `requestDirective` sends verbatim.
    private func sessionModel(_ model: RemoteModelConfig?) -> RemoteModelConfig? {
        model.map(sessionModel)
    }

    private func sessionModel(_ model: RemoteModelConfig) -> RemoteModelConfig {
        var model = model
        model.reasoningConfiguration.selectedServerLevel = serverLevel(for: model)
        return model
    }

    private func setServerReasoningLevel(_ value: String?) {
        serverReasoningLevel = value
        preferences.set(value, forKey: "serverReasoningLevel")
    }

    /// Records "Off" only for a model that declared server effort levels;
    /// other models have no way to honour it, so the request is ignored.
    func selectServerReasoningOff(for id: ProfileBaseModelID) {
        guard let model = remoteModels.first(where: { $0.id == id.remoteModelID }),
              !model.reasoningConfiguration.supportedEfforts.isEmpty else { return }
        setServerReasoningOff(true)
    }

    private func setServerReasoningOff(_ value: Bool) {
        serverReasoningOff = value
        preferences.set(value, forKey: "serverReasoningOff")
    }

    func isConfigured(_ model: RemoteModelConfig) -> Bool {
        Self.hasCredential(for: model)
    }

    /// Credential checks are reserved for explicit model selection and
    /// provider-management UI; bootstrap paths do not call this helper.
    private static func hasCredential(for model: RemoteModelConfig) -> Bool {
        guard let credential = model.credential else { return true }
        return CredentialStore.contains(account: credential)
    }

    /// Produces one immutable configuration snapshot for the execution owner.
    /// Loading workspace instructions here also advances the revision observed
    /// by the configuration facade, but no provider object is built or retained.
    func makeSessionConfiguration(
        workspaceRoot: String,
        cowork: CoworkSessionContext? = nil
    ) -> ModelSessionConfiguration {
        // A Cowork session never sees the host workspace: no root, no
        // AGENTS.md, no dynamic routing, and no host-side plugins.
        let workspaceRoot = cowork == nil ? workspaceRoot : ""
        let workspaceInstructions = cowork == nil
            ? WorkspaceInstructionsLoader.load(from: workspaceRoot)
            : nil
        // Cowork configurations load no instructions; keeping the Coding
        // revision intact avoids a spurious rebuild on every Cowork turn.
        if cowork == nil {
            workspaceInstructionsRevision = workspaceInstructions?.revision
        }
        let delegateModel = delegateRemoteModel
        let sessionSkills = resolvedMarkdownSkills
        // Disable the override on failure so the factory follows its existing
        // profile path, rather than interpreting nil as the initial empty session.
        let usesDynamicTools = cowork == nil
            && dynamicRoutingEnabled && dynamicRoutingSupported
            && dynamicRoutingDecision?.source != .fallback
        var configuration = ModelSessionConfiguration(
            backend: activeBackend,
            activeRemoteModel: sessionModel(activeRemoteModel),
            delegateRemoteModel: sessionModel(delegateModel),
            orchestratorMode: orchestratorMode,
            workspaceRoot: workspaceRoot,
            agentTuning: agentTuning,
            availableSkills: sessionSkills,
            documentationStore: .live,
            activeDynamicProfile: activeDynamicProfile,
            dynamicRoutingEnabled: usesDynamicTools,
            dynamicRoutingToolIDs: usesDynamicTools
                ? dynamicRoutingToolIDs
                : nil,
            reasoningEffort: reasoningEffort,
            delegateReasoningEffort: reasoningEffort(for: delegateModel),
            activeTemperature: temperature(for: activeRemoteModel),
            delegateTemperature: temperature(for: delegateModel),
            delegateToolIDs: activeDynamicProfile?.resolvedWorkerToolIDs,
            delegateWorkers: resolvedDelegateWorkers,
            dropsCompletedToolCalls: shouldDropCompletedToolCalls,
            workspaceInstructions: workspaceInstructions,
            activePluginTools: cowork == nil && agentTuning.experimental.thirdPartyPluginsEnabled
                ? activePluginTools
                : [],
            cowork: cowork
        )
        configuration.systemPrompts = systemPrompts
        return configuration
    }

    /// Replaces the prompts sessions are built with. Returns whether they
    /// changed, so the caller rebuilds the session only when it must.
    func applySystemPrompts(_ value: ResolvedSystemPrompts) -> Bool {
        guard value != systemPrompts else { return false }
        systemPrompts = value
        return true
    }

    /// Replaces the provider-neutral activation snapshot without changing the
    /// persisted profile catalog. Session rebuild policy remains owned by the
    /// caller that explicitly changes plugin activation.
    func setActivePluginTools(_ tools: [TypeScriptPluginToolBinding]) {
        activePluginTools = tools.sorted {
            $0.snapshot.id.rawValue < $1.snapshot.id.rawValue
        }
    }

    /// Detects instruction edits without rebuilding stable sessions on every turn.
    func workspaceInstructionsChanged(in workspaceRoot: String) -> Bool {
        WorkspaceInstructionsLoader.load(from: workspaceRoot)?.revision
            != workspaceInstructionsRevision
    }

    private func configuredSkills() -> [TurboCodeSkillDefinition] {
        // Discovery is intentionally independent from profile and integration
        // settings. Only an explicit custom profile allowlist narrows it later.
        return TurboCodeConfig.shared.loadSkills(
            workspaceRoot: skillsWorkspaceRoot
        )
    }

    private static func backend(for role: RemoteModelRole) -> ModelBackend {
        switch role {
        case .local: .llamaServer
        // PCC-RETIREMENT: remove the retired provider route with its backend.
        case .pcc: .foundationServe
        case .premium: .premium
        }
    }

    private func selectRemoteModel(_ model: RemoteModelConfig) {
        resetDynamicRoutingSnapshot()
        activeRemoteModelID = model.id
        preferences.set(model.id, forKey: "activeRemoteModelID")
        activeBackend = Self.backend(for: model.role)
        composerModel = model.name
    }

    private func applyBaseModel(_ id: ProfileBaseModelID) -> Bool {
        if id == .codex {
            resetDynamicRoutingSnapshot()
            activeBackend = .codex
            composerModel = id.displayName
            return true
        }
        if id == .onDevice {
            resetDynamicRoutingSnapshot()
            activeBackend = .foundationApple
            composerModel = id.displayName
            return true
        }
        guard let remoteID = id.remoteModelID,
              let model = remoteModels.first(where: {
                  $0.id == remoteID && $0.enabled
              }),
              isConfigured(model) else { return false }
        selectRemoteModel(model)
        return true
    }

    private func clearDynamicProfileSelection() {
        activeDynamicProfileID = nil
        preferences.removeObject(forKey: "activeDynamicProfileID")
    }

    func resetDynamicRoutingSnapshot() {
        dynamicRoutingRevision = UUID()
        dynamicRoutingToolIDs = nil
        dynamicRoutingDecision = nil
        dynamicRoutingPhase = .idle
        dynamicRoutingPromptPreview = ""
        dynamicRoutingPreviewToolIDs = []
        dynamicRoutingPresentationRevision &+= 1
        dynamicRoutingToolNames = []
    }

    func recordDynamicRoutingTools(_ names: [String]) {
        guard dynamicRoutingEnabled, dynamicRoutingSupported else {
            dynamicRoutingToolNames = []
            return
        }
        dynamicRoutingToolNames = names
        if dynamicRoutingDecision != nil {
            dynamicRoutingPhase = .ready
        }
    }

    /// One presentation contract shared by the composer and routing inspector.
    /// Runtime names win after a rebuild; selected capability names cover the
    /// short interval before the new session publishes its definitions.
    var dynamicRoutingPresentedToolNames: [String] {
        if !dynamicRoutingToolNames.isEmpty {
            return dynamicRoutingToolNames
        }
        return dynamicRoutingPreviewToolIDs.map {
            ModelToolCatalog.descriptor(for: $0).name
        }
    }

    private func orderedToolIDs(_ ids: Set<ToolCapabilityID>) -> [ToolCapabilityID] {
        ids.sorted {
            ModelToolCatalog.descriptor(for: $0).name
                .localizedStandardCompare(ModelToolCatalog.descriptor(for: $1).name)
                == .orderedAscending
        }
    }

    private static func routingPromptPreview(for prompt: String) -> String {
        let normalized = prompt
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        guard normalized.count > 180 else { return normalized }
        return String(normalized.prefix(177)) + "…"
    }

    private func reasoningEffort(
        for model: RemoteModelConfig?
    ) -> ReasoningEffort? {
        guard let model, model.supportsReasoning else { return nil }
        // Nil becomes `enable_thinking: false` on the wire for this mode.
        if serverReasoningOff,
           !model.reasoningConfiguration.supportedEfforts.isEmpty {
            return nil
        }
        // Server-declared levels may exclude the shared preference; resolve it
        // here so the session snapshot names the level actually sent.
        return model.reasoningConfiguration.resolvedEffort(persistedReasoningEffort)
    }

    /// One chooser is shared by the eligible local and on-device sessions so
    /// switching between them preserves intent. Non-local remote transports
    /// never receive the prompt-level X-High policy.
    private var persistedReasoningEffort: ReasoningEffort {
        let raw = preferences.string(forKey: "reasoningEffort")
            ?? ReasoningEffort.medium.rawValue
        return ReasoningEffort(rawValue: raw) ?? .medium
    }

    private var delegateRemoteModel: RemoteModelConfig {
        let requestedWorkerID = activeDynamicProfile?.resolvedWorkerModelID(
            fallback: agentTuning.orchestrator.delegateModelID
        ) ?? agentTuning.orchestrator.delegateModelID
        return remoteModels.first(where: {
            $0.id == requestedWorkerID
                && $0.enabled
        }) ?? remoteModels.first(where: {
            $0.enabled && $0.role == .local
        }) ?? activeRemoteModel.flatMap {
            $0.enabled ? $0 : nil
        } ?? remoteModels.first(where: {
            $0.enabled
        }) ?? RemoteModelConfig.fallbackLlama
    }

    /// Resolves profile-owned worker slots without probing endpoint capacity.
    /// Repeating a remote model is an explicit promise that its configured
    /// backend can accept the corresponding number of concurrent requests.
    private var resolvedDelegateWorkers: [ModelWorkerConfiguration] {
        let fallbackID = agentTuning.orchestrator.delegateModelID
        let definitions: [ProfileWorkerConfiguration]
        if let profile = activeDynamicProfile, profile.usesDelegation {
            definitions = profile.resolvedWorkers(fallback: fallbackID)
        } else {
            let modelID = ProfileBaseModelID(rawValue: fallbackID)
                .flatMap { ProfileBaseModelID.workerCases.contains($0) ? $0 : nil }
                ?? .llama
            definitions = [
                ProfileWorkerConfiguration(
                    name: "Delegated Worker",
                    modelID: modelID,
                    toolIDs: activeDynamicProfile?.workerToolIDs
                )
            ]
        }
        return definitions.map { worker in
            let remote = worker.modelID.remoteModelID.flatMap { remoteID in
                remoteModels.first(where: { $0.id == remoteID && $0.enabled })
                    ?? RemoteModelConfig.defaults.first(where: {
                        $0.id == remoteID
                    })
            }
            return ModelWorkerConfiguration(
                id: worker.id,
                name: worker.name,
                modelID: worker.modelID,
                remoteModel: sessionModel(remote),
                toolIDs: worker.resolvedToolIDs,
                reasoningEffort: worker.modelID == .onDevice
                    ? persistedReasoningEffort
                    : reasoningEffort(for: remote),
                temperature: worker.modelID == .onDevice
                    ? nil
                    : temperature(for: remote),
                roleDescription: worker.roleDescription
            )
        }
    }

    private func temperature(for model: RemoteModelConfig?) -> Double? {
        guard let model else { return nil }
        if model.reasoningTransport == .deepseekThinking,
           reasoningEffort(for: model) != nil {
            return nil
        }
        return model.temperature
    }

    private var shouldDropCompletedToolCalls: Bool {
        ModelHistoryPolicy.dropsCompletedToolCalls(
            backend: activeBackend,
            reasoningTransport: activeRemoteModel?.reasoningTransport
        )
    }

}
