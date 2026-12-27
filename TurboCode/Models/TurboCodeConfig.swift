import Foundation

// MARK: - TurboCode Configuration

/// Manages the `~/.turbocode/` directory and configuration files.
/// Created on first launch with sensible defaults.
public final class TurboCodeConfig {
    public static let shared = TurboCodeConfig()

    private let rootURL: URL

    private init() {
        rootURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".turbocode", isDirectory: true)
    }

    /// Injectable root used by first-launch and migration tests.
    init(rootURL: URL) {
        self.rootURL = rootURL
    }

    private var modelsURL: URL { rootURL.appendingPathComponent("models.json") }
    public var modelsConfigurationURL: URL { modelsURL }
    public var dynamicProfilesURL: URL { rootURL.appendingPathComponent("profiles.json") }
    /// The single canonical installation root for TypeScript plugins.
    public var pluginsDirectoryURL: URL {
        rootURL.appendingPathComponent("plugins", isDirectory: true)
    }
    /// Local SDK packages are kept outside installed plugins so ordinary
    /// TypeScript projects can import the stable package name without a
    /// relative path into TurboCode's source tree.
    public var sdkDirectoryURL: URL {
        rootURL.appendingPathComponent("sdk", isDirectory: true)
    }
    public var agentTuningConfigurationURL: URL { agentTuningURL }
    private var agentTuningURL: URL { rootURL.appendingPathComponent("config.json") }
    private var sessionsDir: URL { rootURL.appendingPathComponent("sessions") }
    public var skillsDirectoryURL: URL { rootURL.appendingPathComponent("SKILLS", isDirectory: true) }
    public var diagnosticsDirectoryURL: URL { rootURL.appendingPathComponent("diagnostics", isDirectory: true) }
    public var repositoryMapCacheDirectoryURL: URL {
        rootURL.appendingPathComponent("cache/repository-maps", isDirectory: true)
    }
    public var documentationDirectoryURL: URL {
        rootURL.appendingPathComponent("documentation", isDirectory: true)
    }
    public var officialDocumentationDirectoryURL: URL {
        documentationDirectoryURL.appendingPathComponent("official", isDirectory: true)
    }
    public var userDocumentationDirectoryURL: URL {
        documentationDirectoryURL.appendingPathComponent("user", isDirectory: true)
    }

    private var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }

    // MARK: - First Launch

    public var isOnboarded: Bool {
        FileManager.default.fileExists(atPath: rootURL.path)
            && FileManager.default.fileExists(atPath: sessionsDir.path)
            && FileManager.default.fileExists(atPath: skillsDirectoryURL.path)
            && FileManager.default.fileExists(atPath: modelsURL.path)
            && FileManager.default.fileExists(atPath: agentTuningURL.path)
            && FileManager.default.fileExists(atPath: dynamicProfilesURL.path)
            && FileManager.default.fileExists(atPath: sdkDirectoryURL.path)
            && FileManager.default.fileExists(atPath: diagnosticsDirectoryURL.path)
            && FileManager.default.fileExists(atPath: repositoryMapCacheDirectoryURL.path)
            && FileManager.default.fileExists(atPath: officialDocumentationDirectoryURL.path)
            && FileManager.default.fileExists(atPath: userDocumentationDirectoryURL.path)
    }

    /// True until a model catalog exists. The first-launch sheet uses this to
    /// decide whether to ask for a local model; it must be read before
    /// `performOnboarding` because a non-deferred run writes the catalog.
    public var needsModelSetup: Bool {
        !FileManager.default.fileExists(atPath: modelsURL.path)
    }

    /// Creates the `~/.turbocode/` layout and applies additive migrations.
    ///
    /// - Parameter deferModelCatalog: When true, `models.json` is not written.
    ///   First launch passes it so the catalog is created only by the
    ///   onboarding sheet's confirmation; quitting midway leaves the catalog
    ///   absent and the sheet appears again on the next launch. Until then the
    ///   runtime falls back to `RemoteModelConfig.defaults` in memory.
    public func performOnboarding(deferModelCatalog: Bool = false) throws {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: skillsDirectoryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: pluginsDirectoryURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: sdkDirectoryURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: diagnosticsDirectoryURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: repositoryMapCacheDirectoryURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: officialDocumentationDirectoryURL,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: userDocumentationDirectoryURL,
            withIntermediateDirectories: true
        )
        if !deferModelCatalog {
            try migrateRemoteModels()
        }
        try migrateAgentTuning()
        try DynamicProfileStore(fileURL: dynamicProfilesURL).migrate()
        if !FileManager.default.fileExists(atPath: dynamicProfilesURL.path) {
            try DynamicProfileStore(fileURL: dynamicProfilesURL).save([])
        }

        try installBuiltInSkill(name: "turbocode", contents: Self.turboCodeSkill)
        try migrateTurboCodeSkill()
        try installBuiltInSkill(name: "skill-creator", contents: Self.skillCreatorSkill)
    }

    // MARK: - Skills

    /// Loads the complete deterministic Markdown skill catalog from legacy
    /// TurboCode and Codex-compatible `SKILL.md` roots. Profile selection and
    /// Foundation on-demand integrations are resolved by their own boundaries.
    /// Repository skills are discovered from `.agents/skills` at the selected
    /// workspace and its parents, matching Codex's repository scope rules.
    func loadSkills(workspaceRoot: String? = nil) -> [TurboCodeSkillDefinition] {
        let roots = skillRoots(workspaceRoot: workspaceRoot)
        let skillFiles = roots.flatMap(skillFiles(in:)).sorted { $0.path < $1.path }

        var skillsByName: [String: TurboCodeSkillDefinition] = [:]
        for url in skillFiles {
            do {
                let skill = try TurboCodeSkillDefinition(contentsOf: url)
                if skillsByName[skill.name] == nil {
                    skillsByName[skill.name] = skill
                } else {
                    print("[TurboCode] Ignoring duplicate skill '\(skill.name)' at \(url.path)")
                }
            } catch {
                print("[TurboCode] Ignoring invalid skill at \(url.path): \(error.localizedDescription)")
            }
        }
        return skillsByName.values.sorted { $0.name < $1.name }
    }

    private func skillRoots(workspaceRoot: String?) -> [URL] {
        var roots = [skillsDirectoryURL]
        let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".turbocode", isDirectory: true)
        if rootURL.standardizedFileURL == defaultRoot.standardizedFileURL {
            roots.append(
                FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(".agents/skills", isDirectory: true)
            )
        }
        if let workspaceRoot,
           !workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var current = URL(fileURLWithPath: workspaceRoot).standardizedFileURL
            while current.path != current.deletingLastPathComponent().path {
                roots.append(current.appendingPathComponent(".agents/skills", isDirectory: true))
                current.deleteLastPathComponent()
            }
        }
        var seen: Set<String> = []
        return roots.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    private func skillFiles(in root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let allowedPrefix = resolvedRoot.path + "/"
        return enumerator.compactMap { $0 as? URL }
            .filter { url in
                guard url.lastPathComponent == "SKILL.md" else { return false }
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL
                return resolved.path.hasPrefix(allowedPrefix)
            }
    }

    private func installBuiltInSkill(name: String, contents: String) throws {
        let directory = skillsDirectoryURL.appendingPathComponent(name, isDirectory: true)
        let url = directory.appendingPathComponent("SKILL.md")
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func migrateTurboCodeSkill() throws {
        let url = skillsDirectoryURL
            .appendingPathComponent("turbocode", isDirectory: true)
            .appendingPathComponent("SKILL.md")
        var contents = try String(contentsOf: url, encoding: .utf8)
        var changed = false

        if !contents.contains(Self.providerCredentialsSkillMarker) {
            let previousDescription = "description: Explain TurboCode, its model modes, workspace tools, approvals, skills, and interface behavior"
            if contents.contains(previousDescription) {
                contents = contents.replacingOccurrences(
                    of: previousDescription,
                    with: Self.turboCodeSkillDescription
                )
            }
            contents += "\n\n" + Self.providerCredentialsSkillSection + "\n"
            changed = true
        }
        if !contents.contains(Self.contextPolicySkillMarker) {
            contents += "\n\n" + Self.contextPolicySkillSection + "\n"
            changed = true
        }
        if !contents.contains(Self.productScopeSkillMarker) {
            contents += "\n\n" + Self.productScopeSkillSection + "\n"
            changed = true
        }
        if !contents.contains(Self.agentTuningSkillMarker) {
            contents += "\n\n" + Self.agentTuningSkillSection + "\n"
            changed = true
        }
        if !contents.contains(Self.repositoryMapSkillMarker) {
            contents += "\n\n" + Self.repositoryMapSkillSection + "\n"
            changed = true
        }
        if !contents.contains(Self.xcodeProjectSkillMarker) {
            contents += "\n\n" + Self.xcodeProjectSkillSection + "\n"
            changed = true
        }
        if let markerRange = contents.range(of: Self.pccSetupSkillMarker) {
            let sectionEnd = contents.range(
                of: "\n\n<!-- turbocode-managed:",
                range: markerRange.upperBound..<contents.endIndex
            )?.lowerBound ?? contents.endIndex
            let currentSection = contents[markerRange.lowerBound..<sectionEnd]
            if String(currentSection) != Self.pccSetupSkillSection {
                contents.replaceSubrange(
                    markerRange.lowerBound..<sectionEnd,
                    with: Self.pccSetupSkillSection
                )
                changed = true
            }
        } else {
            contents += "\n\n" + Self.pccSetupSkillSection + "\n"
            changed = true
        }
        if changed {
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private static let turboCodeSkillDescription =
        "description: Explain TurboCode, providers, workspace tools, approvals, skills, TypeScript plugins, and interface behavior"

    private static let providerCredentialsSkillMarker =
        "<!-- turbocode-managed:provider-credentials-v1 -->"

    private static let providerCredentialsSkillSection = """
    <!-- turbocode-managed:provider-credentials-v1 -->
    ## Premium providers and API keys

    - The built-in premium option is currently `deepseek-v4-flash`.
    - To configure it, open **TurboCode > Settings > Providers > DeepSeek** and
      enter the API key in **API Key**.
    - TurboCode stores the secret in the macOS Keychain. Never tell the user to
      place an API key in `~/.turbocode/models.json`, source files, or chat.
    - `~/.turbocode/models.json` contains non-secret provider configuration such
      as the model name, endpoint, capabilities, and the Keychain credential
      reference `"credential": "deepseek"`.
    - If DeepSeek is disabled in the model menu, ask the user to verify that the
      key has been entered in Provider Settings.
    - Anthropic works the same way: **TurboCode > Settings > Providers >
      Anthropic** stores the key in the Keychain under `"credential":
      "anthropic"`. Once a key is saved, **Anthropic model** in the same pane
      lists the models the key can use and writes the choice to `models.json`.
    """

    private static let contextPolicySkillMarker =
        "<!-- turbocode-managed:tool-context-policy-v1 -->"

    private static let contextPolicySkillSection = """
    <!-- turbocode-managed:tool-context-policy-v1 -->
    ## Tool context policy

    Preserving the useful context window is a core TurboCode product principle.
    Foundation Apple, Llama, and the orchestrator discard completed
    tool-call exchanges before later generations. Keep this behavior when adding
    profiles or providers: tool results should accomplish the operation without
    permanently consuming the prompt budget.

    DeepSeek thinking is a transport-level exception because its API requires
    complete reasoning and tool-call turns to be sent back in later requests.
    Anthropic is the second exception: its signed thinking blocks are
    invalidated when earlier turns change, so its history stays append-only.
    These exceptions must not weaken completed-tool-call dropping for other
    models.
    """

    private static let productScopeSkillMarker =
        "<!-- turbocode-managed:product-scope-v1 -->"

    private static let productScopeSkillSection = """
    <!-- turbocode-managed:product-scope-v1 -->
    ## Product scope

    TurboCode is a native macOS agentic environment. The active workspace is its
    default working directory, not a limitation on the kind of project or task.
    Tools may access external filesystem paths after TurboCode obtains host-owned
    user approval for the exact operation.

    Let the model choose the available tool and workflow that best fit the task.
    Structured tools add native review and presentation but do not prohibit Bash
    or impose a language, framework, or application category.
    """

    private static let agentTuningSkillMarker =
        "<!-- turbocode-managed:agent-tuning-v1 -->"

    private static let repositoryMapSkillMarker =
        "<!-- turbocode-managed:repository-map-v1 -->"

    private static let xcodeProjectSkillMarker =
        "<!-- turbocode-managed:xcode-project-v1 -->"

    private static let pccSetupSkillMarker =
        "<!-- turbocode-managed:pcc-setup-v1 -->"

    private static let agentTuningSkillSection = """
    <!-- turbocode-managed:agent-tuning-v1 -->
    ## Agent Tuning

    Common response, execution, network, and skill-discovery options are in
    **TurboCode > Settings > Agents**. Advanced configuration is stored in the
    versioned `~/.turbocode/config.json` file and can be reloaded from that pane.

    Never put API keys in `config.json`. Secrets belong in the macOS Keychain.
    If configuration validation fails, explain the reported field or range and
    preserve the user's file instead of suggesting that it be reset blindly.
    """

    private static let repositoryMapSkillSection = """
    <!-- turbocode-managed:repository-map-v1 -->
    ## Swift workspace map

    Capable standalone and delegated models receive `swift_workspace_map` for
    existing Swift, SwiftUI, Xcode, and Swift Package workspaces. Use its compact
    overview, symbol search, and related-declaration queries. Apple on-device does
    not receive this tool; in the experimental
    delegation mode the configured worker maps the project.
    """

    private static let xcodeProjectSkillSection = """
    <!-- turbocode-managed:xcode-project-v1 -->
    ## Xcode project validation

    Capable standalone and delegated models receive `xcode_project` with flat
    `inspect`, `build`, and `test` actions. It discovers schemes, reuses Xcode's
    incremental build state, parses
    `.xcresult`, and
    returns bounded source diagnostics instead of raw compiler logs. Apple
    on-device does not receive this tool and delegates Xcode work in Orchestrator
    mode. Build duration remains bounded by the maximum timeout in Agent Settings.
    """

    private static let pccSetupSkillSection = """
    <!-- turbocode-managed:pcc-setup-v1 -->
    ## Apple PCC status

    Apple PCC is experimental and off by default. The user turns it on in
    **TurboCode > Settings > General > Experimental**, runs `fm serve` in Apple's
    Terminal app (other terminals are refused), keeps it open, and chooses
    Apple PCC in the composer. No API key or `models.json` entry is needed.
    Apple sets a daily limit and may remove access at any time. PCC is not
    available in custom profiles or as a delegated worker. Do not recommend it
    unless the user asks about it.
    """

    private static let turboCodeSkill = """
    ---
    name: turbocode
    \(turboCodeSkillDescription)
    ---
    # TurboCode

    TurboCode is a native macOS coding assistant built with SwiftUI. Always identify
    yourself as TurboCode, never as an Apple product or as the underlying model.

    ## Model modes

    - Standalone gives the selected model direct access to workspace tools.
    - Orchestrator uses the Apple on-device model to coordinate work and delegates
      complex coding tasks to the configured powerful model.
    - Available backends can include Foundation Apple and Llama-server.

    \(providerCredentialsSkillSection)

    \(pccSetupSkillSection)

    \(contextPolicySkillSection)

    \(productScopeSkillSection)

    \(agentTuningSkillSection)

    ## Workspace tools

    - `read_file` reads numbered line ranges and reports an exact continuation when output reaches its configured ceiling.
    - `ripgrep` discovers workspace files or searches their text with optional filters.
    - `file_system` lists and manages files; external paths pause for approval.
    - `git` initializes repositories and provides complete structured local and
      remote Git workflows. Destructive operations are presented for approval
      before execution.
    - `bash` runs bounded commands from the active workspace and may write inside
      it. Access outside the workspace is denied first and can continue only after
      TurboCode presents the exact command for host-owned user approval. Every call
      starts again from the reported working directory; `cd` never changes the
      workspace used by later calls.
    - `swift_package_manager` provides structured SwiftPM initialization, dependency
      editing, resolution, builds, tests, runs, cleanup, and package inspection.
    - `xcode_project` inspects, builds, and tests Xcode containers with compact
      structured diagnostics for capable models.
    - `edit_file` supports atomic changes inside or outside the workspace and presents
      the review widget with additions, deletions, Review, and Undo.
    - Text creation and editing run automatically. File or directory deletion and
      destructive Git operations ask for approval.

    TurboCode never removes project files when a workspace is removed from the
    sidebar. It removes only the workspace reference and associated chat sessions.

    \(repositoryMapSkillSection)

    \(xcodeProjectSkillSection)

    ## Markdown skills (SKILL.md)

    Markdown skills are discovered automatically from the legacy
    `~/.turbocode/SKILLS/**/SKILL.md` location and from Codex-compatible
    `.agents/skills/**/SKILL.md` folders in the workspace and user scope. Their
    names and descriptions stay in the session instructions; their full body is
    loaded on demand with `load_skill`. Users can type `/skills`, `/skill <name>`,
    or `/<skill-name>` in the composer. Foundation on-demand integrations,
    including MCP, are a separate catalog listed with `/mcp`; plugin tools and
    ordinary tools are not skills.

    """

    private static let skillCreatorSkill = """
    ---
    name: skill-creator
    description: Design a reusable TurboCode skill and produce a valid SKILL.md with concise activation metadata
    ---
    # Skill Creator

    Help the user design and install a reusable TurboCode skill. When a workspace
    is selected, create the skill at
    `.agents/skills/<skill-name>/SKILL.md` using `create_skill` when available;
    otherwise use `edit_file` to create the same workspace-relative path. The
    write must go through TurboCode's normal Review/Undo
    transaction; never claim the skill was saved until the tool succeeds. Without
    a workspace, return the complete file and explain that the user must choose a
    workspace before installation.

    A skill uses this format:

    ```markdown
    ---
    name: lowercase-kebab-name
    description: State precisely when the model should load these instructions
    ---
    # Skill Title

    Operational instructions, decision rules, examples, and relevant constraints.
    ```

    Keep the name under 64 characters and use lowercase letters, digits, and hyphens.
    Make the description specific enough for automatic selection and loading. Keep the body
    procedural and focused; avoid repeating general TurboCode behavior. When asked
    to create a skill, validate the name and description, create the directory and
    file when workspace tools are available, then report the exact path. TurboCode
    discovers valid files automatically before the next submitted prompt. The
    skill body should be self-contained; references to supporting workspace files
    must use paths that are clear from the active project. Keep the full file in
    the response only when the user asks for a draft or when the write cannot be
    performed.
    """

    // MARK: - Agent Tuning

    public func loadAgentTuning() throws -> AgentTuningConfig {
        guard FileManager.default.fileExists(atPath: agentTuningURL.path) else {
            return .default
        }
        do {
            let value = try JSONDecoder().decode(
                AgentTuningConfig.self,
                from: Data(contentsOf: agentTuningURL)
            )
            return try value.validated()
        } catch let error as AgentTuningError {
            throw error
        } catch let error as DecodingError {
            throw AgentTuningError.malformed(
                field: Self.decodingField(for: error),
                message: Self.decodingMessage(for: error)
            )
        }
    }

    public func saveAgentTuning(_ value: AgentTuningConfig) throws {
        let validated = try value.validated()
        try encoder.encode(validated).write(to: agentTuningURL, options: .atomic)
    }

    private func migrateAgentTuning() throws {
        if FileManager.default.fileExists(atPath: agentTuningURL.path) {
            let value = try loadAgentTuning()
            let rawData = try Data(contentsOf: agentTuningURL)
            let object = try? JSONSerialization.jsonObject(with: rawData)
                as? [String: Any]
            let hasCurrentSchema = object?["schemaVersion"] as? Int
                == AgentTuningConfig.currentSchemaVersion
            if !hasCurrentSchema {
                // Only a successfully decoded and validated configuration is
                // rewritten. Invalid files remain byte-for-byte recoverable.
                try saveAgentTuning(value)
            }
        } else {
            try saveAgentTuning(.default)
        }
    }

    private static func decodingField(for error: DecodingError) -> String {
        let codingPath: [CodingKey]
        switch error {
        case .keyNotFound(_, let context),
             .typeMismatch(_, let context),
             .valueNotFound(_, let context),
             .dataCorrupted(let context):
            codingPath = context.codingPath
        @unknown default:
            codingPath = []
        }
        let path = codingPath.map { $0.stringValue }.joined(separator: ".")
        return path.isEmpty ? "config.json" : path
    }

    private static func decodingMessage(for error: DecodingError) -> String {
        switch error {
        case .keyNotFound(_, let context),
             .typeMismatch(_, let context),
             .valueNotFound(_, let context),
             .dataCorrupted(let context):
            return context.debugDescription
        @unknown default:
            return "The value could not be decoded."
        }
    }

    // MARK: - Remote Models

    public func loadRemoteModels() throws -> [RemoteModelConfig] {
        guard FileManager.default.fileExists(atPath: modelsURL.path) else { return [] }
        // PCC remains decodable so old configuration files stay readable, but
        // Apple's retired `fm serve` route must not re-enter the app through
        // persisted model metadata.
        return try JSONDecoder().decode([RemoteModelConfig].self, from: Data(contentsOf: modelsURL))
            .filter { !$0.isRetiredPCC }
    }

    /// Persists the complete model catalog after a Settings edit. Callers
    /// replace one entry in their in-memory snapshot first so unrelated model
    /// metadata and locally configured endpoints remain untouched.
    public func saveRemoteModels(_ models: [RemoteModelConfig]) throws {
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let validated = try models.map { model in
            var model = model
            model.reasoningConfiguration = try model.reasoningConfiguration.validated()
            return model
        }
        try encoder.encode(validated).write(to: modelsURL, options: .atomic)
    }

    /// Writes the first model catalog from the onboarding sheet: the built-in
    /// defaults with the `llama` entry replaced by the server the user chose.
    /// An existing catalog is never overwritten, so a second window or a file
    /// created externally while the sheet was open keeps its endpoints.
    @discardableResult
    public func completeModelSetup(localModel: RemoteModelConfig) throws -> [RemoteModelConfig] {
        if !needsModelSetup {
            return try loadRemoteModels()
        }
        var models = RemoteModelConfig.defaults
        if let index = models.firstIndex(where: { $0.id == localModel.id }) {
            models[index] = localModel
        } else {
            models.insert(localModel, at: 0)
        }
        try saveRemoteModels(models)
        try recordOfferedHostedModels()
        return models
    }

    /// Reload immediately before writing so a display-name edit cannot replace
    /// endpoint or capability changes made externally while Profiles was open.
    func updateRemoteModelDisplayName(_ name: String, for id: String) throws -> [RemoteModelConfig] {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw RemoteModelDisplayNameError.empty }
        let loaded = try loadRemoteModels()
        var models = loaded.isEmpty ? RemoteModelConfig.defaults : loaded
        guard let index = models.firstIndex(where: { $0.id == id }) else {
            throw RemoteModelDisplayNameError.unavailable
        }
        models[index].name = normalized
        try saveRemoteModels(models)
        return models
    }

    /// Points a record at another provider model, chosen from the provider's
    /// own catalog. Reloads before writing for the same reason as the
    /// display-name edit. The display name follows the choice so the menu does
    /// not keep naming the previous model; `contextWindowTokens` is left
    /// alone because it bounds what each turn bills, which the user sets.
    func updateRemoteModelName(
        _ modelName: String,
        displayName: String,
        reasoningConfiguration: RemoteReasoningConfiguration? = nil,
        for id: String
    ) throws -> [RemoteModelConfig] {
        let loaded = try loadRemoteModels()
        var models = loaded.isEmpty ? RemoteModelConfig.defaults : loaded
        guard let index = models.firstIndex(where: { $0.id == id }) else {
            throw RemoteModelDisplayNameError.unavailable
        }
        models[index].modelName = modelName
        models[index].name = displayName
        // The reasoning contract belongs to the model, so it follows the
        // choice; the token budgets other modes use are kept as they were.
        if let reasoningConfiguration {
            var reasoning = models[index].reasoningConfiguration
            reasoning.mode = reasoningConfiguration.mode
            reasoning.serverEffortLevels = reasoningConfiguration.serverEffortLevels
            reasoning.thinkingOffMode = reasoningConfiguration.thinkingOffMode
            models[index].reasoningConfiguration = reasoning
        }
        try saveRemoteModels(models)
        return models
    }

    /// Sets the window a hosted record's autocompaction and context gauge
    /// measure against, chosen in Settings so the user never edits the file
    /// for it. Reloads before writing for the same reason as the display-name
    /// edit; only `contextWindowTokens` changes.
    func updateRemoteContextWindow(_ tokens: Int, for id: String) throws -> [RemoteModelConfig] {
        guard tokens > 0 else { throw RemoteModelDisplayNameError.unavailable }
        let loaded = try loadRemoteModels()
        var models = loaded.isEmpty ? RemoteModelConfig.defaults : loaded
        guard let index = models.firstIndex(where: { $0.id == id }) else {
            throw RemoteModelDisplayNameError.unavailable
        }
        models[index].contextWindowTokens = tokens
        try saveRemoteModels(models)
        return models
    }

    private func migrateRemoteModels() throws {
        var models: [RemoteModelConfig]
        if FileManager.default.fileExists(atPath: modelsURL.path) {
            models = try loadRemoteModels()
        } else {
            models = []
        }
        if let index = models.firstIndex(where: {
            $0.id == "deepseek" && $0.modelName == "deepseek-v4-pro"
        }) {
            models[index].name = "DeepSeek V4 Flash"
            models[index].modelName = "deepseek-v4-flash"
        }
        // A hosted default (DeepSeek, Anthropic) is added once: removing it
        // from the file means the user does not want it, so it must not come
        // back at the next launch. The local `llama` entry is still restored,
        // because profiles and the fallback runtime rely on its id.
        let offered = loadOfferedHostedModelIDs()
        for model in RemoteModelConfig.defaults where !models.contains(where: { $0.id == model.id }) {
            guard !model.provider.isHosted || !offered.contains(model.id) else { continue }
            models.append(model)
        }
        try encoder.encode(models).write(to: modelsURL, options: .atomic)
        try recordOfferedHostedModels()
    }

    /// Ids of the hosted defaults already added to `models.json`, kept beside
    /// it so the memory survives hand edits of the catalog itself.
    var offeredModelsURL: URL { rootURL.appendingPathComponent("offered-models.json") }

    /// An unreadable or missing file reads as empty: the defaults are then
    /// offered once more, which is the behavior before this file existed.
    private func loadOfferedHostedModelIDs() -> Set<String> {
        guard let data = try? Data(contentsOf: offeredModelsURL),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(ids)
    }

    /// Marks every current hosted default as offered. Called after the
    /// catalog write, so a failed write leaves them to be offered again.
    private func recordOfferedHostedModels() throws {
        let hosted = RemoteModelConfig.defaults.filter(\.provider.isHosted).map(\.id)
        let ids = loadOfferedHostedModelIDs().union(hosted).sorted()
        try encoder.encode(ids).write(to: offeredModelsURL, options: .atomic)
    }

}

// MARK: - Remote Model Configuration

nonisolated public enum RemoteModelProvider: String, Codable, Hashable, Sendable {
    case openAICompatible
    case deepseek
    /// Anthropic's native Messages API, never its OpenAI-compatible shim:
    /// the shim drops prompt caching and the signed thinking blocks the
    /// Messages API requires back on later requests.
    case anthropic

    /// Hosted, keyed providers billed per token. Their records get premium
    /// decoding defaults: a larger context window, the enhanced repository
    /// map, and no grammar-constrained generation.
    var isHosted: Bool { self != .openAICompatible }
}

nonisolated public enum RemoteModelRole: String, Codable, Hashable, Sendable {
    case local
    // PCC-RETIREMENT: remove after old models.json records no longer need decoding.
    case pcc
    case premium
}

nonisolated public enum RemoteReasoningTransport: String, Codable, Hashable, Sendable {
    case contextOptions
    case deepseekThinking
    /// Signed thinking blocks on Anthropic's Messages API. Like DeepSeek's,
    /// they must be replayed unchanged, so the history stays append-only.
    case anthropicThinking
    case none

    /// Transports whose providers reject a history with completed tool
    /// exchanges removed, so sessions must keep every earlier turn intact.
    var requiresCompleteHistory: Bool {
        self == .deepseekThinking || self == .anthropicThinking
    }
}

/// Declares which side owns reasoning intensity for an OpenAI-compatible
/// endpoint. This is explicit configuration: model names are never inspected
/// to infer a wire contract.
nonisolated public enum RemoteReasoningControlMode: String, Codable, Hashable, Sendable {
    case serverManaged
    case requestTokenBudget
    /// The chat template declares named effort levels (llama-server `/props`
    /// `chat_template_caps.reasoning_effort_levels`); each request sends the
    /// selected level as `chat_template_kwargs.reasoning_effort`.
    case requestEffortLevel
}

/// Where a local server reads per-request reasoning fields. Set from the kind
/// of server detected, never from the model name.
nonisolated public enum RemoteReasoningRequestFormat: String, Codable, Hashable, Sendable {
    /// llama-server: `chat_template_kwargs.reasoning_effort` and
    /// `thinking_budget_tokens`. Also what an unset value means.
    case templateArguments
    /// Fermion: `reasoning_effort` and `thinking_budget` at the root of the
    /// body. It ignores the llama-server names without an error, so sending
    /// those would leave the composer's choice with no effect.
    case fermion
}

/// How a request turns thinking off when the composer's Off is chosen. Only
/// Anthropic records set it, from the capabilities `/v1/models` reports;
/// other records leave it nil and keep their existing Off behavior.
nonisolated public enum RemoteThinkingOffMode: String, Codable, Hashable, Sendable {
    /// `thinking: {type: "disabled"}`.
    case disabled
    /// `thinking: {type: "between_tools"}`: no thinking except between tool calls.
    case betweenTools = "between_tools"
    /// The model cannot turn thinking off; the composer hides Off.
    case unavailable
}

/// Per-model request budgets used only when request-level control is enabled.
/// A nil maximum is encoded on the wire as the endpoint's unlimited sentinel.
nonisolated public struct RemoteReasoningConfiguration: Codable, Hashable, Sendable {
    public var mode: RemoteReasoningControlMode
    public var lowTokenBudget: Int
    public var mediumTokenBudget: Int
    public var highTokenBudget: Int
    public var maximumTokenBudget: Int?
    /// Levels detected from the server when `mode == .requestEffortLevel`,
    /// in the server's spelling. Persisted so a turn never waits on `/props`;
    /// Settings refreshes them when the user re-selects the mode.
    public var serverEffortLevels: [String]?
    /// The server level chosen in the composer, in the server's spelling.
    /// Runtime only: `ModelRuntimeStore` sets it on the copy handed to a
    /// session, and it is never encoded, because `models.json` holds the
    /// endpoint's contract, not the user's current choice.
    var selectedServerLevel: String? = nil
    /// Set only for providers whose Off needs a specific request shape.
    public var thinkingOffMode: RemoteThinkingOffMode?
    /// Nil keeps the llama-server field names existing records were written for.
    public var requestFormat: RemoteReasoningRequestFormat?

    public init(
        mode: RemoteReasoningControlMode = .serverManaged,
        lowTokenBudget: Int = 512,
        mediumTokenBudget: Int = 2_048,
        highTokenBudget: Int = 8_192,
        maximumTokenBudget: Int? = nil,
        serverEffortLevels: [String]? = nil,
        thinkingOffMode: RemoteThinkingOffMode? = nil,
        requestFormat: RemoteReasoningRequestFormat? = nil
    ) {
        self.mode = mode
        self.lowTokenBudget = lowTokenBudget
        self.mediumTokenBudget = mediumTokenBudget
        self.highTokenBudget = highTokenBudget
        self.maximumTokenBudget = maximumTokenBudget
        self.serverEffortLevels = serverEffortLevels
        self.thinkingOffMode = thinkingOffMode
        self.requestFormat = requestFormat
    }

    /// Whether the composer may offer Off for this model.
    var offersThinkingOff: Bool { thinkingOffMode != .unavailable }

    public static let serverManaged = RemoteReasoningConfiguration()
    public static let requestTokenBudget = RemoteReasoningConfiguration(
        mode: .requestTokenBudget
    )

    private enum CodingKeys: String, CodingKey {
        case mode, lowTokenBudget, mediumTokenBudget, highTokenBudget
        case maximumTokenBudget, serverEffortLevels, thinkingOffMode, requestFormat
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decodeIfPresent(RemoteReasoningControlMode.self, forKey: .mode)
            ?? .serverManaged
        lowTokenBudget = try values.decodeIfPresent(Int.self, forKey: .lowTokenBudget) ?? 512
        mediumTokenBudget = try values.decodeIfPresent(Int.self, forKey: .mediumTokenBudget)
            ?? 2_048
        highTokenBudget = try values.decodeIfPresent(Int.self, forKey: .highTokenBudget)
            ?? 8_192
        maximumTokenBudget = try values.decodeIfPresent(Int.self, forKey: .maximumTokenBudget)
        serverEffortLevels = try values.decodeIfPresent([String].self, forKey: .serverEffortLevels)
        thinkingOffMode = try values.decodeIfPresent(RemoteThinkingOffMode.self, forKey: .thinkingOffMode)
        requestFormat = try values.decodeIfPresent(RemoteReasoningRequestFormat.self, forKey: .requestFormat)
    }

    /// The server's own levels when this mode uses them, in its order.
    var declaredServerLevels: [String] {
        guard mode == .requestEffortLevel else { return [] }
        return serverEffortLevels ?? []
    }

    /// The level that turns thinking off, when the template declares one.
    static let serverLevelOff = "none"

    /// The product level closest to a server level, used for the shared
    /// preference and for other models when this server's level is chosen.
    /// Names the product shares map directly; a level above every shared one
    /// (`max`) is X-High, any other unshared level (`minimal`) is Low.
    func productEffort(forServerLevel level: String) -> ReasoningEffort? {
        guard level != Self.serverLevelOff,
              let position = declaredServerLevels.firstIndex(of: level) else { return nil }
        if let exact = ReasoningEffort.allCases.first(where: { $0.serverLevelName == level }) {
            return exact
        }
        let sharedPositions = declaredServerLevels.indices.filter { index in
            ReasoningEffort.allCases.contains { $0.serverLevelName == declaredServerLevels[index] }
        }
        if let lastShared = sharedPositions.last, position > lastShared { return .xhigh }
        return .low
    }

    /// Product levels the server can honour, in product order. Server levels
    /// without a product counterpart (`minimal`, `max`) are not offered here;
    /// the composer lists `declaredServerLevels` and sends them verbatim.
    var supportedEfforts: [ReasoningEffort] {
        guard mode == .requestEffortLevel, let serverEffortLevels else { return [] }
        return ReasoningEffort.allCases.filter {
            serverEffortLevels.contains($0.serverLevelName)
        }
    }

    /// Maps a stored preference onto a level this server accepts. The
    /// preference is shared with other models, so it may name a level this
    /// template rejects (here `high`); the nearest lower level wins, then the
    /// nearest higher one. Other modes return the preference unchanged.
    func resolvedEffort(_ effort: ReasoningEffort) -> ReasoningEffort {
        let supported = supportedEfforts
        guard mode == .requestEffortLevel, !supported.isEmpty,
              !supported.contains(effort) else { return effort }
        let order = ReasoningEffort.allCases
        let index = order.firstIndex(of: effort) ?? 0
        return supported.last { order.firstIndex(of: $0)! < index }
            ?? supported.first!
    }

    func validated() throws -> Self {
        if mode == .requestEffortLevel, supportedEfforts.isEmpty {
            throw RemoteReasoningConfigurationError.noEffortLevels
        }
        let namedBudgets = [
            ("lowTokenBudget", lowTokenBudget),
            ("mediumTokenBudget", mediumTokenBudget),
            ("highTokenBudget", highTokenBudget),
        ]
        for (name, value) in namedBudgets where !(1...1_048_576).contains(value) {
            throw RemoteReasoningConfigurationError.invalidBudget(name)
        }
        if let maximumTokenBudget,
           !(1...1_048_576).contains(maximumTokenBudget) {
            throw RemoteReasoningConfigurationError.invalidBudget("maximumTokenBudget")
        }
        return self
    }
}

nonisolated private enum RemoteReasoningConfigurationError: LocalizedError {
    case invalidBudget(String)
    case noEffortLevels

    var errorDescription: String? {
        switch self {
        case .invalidBudget(let field):
            "\(field) must be between 1 and 1,048,576 tokens."
        case .noEffortLevels:
            "The server does not report reasoning effort levels."
        }
    }
}

nonisolated public enum RemoteRepositoryMapCapability: String, Codable, Hashable, Sendable {
    case none
    case compact
    case enhanced
}

nonisolated extension RemoteRepositoryMapCapability {
    var detail: RepositoryMapDetail? {
        switch self {
        case .none: nil
        case .compact: .compact
        case .enhanced: .enhanced
        }
    }
}

nonisolated enum RemoteModelDisplayNameError: LocalizedError {
    case empty
    case unavailable

    var errorDescription: String? {
        switch self {
        case .empty: "Enter a display name."
        case .unavailable: "This model is no longer configured."
        }
    }
}

nonisolated public struct RemoteModelConfig: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public var name: String
    public var url: String
    public var modelName: String
    public var temperature: Double
    public var provider: RemoteModelProvider
    public var role: RemoteModelRole
    public var reasoningTransport: RemoteReasoningTransport
    public var reasoningConfiguration: RemoteReasoningConfiguration
    public var supportsReasoning: Bool
    public var supportsGuidedGeneration: Bool
    /// Explicit image-input override. `nil` asks llama-server's `/props`, which
    /// reflects the model actually loaded; set a value for servers without it.
    public var supportsVision: Bool?
    public var contextWindowTokens: Int
    public var repositoryMap: RemoteRepositoryMapCapability
    public var credential: String?
    public var enabled: Bool

    /// Identifies PCC records. Those stored in `models.json` by old versions
    /// are always ignored; only the experimental setting below adds the model.
    // PCC-RETIREMENT: remove this property together with `RemoteModelRole.pcc`.
    public var isRetiredPCC: Bool {
        role == .pcc || id == "apple-pcc"
    }

    static let experimentalPCCKey = "experimentalPCCEnabled"

    /// Experimental PCC through a `fm serve` the user keeps running in Apple's
    /// Terminal. It is added in memory only, so `models.json` never holds it
    /// and turning the setting off leaves nothing behind.
    static func addingExperimentalPCC(
        to models: [RemoteModelConfig],
        preferences: UserDefaults
    ) -> [RemoteModelConfig] {
        let configured = models.filter { !$0.isRetiredPCC }
        guard preferences.bool(forKey: experimentalPCCKey) else { return configured }
        return configured + [RemoteModelConfig(
            id: "apple-pcc",
            name: "Apple PCC",
            url: "http://127.0.0.1:1976/v1",
            modelName: "pcc",
            temperature: 0.6,
            role: .pcc,
            reasoningTransport: .none,
            supportsReasoning: false
        )]
    }

    public init(
        id: String,
        name: String,
        url: String,
        modelName: String,
        temperature: Double,
        provider: RemoteModelProvider = .openAICompatible,
        role: RemoteModelRole = .local,
        reasoningTransport: RemoteReasoningTransport = .contextOptions,
        reasoningConfiguration: RemoteReasoningConfiguration = .serverManaged,
        supportsReasoning: Bool = true,
        supportsGuidedGeneration: Bool = true,
        supportsVision: Bool? = nil,
        contextWindowTokens: Int = 32_768,
        repositoryMap: RemoteRepositoryMapCapability = .compact,
        credential: String? = nil,
        enabled: Bool = true
    ) {
        self.id = id; self.name = name; self.url = url
        self.modelName = modelName; self.temperature = temperature
        self.provider = provider; self.role = role
        self.reasoningTransport = reasoningTransport
        self.reasoningConfiguration = reasoningConfiguration
        self.supportsReasoning = supportsReasoning
        self.supportsGuidedGeneration = supportsGuidedGeneration
        self.supportsVision = supportsVision
        self.contextWindowTokens = contextWindowTokens
        self.repositoryMap = repositoryMap
        self.credential = credential; self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, url, modelName, temperature, provider, role
        case reasoningTransport, reasoningConfiguration
        case supportsReasoning, supportsGuidedGeneration, supportsVision
        case contextWindowTokens, repositoryMap
        case credential, enabled
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        url = try values.decode(String.self, forKey: .url)
        modelName = try values.decode(String.self, forKey: .modelName)
        temperature = try values.decodeIfPresent(Double.self, forKey: .temperature) ?? 0.6
        provider = try values.decodeIfPresent(RemoteModelProvider.self, forKey: .provider)
            ?? (id == "deepseek" ? .deepseek : .openAICompatible)
        role = try values.decodeIfPresent(RemoteModelRole.self, forKey: .role)
            ?? (id == "apple-pcc" ? .pcc : (provider.isHosted ? .premium : .local))
        let storedTransport = try values.decodeIfPresent(RemoteReasoningTransport.self, forKey: .reasoningTransport)
        // Anthropic has one transport. The field is not a choice there: it
        // also selects the append-only history policy, and a stored
        // `contextOptions` (an older or hand-written entry) let completed tool
        // calls be dropped, which invalidates signed thinking on the next turn.
        reasoningTransport = provider == .anthropic
            ? .anthropicThinking
            : storedTransport ?? Self.defaultReasoningTransport(for: provider, role: role)
        reasoningConfiguration = try values.decodeIfPresent(
            RemoteReasoningConfiguration.self,
            forKey: .reasoningConfiguration
        ) ?? .serverManaged
        supportsReasoning = try values.decodeIfPresent(Bool.self, forKey: .supportsReasoning)
            ?? (role != .pcc)
        supportsGuidedGeneration = try values.decodeIfPresent(Bool.self, forKey: .supportsGuidedGeneration)
            ?? !provider.isHosted
        supportsVision = try values.decodeIfPresent(Bool.self, forKey: .supportsVision)
        contextWindowTokens = try values.decodeIfPresent(Int.self, forKey: .contextWindowTokens)
            ?? Self.defaultContextWindowTokens(for: provider)
        repositoryMap = try values.decodeIfPresent(
            RemoteRepositoryMapCapability.self,
            forKey: .repositoryMap
        ) ?? (provider.isHosted ? .enhanced : .compact)
        credential = try values.decodeIfPresent(String.self, forKey: .credential)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    static func defaultReasoningTransport(
        for provider: RemoteModelProvider,
        role: RemoteModelRole
    ) -> RemoteReasoningTransport {
        switch provider {
        case .deepseek: .deepseekThinking
        case .anthropic: .anthropicThinking
        case .openAICompatible: role == .pcc ? .none : .contextOptions
        }
    }

    /// Window assumed when a record omits `contextWindowTokens`. Anthropic
    /// models accept more, but autocompaction runs at a percentage of this
    /// value, so a smaller default keeps every turn's billed input bounded;
    /// `models.json` raises it per model.
    static func defaultContextWindowTokens(for provider: RemoteModelProvider) -> Int {
        switch provider {
        case .openAICompatible: 32_768
        case .deepseek: 128_000
        case .anthropic: 200_000
        }
    }

    public static let defaults: [RemoteModelConfig] = [
        RemoteModelConfig(
            id: "llama",
            name: "Llama-server",
            url: "http://127.0.0.1:8080/v1",
            modelName: "local-model",
            temperature: 0.6
        ),
        RemoteModelConfig(
            id: "deepseek",
            name: "DeepSeek V4 Flash",
            url: "https://api.deepseek.com",
            modelName: "deepseek-v4-flash",
            temperature: 0.6,
            provider: .deepseek,
            role: .premium,
            reasoningTransport: .deepseekThinking,
            supportsGuidedGeneration: false,
            contextWindowTokens: 128_000,
            repositoryMap: .enhanced,
            credential: "deepseek"
        ),
        // The model can be changed from Settings > Providers, which lists the
        // account's catalog; the window stays below what the model accepts
        // for the reason given at `defaultContextWindowTokens`.
        RemoteModelConfig(
            id: "anthropic",
            name: "Claude Haiku 5.5",
            url: "https://api.anthropic.com",
            modelName: "claude-haiku-5-5",
            temperature: 0.6,
            provider: .anthropic,
            role: .premium,
            reasoningTransport: .anthropicThinking,
            supportsGuidedGeneration: false,
            contextWindowTokens: defaultContextWindowTokens(for: .anthropic),
            repositoryMap: .enhanced,
            // Same account as `SettingsStore.anthropicCredentialAccount`; this
            // file also builds into targets without the settings store.
            credential: "anthropic"
        )
    ]

    public static var fallbackLlama: RemoteModelConfig {
        defaults.first(where: { $0.id == "llama" })!
    }
}
