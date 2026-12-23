import Foundation

nonisolated enum ProfileBaseModelID: String, CaseIterable, Codable, Identifiable, Sendable, Hashable {
    case onDevice = "on-device"
    case llama
    case pcc = "apple-pcc"
    case deepseek
    /// The `anthropic` record of `models.json`, sent through the Messages API.
    case anthropic
    case codex

    /// Every selectable conversation backend has a discoverable default.
    static let builtInCases: [Self] = [.onDevice, .llama, .deepseek, .anthropic, .codex]
    /// These models expose the structured `delegate_task` route when selected
    /// in a custom profile. The built-in on-device profile remains direct;
    /// opting into this capability is an explicit override choice.
    static let delegationCases: [Self] = [.onDevice, .llama, .deepseek, .anthropic, .codex]
    /// Models available when creating or editing a custom profile. Codex
    /// also supports overrides with App Server and reasoning configuration.
    static let profileCases: [Self] = [.onDevice, .llama, .deepseek, .anthropic, .codex]
    /// Compatibility alias for integrations that still describe the route as
    /// coordinator/worker. New UI and runtime code should use `delegationCases`.
    static let coordinatorCases: [Self] = delegationCases
    /// Worker routes supported by the bounded task runner. On-device uses a
    /// native Foundation Models session; remote workers use their configured
    /// provider endpoint. Anthropic is not a worker yet: worker sessions have
    /// not been checked against its append-only history requirement, and a
    /// trimmed history would invalidate signed thinking mid-task.
    static let workerCases: [Self] = [.onDevice, .llama, .deepseek]

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .onDevice: "On-device"
        case .llama: "Llama"
        case .pcc: "Apple PCC"
        case .deepseek: "DeepSeek"
        case .anthropic: "Anthropic"
        case .codex: "Codex"
        }
    }

    /// Greedy decoding needs a sampling setting the provider honours. Neither
    /// DeepSeek Thinking nor Anthropic's Messages API (which rejects
    /// `temperature` and `top_p` on the API version TurboCode sends) has one.
    var supportsGreedyMode: Bool {
        self != .deepseek && self != .anthropic
    }

    var systemImage: String {
        switch self {
        case .onDevice: "apple.logo"
        case .llama: "desktopcomputer"
        case .pcc: "cloud"
        case .deepseek: "sparkles"
        case .anthropic: "asterisk"
        case .codex: "chevron.left.forwardslash.chevron.right"
        }
    }

    var remoteModelID: String? {
        switch self {
        case .onDevice, .codex: nil
        case .llama, .pcc, .deepseek, .anthropic: rawValue
        }
    }
}

/// Resolves each destination independently of the active provider. Inspecting
/// a submenu must not select a model, access credentials, or connect to it.
nonisolated enum ComposerProfileMenu {
    static let defaults: [ProfileBaseModelID] = [.onDevice, .codex, .llama, .deepseek, .anthropic]

    /// PCC is listed only while its experimental setting adds the model.
    static func entries(models: [RemoteModelConfig]) -> [ProfileBaseModelID] {
        defaults + (models.contains(where: \.isRetiredPCC) ? [.pcc] : [])
    }

    static func name(for id: ProfileBaseModelID, models: [RemoteModelConfig]) -> String {
        models.first { $0.id == id.remoteModelID }?.name ?? id.displayName
    }

    static func reasoningOptions(
        for id: ProfileBaseModelID,
        models: [RemoteModelConfig]
    ) -> [ReasoningEffort] {
        if id == .onDevice { return ReasoningEffort.allCases }
        guard let model = models.first(where: { $0.id == id.remoteModelID }),
              model.supportsReasoning else { return [] }
        // Levels read from the server's `/props` are authoritative.
        let serverLevels = model.reasoningConfiguration.supportedEfforts
        if !serverLevels.isEmpty { return serverLevels }
        guard model.reasoningTransport == .deepseekThinking
                || model.reasoningConfiguration.mode == .requestTokenBudget else { return [] }
        return id == .llama ? ReasoningEffort.allCases : [.low, .medium, .high]
    }

    /// Levels the model's chat template declared in `/props`, in the
    /// server's order and spelling; empty for every other kind of model.
    static func serverLevels(
        for id: ProfileBaseModelID,
        models: [RemoteModelConfig]
    ) -> [String] {
        guard id != .onDevice, id != .codex,
              let model = models.first(where: { $0.id == id.remoteModelID }),
              model.supportsReasoning else { return [] }
        return model.reasoningConfiguration.declaredServerLevels
    }

    /// A server level as the composer shows it: the server's own word with a
    /// capital first letter ("max" → "Max").
    static func displayName(forServerLevel level: String) -> String {
        // A level the product also has keeps the product spelling, so
        // Anthropic's `xhigh` reads "X-High" as everywhere else.
        if let effort = ReasoningEffort.allCases.first(where: { $0.serverLevelName == level }) {
            return effort.rawValue
        }
        return level.prefix(1).uppercased() + level.dropFirst()
    }
}

/// One executable worker slot owned by a custom profile.
///
/// Multiple slots may target the same provider. In that case their count is
/// the profile's declared concurrency, which must not exceed the capacity of
/// the configured endpoint (for example llama-server's `--parallel` value).
nonisolated struct ProfileWorkerConfiguration: Identifiable, Codable, Hashable, Sendable {
    static let maximumCount = 4

    let id: UUID
    var name: String
    /// Optional routing guidance; older profiles remain general-purpose.
    var roleDescription: String?
    var modelID: ProfileBaseModelID
    /// `nil` means the complete compatible worker catalog. An empty array is
    /// intentionally text-only and therefore differs from the default.
    var toolIDs: [String]?

    init(
        id: UUID = UUID(),
        name: String,
        modelID: ProfileBaseModelID,
        toolIDs: [String]? = nil,
        roleDescription: String? = nil
    ) {
        self.id = id
        self.name = name
        self.roleDescription = roleDescription
        self.modelID = modelID
        self.toolIDs = toolIDs?.uniqued()
    }

    var resolvedToolIDs: Set<ToolCapabilityID>? {
        toolIDs.map { ids in
            Set(ids.compactMap(ToolCapabilityID.init(rawValue:)))
                .intersection(ModelToolCatalog.delegateToolIDs)
        }
    }
}

nonisolated enum ProfileExecutionRole: String, CaseIterable, Identifiable, Sendable, Hashable {
    case direct
    case coordinatorWorker

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .direct: "Direct Model"
        case .coordinatorWorker: "Coordinator → Worker"
        }
    }

    var summary: String {
        switch self {
        case .direct:
            "The selected model handles requests with its included capabilities."
        case .coordinatorWorker:
            "The coordinator plans the request and delegates bounded implementation tasks to the selected worker."
        }
    }
}

nonisolated struct UserDynamicProfile: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var summary: String
    var baseModelID: ProfileBaseModelID
    /// The provider-backed worker used when `delegate_task` is included.
    ///
    /// `nil` is retained for profiles written before M4.3 and resolves through
    /// the global worker preference, preserving their previous behavior.
    var workerModelID: String?
    /// Optional App Server selections owned by a Codex profile.
    ///
    /// Missing values deliberately mean "use the current Codex default", so
    /// profiles written before this field existed remain valid and selectable.
    var codexModelID: String?
    var codexReasoningEffort: CodexReasoningEffort?
    /// Optional worker capability override. `nil` preserves the safe, simple
    /// default: the selected worker receives its complete delegate tool set.
    /// An empty array is meaningful and represents a text-only worker profile.
    var workerToolIDs: [String]?
    /// Independently configurable worker slots. Empty preserves the version-2
    /// single-worker representation until validation or editing materializes
    /// it, keeping existing profile files source-compatible.
    var workers: [ProfileWorkerConfiguration]
    var greedyMode: Bool
    var toolIDs: [String]
    /// External tool selections are persisted separately from the closed
    /// built-in `ToolCapabilityID` catalog. Values use `pluginID/toolName`.
    var pluginToolIDs: [String]
    var skillIDs: [String]
    /// Studio (Cowork) tool selection, independent of the Coding `toolIDs`.
    ///
    /// `nil` means "Studio's full default surface" so profiles written before
    /// this field existed keep today's behavior. A list can only turn off
    /// `ModelToolCatalog.studioOptionalToolIDs`; required tools stay on and
    /// host tool IDs are discarded, so an edited file can never put a Mac tool
    /// in a VM session.
    var studioToolIDs: [String]?
    /// Studio selection of the user's own skills, by name. `nil` keeps the
    /// user skills the Coding selection allows. Bundled Studio skills (and a
    /// user skill overriding one by name) are always offered and are not
    /// governed by this list; connector skills follow the connector.
    var studioSkillIDs: [String]?
    let createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        summary: String = "",
        baseModelID: ProfileBaseModelID,
        workerModelID: String? = nil,
        codexModelID: String? = nil,
        codexReasoningEffort: CodexReasoningEffort? = nil,
        workerToolIDs: [String]? = nil,
        workers: [ProfileWorkerConfiguration] = [],
        greedyMode: Bool = false,
        toolIDs: [String] = [],
        pluginToolIDs: [String] = [],
        skillIDs: [String] = [],
        studioToolIDs: [String]? = nil,
        studioSkillIDs: [String]? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.summary = summary
        self.baseModelID = baseModelID
        self.workerModelID = workerModelID
        self.codexModelID = codexModelID
        self.codexReasoningEffort = codexReasoningEffort
        self.workerToolIDs = workerToolIDs?.uniqued()
        self.workers = workers
        self.greedyMode = greedyMode
        self.toolIDs = toolIDs.uniqued()
        self.pluginToolIDs = pluginToolIDs.uniqued()
        self.skillIDs = skillIDs.uniqued()
        self.studioToolIDs = studioToolIDs?.uniqued()
        self.studioSkillIDs = studioSkillIDs?.uniqued()
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, summary, baseModelID, workerModelID
        case codexModelID, codexReasoningEffort
        case workerToolIDs, workers
        case greedyMode, toolIDs, pluginToolIDs, skillIDs
        case studioToolIDs, studioSkillIDs
        case createdAt, updatedAt
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        summary = try values.decodeIfPresent(String.self, forKey: .summary) ?? ""
        baseModelID = try values.decode(ProfileBaseModelID.self, forKey: .baseModelID)
        workerModelID = try values.decodeIfPresent(String.self, forKey: .workerModelID)
        codexModelID = try values.decodeIfPresent(String.self, forKey: .codexModelID)
        codexReasoningEffort = try values.decodeIfPresent(
            CodexReasoningEffort.self,
            forKey: .codexReasoningEffort
        )
        workerToolIDs = try values.decodeIfPresent(
            [String].self,
            forKey: .workerToolIDs
        )?.uniqued()
        workers = try values.decodeIfPresent(
            [ProfileWorkerConfiguration].self,
            forKey: .workers
        ) ?? []
        greedyMode = try values.decodeIfPresent(Bool.self, forKey: .greedyMode) ?? false
        toolIDs = try values.decodeIfPresent([String].self, forKey: .toolIDs) ?? []
        pluginToolIDs = try values.decodeIfPresent(
            [String].self,
            forKey: .pluginToolIDs
        )?.uniqued() ?? []
        skillIDs = try values.decodeIfPresent([String].self, forKey: .skillIDs) ?? []
        studioToolIDs = try values.decodeIfPresent(
            [String].self,
            forKey: .studioToolIDs
        )?.uniqued()
        studioSkillIDs = try values.decodeIfPresent(
            [String].self,
            forKey: .studioSkillIDs
        )?.uniqued()
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }

    var resolvedToolIDs: Set<ToolCapabilityID> {
        // Profiles saved before the unified SwiftPM wrapper keep their capability
        // after upgrade instead of silently losing package initialization.
        var result = Set(toolIDs.compactMap { rawID in
            rawID == "swift_package_init"
                ? ToolCapabilityID.swiftPackageManager
                : ToolCapabilityID(rawValue: rawID)
        })
        if !skillIDs.isEmpty {
            result.insert(.loadSkill)
        }
        if !ProfileBaseModelID.delegationCases.contains(baseModelID) {
            // Delegate Task is a managed production route, not a portable
            // capability that arbitrary custom models may enable by stale data.
            result.remove(.delegateTask)
        }
        return result
    }

    /// The Studio tools this profile keeps, or `nil` for the full default.
    ///
    /// Intersected with the VM catalog so the result can only remove tools
    /// from `ModelToolCatalog.coworkPlan`; see `studioToolIDs`.
    var resolvedStudioToolIDs: Set<ToolCapabilityID>? {
        guard let studioToolIDs else { return nil }
        return Set(studioToolIDs.compactMap(ToolCapabilityID.init(rawValue:)))
            .intersection(ModelToolCatalog.studioSelectableToolIDs)
    }

    /// Whether the Studio selection keeps `id`. With no selection every
    /// selectable Studio tool is kept.
    func containsStudioTool(_ id: ToolCapabilityID) -> Bool {
        if ModelToolCatalog.studioRequiredToolIDs.contains(id) { return true }
        return resolvedStudioToolIDs?.contains(id)
            ?? ModelToolCatalog.studioSelectableToolIDs.contains(id)
    }

    /// Adds or removes one Studio tool. The first edit materializes the full
    /// default so removing one tool keeps the others; the stored order is the
    /// catalog order so the file does not depend on click order.
    mutating func setStudioTool(_ id: ToolCapabilityID, included: Bool) {
        guard ModelToolCatalog.studioOptionalToolIDs.contains(id) else { return }
        var selected = resolvedStudioToolIDs ?? ModelToolCatalog.studioSelectableToolIDs
        if included { selected.insert(id) } else { selected.remove(id) }
        studioToolIDs = ModelToolCatalog.studioSelectableToolOrder
            .filter(selected.contains)
            .map(\.rawValue)
    }

    /// Whether the Studio skill selection keeps `name`. `defaultNames` is
    /// what an unselected profile offers today (see
    /// `DynamicProfileRuntimeSelection.studioSkills`).
    func containsStudioSkill(_ name: String, defaultNames: [String]) -> Bool {
        (studioSkillIDs ?? defaultNames).contains(name)
    }

    /// Adds or removes one Studio skill, materializing `defaultNames` on the
    /// first edit for the same reason as `setStudioTool`.
    mutating func setStudioSkill(_ name: String, included: Bool, defaultNames: [String]) {
        var selected = studioSkillIDs ?? defaultNames
        if included, !selected.contains(name) {
            selected.append(name)
        } else if !included {
            selected.removeAll { $0 == name }
        }
        studioSkillIDs = selected
    }

    /// Resolves only well-formed external capability IDs. Built-in IDs never
    /// enter this set, so provider adapters can apply separate policies.
    var resolvedPluginToolIDs: Set<TypeScriptPluginToolID> {
        Set(pluginToolIDs.compactMap(TypeScriptPluginToolID.init(rawValue:)))
    }

    /// The single source of truth for profile orchestration.
    ///
    /// A custom profile is delegated when its resolved capability set contains
    /// `delegate_task`; there is no separately persisted execution role.
    var usesDelegation: Bool {
        resolvedToolIDs.contains(.delegateTask)
    }

    /// Returns the explicit worker selection while preserving `nil` as the
    /// backwards-compatible "all worker tools" state.
    var resolvedWorkerToolIDs: Set<ToolCapabilityID>? {
        if let first = workers.first {
            return first.resolvedToolIDs
        }
        return workerToolIDs.map { ids in
            Set(ids.compactMap(ToolCapabilityID.init(rawValue:)))
                .intersection(ModelToolCatalog.delegateToolIDs)
        }
    }

    /// Resolves the version-3 worker list while projecting a version-2 profile
    /// into one stable slot. The fallback is consulted only for legacy files
    /// that intentionally omitted their worker selection.
    func resolvedWorkers(fallback: String) -> [ProfileWorkerConfiguration] {
        guard workers.isEmpty else {
            return Array(workers.prefix(ProfileWorkerConfiguration.maximumCount))
        }
        let fallbackID = ProfileBaseModelID(rawValue: fallback)
        let legacyID = workerModelID.flatMap(ProfileBaseModelID.init(rawValue:))
        let modelID = [legacyID, fallbackID, .llama]
            .compactMap { $0 }
            .first(where: { ProfileBaseModelID.workerCases.contains($0) })
            ?? .llama
        return [
            ProfileWorkerConfiguration(
                // Legacy profiles need a stable destination before materialization.
                id: id,
                name: "Delegated Worker",
                modelID: modelID,
                toolIDs: workerToolIDs
            )
        ]
    }

    /// Converts the legacy projection into editable worker slots and keeps the
    /// first-slot compatibility fields synchronized for older runtime readers.
    mutating func materializeWorkers(fallback: String) {
        if workers.isEmpty {
            workers = resolvedWorkers(fallback: fallback)
        }
        synchronizeLegacyWorkerProjection()
    }

    mutating func synchronizeLegacyWorkerProjection() {
        guard let first = workers.first else { return }
        workerModelID = first.modelID.rawValue
        workerToolIDs = first.toolIDs
    }

    /// Compatibility name retained for older callers while the product UI
    /// speaks in terms of profiles and delegation capability.
    @available(*, deprecated, message: "Use usesDelegation instead.")
    var isCoordinatorProfile: Bool { usesDelegation }

    /// Compatibility projection for older persisted-profile evaluations. It
    /// is derived and never drives UI or runtime selection.
    @available(*, deprecated, message: "Use usesDelegation instead.")
    var executionRole: ProfileExecutionRole {
        usesDelegation ? .coordinatorWorker : .direct
    }

    /// Compatibility migration helper for older creation flows. New code should
    /// include or remove `delegate_task` directly through `setTool`.
    mutating func setExecutionRole(_ role: ProfileExecutionRole) {
        switch role {
        case .direct:
            toolIDs.removeAll { $0 == ToolCapabilityID.delegateTask.rawValue }
            if baseModelID == .codex {
                // Codex custom profiles are currently route definitions; its
                // direct model/reasoning surface remains in the composer.
                // Returning to direct execution therefore selects the existing
                // customizable powerful-model profile instead of showing a
                // model that this editor cannot truthfully customize.
                baseModelID = .deepseek
            }
        case .coordinatorWorker:
            if !ProfileBaseModelID.delegationCases.contains(baseModelID) {
                baseModelID = .deepseek
            }
            // Enabling the route makes the worker selection self-contained.
            // Invalid legacy IDs are treated like an omitted selection so a
            // removed provider cannot remain embedded in a new route.
            if !ProfileBaseModelID.workerCases.contains(where: {
                $0.rawValue == (workerModelID ?? "")
            }) {
                workerModelID = ProfileBaseModelID.llama.rawValue
            }
            greedyMode = false
            if !toolIDs.contains(ToolCapabilityID.delegateTask.rawValue) {
                toolIDs.append(ToolCapabilityID.delegateTask.rawValue)
            }
            materializeWorkers(fallback: ProfileBaseModelID.llama.rawValue)
        }
    }

    func validated() throws -> UserDynamicProfile {
        var value = self
        value.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        value.workerModelID = workerModelID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.workerModelID?.isEmpty == true {
            // Keep empty values equivalent to the pre-M4.3 nil state instead
            // of persisting a second representation of "use the fallback".
            value.workerModelID = nil
        }
        value.codexModelID = codexModelID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.codexModelID?.isEmpty == true {
            value.codexModelID = nil
        }
        guard !value.name.isEmpty else { throw UserDynamicProfileError.missingName }
        guard value.name.count <= 64 else { throw UserDynamicProfileError.nameTooLong }
        value.toolIDs = toolIDs.uniqued()
        value.skillIDs = skillIDs.uniqued()
        if value.usesDelegation {
            // Delegated profiles use a worker route, so greedy sampling on the
            // coordinator is an invalid persisted combination. Preserve nil
            // for legacy worker selection, but repair an explicit stale ID.
            value.greedyMode = false
            if let workerModelID = value.workerModelID,
               !ProfileBaseModelID.workerCases.contains(where: {
                   $0.rawValue == workerModelID
               }) {
                value.workerModelID = ProfileBaseModelID.llama.rawValue
            }
            value.materializeWorkers(
                fallback: value.workerModelID
                    ?? ProfileBaseModelID.llama.rawValue
            )
        }
        value.workerToolIDs = workerToolIDs?
            .filter { id in
                guard let capability = ToolCapabilityID(rawValue: id) else {
                    return false
                }
                return ModelToolCatalog.delegateToolIDs.contains(capability)
            }
            .uniqued()
        var seenWorkerIDs: Set<UUID> = []
        value.workers = Array(value.workers.prefix(ProfileWorkerConfiguration.maximumCount))
            .enumerated()
            .map { index, worker in
                let validID = seenWorkerIDs.insert(worker.id).inserted
                    ? worker.id
                    : UUID()
                seenWorkerIDs.insert(validID)
                let trimmedName = worker.name.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                let modelID = ProfileBaseModelID.workerCases.contains(worker.modelID)
                    ? worker.modelID
                    : .llama
                let toolIDs = worker.toolIDs?.filter { rawID in
                    guard let capability = ToolCapabilityID(rawValue: rawID) else {
                        return false
                    }
                    return ModelToolCatalog.delegateToolIDs.contains(capability)
                }.uniqued()
                return ProfileWorkerConfiguration(
                    id: validID,
                    name: trimmedName.isEmpty ? "Worker \(index + 1)" : trimmedName,
                    modelID: modelID,
                    toolIDs: toolIDs,
                    roleDescription: worker.roleDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        if value.usesDelegation, value.workers.isEmpty {
            value.materializeWorkers(
                fallback: value.workerModelID
                    ?? ProfileBaseModelID.llama.rawValue
            )
        }
        value.synchronizeLegacyWorkerProjection()
        return value
    }

    /// Resolves legacy profiles through the prior global preference while new
    /// profiles keep the route reproducible in their persisted definition.
    func resolvedWorkerModelID(fallback: String) -> String {
        if let first = workers.first,
           ProfileBaseModelID.workerCases.contains(first.modelID) {
            return first.modelID.rawValue
        }
        guard let workerModelID,
              ProfileBaseModelID.workerCases.contains(where: {
                  $0.rawValue == workerModelID
              }) else {
            return fallback
        }
        return workerModelID
    }
}

nonisolated enum UserDynamicProfileError: LocalizedError {
    case missingName
    case nameTooLong
    case duplicateName(String)
    case profileNotFound

    var errorDescription: String? {
        switch self {
        case .missingName: "Enter a profile name."
        case .nameTooLong: "Profile names must be 64 characters or fewer."
        case .duplicateName(let name): "A profile named '\(name)' already exists."
        case .profileNotFound: "The selected profile no longer exists."
        }
    }
}

private nonisolated extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
