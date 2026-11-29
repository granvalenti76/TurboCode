import Foundation

nonisolated enum ModelToolTier: String, Sendable, Hashable {
    case none
    case onDevice
    case standard
    case enhanced
}

nonisolated enum ModelRuntimeProfile: String, Sendable, Hashable {
    case microtask
    case standalone
    case orchestrator
    case delegate
}

nonisolated enum ToolCapabilityID: String, CaseIterable, Codable, Sendable, Hashable, Identifiable {
    case turboCodeGuide = "turbocode_guide"
    case listWorkspace = "list_workspace"
    case swiftWorkspaceMap = "swift_workspace_map"
    case readFile = "read_file"
    case searchWorkspace = "grep"
    case fileSystem = "file_system"
    case git
    case bash
    case swiftPackageManager = "swift_package_manager"
    case xcodeProject = "xcode_project"
    case editFile = "edit_file"
    case writeOnDevice = "write_ondevice"
    case removeFile = "remove_file"
    case safariMCP = "safari_mcp"
    case xcodeMCP = "xcode_mcp"
    /// Gateway to the connectors the user turned on for one session. It is
    /// registered from the session, never from profile membership. With
    /// `webSearch` it is one of the two non-VM capabilities a Cowork session
    /// can receive.
    case connector
    /// Brave web search. Like the connector gateway it is registered from the
    /// session switch, never from profile membership, and it may also join a
    /// Cowork session: it runs on the Mac, so the key never enters the VM.
    case webSearch = "web_search"
    case loadSkill = "load_skill"
    /// Progress widget for multi-step work. It only produces a receipt, so
    /// it is the one non-VM tool that every Studio session holds by default.
    case taskList = "task_list"
    case createSkill = "create_skill"
    case delegateTask = "delegate_task"
    case callPowerfulModel = "call_powerful_model"
    /// Cowork VM tools. They act only inside the managed Linux VM and are
    /// registered exclusively by `ModelToolCatalog.coworkPlan`; no Coding
    /// profile, default or custom, can ever receive them.
    case vmExec = "vm_exec"
    case vmFile = "vm_file"
    case vmExport = "vm_export"
    case vmViewImage = "vm_view_image"

    var id: String { rawValue }

    /// Whether the capability belongs to the Cowork VM rather than the Mac.
    var isCoworkVMTool: Bool {
        self == .vmExec || self == .vmFile || self == .vmExport || self == .vmViewImage
    }

    /// Most capability identifiers equal their model-facing function name.
    /// Search keeps its historical persisted ID while exposing the replacement
    /// name, so saved profiles survive without showing a stale `grep` label.
    var runtimeName: String {
        self == .searchWorkspace ? "ripgrep" : rawValue
    }
}

nonisolated enum ToolCapabilityCategory: String, CaseIterable, Sendable, Hashable {
    case product = "Product"
    case discovery = "Exploration"
    case code = "Code"
    case execution = "Execution"
    case orchestration = "Orchestration"
}

nonisolated struct ToolCapabilityDescriptor: Identifiable, Sendable, Hashable {
    let id: ToolCapabilityID
    let name: String
    let summary: String
    let category: ToolCapabilityCategory
    let systemImage: String
    let hasNativePresentation: Bool
}

nonisolated enum ToolAvailabilityRequirement: Sendable, Hashable {
    case always
    case workspace
    case skills
    case safariMCP
    case delegateModel
    case repositoryMap
    case capableWorkspace
    case xcodeMCP
    /// Registered only while the session has at least one connector enabled.
    case connectors
    /// Registered only while the session turned Web Search on with a saved key.
    case webSearch
    /// Registered only in Cowork sessions, never from profile membership.
    case coworkVM
}

nonisolated struct ToolAccessContext: Sendable, Hashable {
    let hasWorkspace: Bool
    let hasSkills: Bool
    let safariMCPEnabled: Bool
    let xcodeMCPEnabled: Bool
    /// Whether the user enabled at least one connector for the session.
    let hasSessionConnectors: Bool
    /// Whether the session turned Web Search on and a Brave key is saved.
    let webSearchEnabled: Bool
    let hasDelegateModel: Bool
    let repositoryMapDetail: RepositoryMapDetail?

    init(
        hasWorkspace: Bool,
        hasSkills: Bool,
        safariMCPEnabled: Bool = false,
        xcodeMCPEnabled: Bool = false,
        hasSessionConnectors: Bool = false,
        webSearchEnabled: Bool = false,
        hasDelegateModel: Bool,
        repositoryMapDetail: RepositoryMapDetail?
    ) {
        self.hasWorkspace = hasWorkspace
        self.hasSkills = hasSkills
        self.safariMCPEnabled = safariMCPEnabled
        self.xcodeMCPEnabled = xcodeMCPEnabled
        self.hasSessionConnectors = hasSessionConnectors
        self.webSearchEnabled = webSearchEnabled
        self.hasDelegateModel = hasDelegateModel
        self.repositoryMapDetail = repositoryMapDetail
    }
}

nonisolated struct ModelToolAssignment: Identifiable, Sendable, Hashable {
    let id: ToolCapabilityID
    let isRegistered: Bool
    let unavailableReason: String?
}

nonisolated struct ModelToolPlan: Sendable, Hashable {
    let profile: ModelRuntimeProfile
    let tier: ModelToolTier
    let assignments: [ModelToolAssignment]

    var registeredIDs: Set<ToolCapabilityID> {
        Set(assignments.filter(\.isRegistered).map(\.id))
    }

    func contains(_ id: ToolCapabilityID) -> Bool {
        registeredIDs.contains(id)
    }

    func assignment(for id: ToolCapabilityID) -> ModelToolAssignment? {
        assignments.first(where: { $0.id == id })
    }
}

/// Single source of truth for tool identity, presentation metadata, profile
/// membership, and runtime requirements. Session construction and the Tools UI
/// both consume this resolver.
nonisolated enum ModelToolCatalog {
    static let descriptors: [ToolCapabilityDescriptor] = [
        .init(
            id: .turboCodeGuide,
            name: "TurboCode Guide",
            summary: "Ground product answers in the official documentation.",
            category: .product,
            systemImage: "book.closed",
            hasNativePresentation: true
        ),
        .init(
            id: .listWorkspace,
            name: "Browse Directory",
            summary: "Show a structured listing for one workspace directory.",
            category: .discovery,
            systemImage: "folder",
            hasNativePresentation: true
        ),
        .init(
            id: .swiftWorkspaceMap,
            name: "Swift Workspace Map",
            summary: "Navigate Swift declarations and relationships without reading whole files.",
            category: .discovery,
            systemImage: "map",
            hasNativePresentation: false
        ),
        .init(
            id: .readFile,
            name: "Read File",
            summary: "Read focused, numbered source ranges with a revision token.",
            category: .code,
            systemImage: "doc.text.magnifyingglass",
            hasNativePresentation: false
        ),
        .init(
            id: .searchWorkspace,
            name: "Ripgrep",
            summary: "Find workspace files or search their contents with ripgrep.",
            category: .discovery,
            systemImage: "text.magnifyingglass",
            hasNativePresentation: false
        ),
        .init(
            id: .fileSystem,
            name: "File Operations",
            summary: "Inspect metadata and perform bounded filesystem operations.",
            category: .code,
            systemImage: "folder.badge.questionmark",
            hasNativePresentation: false
        ),
        .init(
            id: .git,
            name: "Git",
            summary: "Inspect and manage the workspace repository.",
            category: .execution,
            systemImage: "arrow.triangle.branch",
            hasNativePresentation: true
        ),
        .init(
            id: .bash,
            name: "Run Command",
            summary: "Run bounded non-Xcode commands and read-only inspections.",
            category: .execution,
            systemImage: "terminal",
            hasNativePresentation: false
        ),
        .init(
            id: .swiftPackageManager,
            name: "Swift Package Manager",
            summary: "Create, configure, resolve, build, test, and inspect Swift packages.",
            category: .execution,
            systemImage: "shippingbox",
            hasNativePresentation: false
        ),
        .init(
            id: .xcodeProject,
            name: "Xcode Project",
            summary: "Inspect, build, and test Xcode projects with compact diagnostics.",
            category: .execution,
            systemImage: "hammer",
            hasNativePresentation: false
        ),
        .init(
            id: .editFile,
            name: "Edit File",
            summary: "Apply revision-bound source changes with Review and Undo.",
            category: .code,
            systemImage: "pencil.and.outline",
            hasNativePresentation: true
        ),
        .init(
            id: .writeOnDevice,
            name: "Write Workspace Root",
            summary: "Create or replace one root-level text file with a minimal on-device schema.",
            category: .code,
            systemImage: "doc.badge.plus",
            hasNativePresentation: true
        ),
        .init(
            id: .removeFile,
            name: "Remove File",
            summary: "Remove one workspace file after explicit user confirmation.",
            category: .code,
            systemImage: "trash",
            hasNativePresentation: true
        ),
        .init(
            id: .safariMCP,
            name: "Safari MCP",
            summary: "Control Safari through an explicitly enabled safaridriver MCP skill.",
            category: .execution,
            systemImage: "safari",
            hasNativePresentation: false
        ),
        .init(
            id: .xcodeMCP,
            name: "Xcode MCP",
            summary: "Discover and call the tools published by Xcode's MCP service.",
            category: .execution,
            systemImage: "hammer.circle",
            hasNativePresentation: false
        ),
        .init(
            id: .connector,
            name: "Connectors",
            summary: "Work with another app through a connector enabled for the session.",
            category: .execution,
            systemImage: "powerplug",
            hasNativePresentation: false
        ),
        .init(
            id: .webSearch,
            name: "Web Search",
            summary: "Search the web with Brave when Web Search is on for the session.",
            category: .discovery,
            systemImage: "globe",
            hasNativePresentation: false
        ),
        .init(
            id: .taskList,
            name: "Task List",
            summary: "Show the steps of a multi-step task and mark each one as it finishes.",
            category: .orchestration,
            systemImage: "checklist",
            hasNativePresentation: true
        ),
        .init(
            id: .loadSkill,
            name: "Load Skill",
            summary: "Load a matching workspace skill on demand.",
            category: .orchestration,
            systemImage: "puzzlepiece.extension",
            hasNativePresentation: false
        ),
        .init(
            id: .createSkill,
            name: "Create Skill",
            summary: "Create a reusable Codex-compatible skill in the active workspace.",
            category: .orchestration,
            systemImage: "puzzlepiece.extension.fill",
            hasNativePresentation: true
        ),
        .init(
            id: .delegateTask,
            name: "Delegate Task",
            summary: "Send a goal to a tool-using or text-only configured worker.",
            category: .orchestration,
            systemImage: "arrow.triangle.branch",
            hasNativePresentation: false
        ),
        .init(
            id: .callPowerfulModel,
            name: "Legacy Delegation",
            summary: "Send a free-text task through the compatibility coordinator path.",
            category: .orchestration,
            systemImage: "point.3.connected.trianglepath.dotted",
            hasNativePresentation: false
        )
    ]

    /// Kept out of `descriptors` so Coding profile editors and the Tools list,
    /// which enumerate host capabilities, never offer VM tools.
    static let coworkDescriptors: [ToolCapabilityDescriptor] = [
        .init(
            id: .vmExec,
            name: "VM Command",
            summary: "Run a shell command inside the isolated Studio VM.",
            category: .execution,
            systemImage: "terminal",
            hasNativePresentation: false
        ),
        .init(
            id: .vmFile,
            name: "VM Files",
            summary: "Read, write, and list files inside the isolated Studio VM.",
            category: .execution,
            systemImage: "doc.on.doc",
            hasNativePresentation: false
        ),
        .init(
            id: .vmExport,
            name: "VM Deliverables",
            summary: "Report the finished files in /out that the user can review and export.",
            category: .execution,
            systemImage: "shippingbox",
            hasNativePresentation: false
        ),
        .init(
            id: .vmViewImage,
            name: "VM Image Viewer",
            summary: "Show the model an image file from the isolated Studio VM.",
            category: .execution,
            systemImage: "photo",
            hasNativePresentation: false
        )
    ]

    static var allDescriptors: [ToolCapabilityDescriptor] { descriptors + coworkDescriptors }

    static func descriptor(for id: ToolCapabilityID) -> ToolCapabilityDescriptor {
        allDescriptors.first(where: { $0.id == id })!
    }

    /// The default Studio surface, in registration order. The connector is
    /// absent on purpose: it is enabled per session, not per profile.
    private static let coworkMemberships: [(ToolCapabilityID, ToolAvailabilityRequirement)] = [
        (.turboCodeGuide, .always),
        (.loadSkill, .skills),
        // Draws progress on the Mac and touches neither the Mac nor the VM.
        // Required, not optional: the user wants it in every Studio session.
        (.taskList, .always),
        (.vmExec, .coworkVM),
        (.vmFile, .coworkVM),
        (.vmExport, .coworkVM),
        // Registered for every model because vision is only known from an
        // asynchronous probe; the tool itself refuses when the model
        // cannot see.
        (.vmViewImage, .coworkVM)
    ]

    /// Every Studio tool, in display order. Anything outside this list never
    /// reaches a Studio session.
    static let studioSelectableToolOrder: [ToolCapabilityID] = coworkMemberships.map(\.0)

    static var studioSelectableToolIDs: Set<ToolCapabilityID> {
        Set(studioSelectableToolOrder)
    }

    /// Studio tools a profile override can turn off. The core VM tools are
    /// not here: the Studio prompt names them and its workflow (work in the
    /// VM, export from /out) depends on them, so they are locked on.
    ///
    /// Adding a tool here makes it removable in Profiles; the Studio prompt
    /// must then mention it only when it is registered. The guide qualifies:
    /// `coworkSection` already adds its line only when the tool is present.
    static let studioOptionalToolIDs: Set<ToolCapabilityID> = [.turboCodeGuide]

    static var studioRequiredToolIDs: Set<ToolCapabilityID> {
        studioSelectableToolIDs.subtracting(studioOptionalToolIDs)
    }

    /// The tool surface of a Cowork session. The domain decides which tools
    /// exist; a profile override may only drop optional ones. Every capability
    /// that can read or change the Mac is absent by construction.
    ///
    /// The additions are the connector gateway, only for a session whose user
    /// enabled a connector (it reaches a named app through that app's own MCP
    /// operations, not the Mac's shell or files), and `web_search`, only for a
    /// session whose user turned it on (it sends a query to Brave and returns
    /// text; it reads nothing on the Mac and passes no key to the VM).
    ///
    /// `selectedIDs` is a profile override's Studio selection. It can only
    /// remove optional tools, never a required one and never add one: the
    /// membership list stays the single source of what a Studio session may hold.
    static func coworkPlan(
        tier: ModelToolTier,
        context: ToolAccessContext,
        selectedIDs: Set<ToolCapabilityID>? = nil
    ) -> ModelToolPlan {
        var memberships = coworkMemberships
        if let selectedIDs {
            memberships.removeAll {
                studioOptionalToolIDs.contains($0.0) && !selectedIDs.contains($0.0)
            }
        }
        if context.hasSessionConnectors {
            memberships.append((.connector, .connectors))
        }
        // Runs on the Mac, not in the VM: only the query leaves, the key stays
        // in the Keychain. A profile's Studio selection cannot add or drop it.
        if context.webSearchEnabled {
            memberships.append((.webSearch, .webSearch))
        }
        let assignments = memberships.map { id, requirement in
            assignment(id: id, requirement: requirement, tier: tier, context: context)
        }
        return ModelToolPlan(profile: .standalone, tier: tier, assignments: assignments)
    }

    /// The worker catalog is intentionally separate from coordinator tools.
    /// Keeping this set centralized prevents persisted worker overrides from
    /// accidentally granting recursive delegation capabilities.
    static var delegateToolIDs: Set<ToolCapabilityID> {
        Set(membership(for: .delegate).map(\.0))
    }

    static func plan(
        profile: ModelRuntimeProfile,
        tier: ModelToolTier,
        context: ToolAccessContext,
        selectedIDs: Set<ToolCapabilityID>? = nil
    ) -> ModelToolPlan {
        let profileMembership = membership(for: profile)
        var memberships = selectedIDs.map { ids in
            // VM tools are filtered even from explicit selections: callers
            // commonly pass `Set(ToolCapabilityID.allCases)` as "everything".
            return ToolCapabilityID.allCases
                .filter { ids.contains($0) && !$0.isCoworkVMTool }
                .map { ($0, requirement(for: $0)) }
        } ?? profileMembership
        // Built-in profiles always retain the product skill authoring surface.
        // A custom profile passes selectedIDs explicitly, so its list remains
        // an actual capability boundary: omitting create_skill must remove it.
        if selectedIDs == nil,
           context.hasWorkspace,
           !memberships.contains(where: { $0.0 == .createSkill }) {
            memberships.append((.createSkill, .workspace))
        }
        // Safari is a global experimental opt-in rather than a default model
        // capability. Explicit overrides still own their selection. Never pass it to delegated workers, which must remain
        // bounded to workspace-scoped operations.
        if selectedIDs == nil,
           context.safariMCPEnabled,
           profile != .delegate,
           !memberships.contains(where: { $0.0 == .safariMCP }) {
            memberships.append((.safariMCP, .safariMCP))
        }
        if selectedIDs == nil,
           context.xcodeMCPEnabled,
           profile != .delegate,
           !memberships.contains(where: { $0.0 == .xcodeMCP }) {
            memberships.append((.xcodeMCP, .xcodeMCP))
        }
        // Connectors are a per-session choice, so unlike the global opt-ins
        // above they also join a custom profile's explicit selection: the
        // session switch would otherwise do nothing there. Delegated workers
        // stay bounded to workspace-scoped operations.
        if context.hasSessionConnectors,
           profile != .delegate,
           !memberships.contains(where: { $0.0 == .connector }) {
            memberships.append((.connector, .connectors))
        }
        // Same per-session rule as connectors, including custom profiles.
        if context.webSearchEnabled,
           profile != .delegate,
           !memberships.contains(where: { $0.0 == .webSearch }) {
            memberships.append((.webSearch, .webSearch))
        }
        // task_list is part of the product, not a profile choice: the
        // mandatory "Task list" prompt rule depends on it, so it joins every
        // conversational session, custom profiles and dynamic routing
        // included. This is the one exception to "explicit selections are
        // authoritative". Delegated workers report to the coordinator, not
        // to the user, so they never get it.
        if profile != .delegate,
           !memberships.contains(where: { $0.0 == .taskList }) {
            memberships.append((.taskList, .always))
        }
        let assignments = memberships.compactMap { id, requirement -> ModelToolAssignment? in
            if profile == .delegate, id == .connector { return nil }
            if profile == .delegate, id == .webSearch { return nil }
            if profile == .delegate, id == .safariMCP { return nil }
            if profile == .delegate, id == .xcodeMCP { return nil }
            if requirement == .repositoryMap,
               (tier == .onDevice || context.repositoryMapDetail == nil) {
                return nil
            }
            if requirement == .capableWorkspace, tier == .onDevice {
                return nil
            }
            return assignment(id: id, requirement: requirement, tier: tier, context: context)
        }
        return ModelToolPlan(profile: profile, tier: tier, assignments: assignments)
    }

    private static func requirement(for id: ToolCapabilityID) -> ToolAvailabilityRequirement {
        switch id {
        case .turboCodeGuide, .taskList: .always
        case .listWorkspace, .readFile, .searchWorkspace, .fileSystem, .git,
             .bash, .swiftPackageManager, .editFile, .writeOnDevice, .removeFile,
             .createSkill: .workspace
        case .swiftWorkspaceMap: .repositoryMap
        case .xcodeProject: .capableWorkspace
        case .loadSkill: .skills
        case .safariMCP: .safariMCP
        case .xcodeMCP: .xcodeMCP
        case .connector: .connectors
        case .webSearch: .webSearch
        case .delegateTask, .callPowerfulModel: .delegateModel
        case .vmExec, .vmFile, .vmExport, .vmViewImage: .coworkVM
        }
    }

    /// Built-in profiles keep the product guide, Ripgrep, and file removal
    /// opt-in. Explicit `selectedIDs` remain authoritative for custom
    /// overrides, so users can add any of these capabilities when needed.
    private static func membership(
        for profile: ModelRuntimeProfile
    ) -> [(ToolCapabilityID, ToolAvailabilityRequirement)] {
        switch profile {
        case .microtask:
            // This is the default native on-device surface, not a competence
            // judgment. Explicit profile selections may widen it as supported
            // by the resolved tool tier and workspace context. The product
            // guide remains an explicit override capability rather than a
            // default tool on any runtime profile.
            return [
                .listWorkspace,
                .readFile,
                .writeOnDevice,
                .createSkill
            ]
                .sorted { $0.rawValue < $1.rawValue }
                .map { ($0, requirement(for: $0)) }
        case .standalone:
            return [
                (.listWorkspace, .workspace),
                (.swiftWorkspaceMap, .repositoryMap),
                (.readFile, .workspace),
                (.fileSystem, .workspace),
                (.git, .workspace),
                (.bash, .workspace),
                (.swiftPackageManager, .workspace),
                (.xcodeProject, .capableWorkspace),
                (.editFile, .workspace),
                (.loadSkill, .skills),
                (.taskList, .always),
                (.createSkill, .workspace)
            ]
        case .orchestrator:
            return [
                (.listWorkspace, .workspace),
                (.fileSystem, .workspace),
                (.loadSkill, .skills),
                (.taskList, .always),
                (.createSkill, .workspace),
                (.callPowerfulModel, .delegateModel)
            ]
        case .delegate:
            return [
                (.listWorkspace, .workspace),
                (.swiftWorkspaceMap, .repositoryMap),
                (.readFile, .workspace),
                (.fileSystem, .workspace),
                (.git, .workspace),
                (.bash, .workspace),
                (.swiftPackageManager, .workspace),
                (.xcodeProject, .capableWorkspace),
                (.editFile, .workspace),
                (.loadSkill, .skills),
                (.createSkill, .workspace)
            ]
        }
    }

    private static func assignment(
        id: ToolCapabilityID,
        requirement: ToolAvailabilityRequirement,
        tier: ModelToolTier,
        context: ToolAccessContext
    ) -> ModelToolAssignment {
        guard tier != .none else {
            return .init(
                id: id,
                isRegistered: false,
                unavailableReason: "Tool calling unavailable"
            )
        }
        switch requirement {
        case .always:
            return .init(id: id, isRegistered: true, unavailableReason: nil)
        case .workspace where !context.hasWorkspace:
            return .init(id: id, isRegistered: false, unavailableReason: "Choose a workspace")
        case .skills where !context.hasSkills:
            return .init(id: id, isRegistered: false, unavailableReason: "No skills installed")
        case .safariMCP where !context.safariMCPEnabled:
            return .init(
                id: id,
                isRegistered: false,
                unavailableReason: "Enable Safari MCP in Settings > Agents > Experimental"
            )
        case .connectors where !context.hasSessionConnectors:
            return .init(
                id: id,
                isRegistered: false,
                unavailableReason: "Turn on a connector for the session in Connectors"
            )
        case .webSearch where !context.webSearchEnabled:
            return .init(
                id: id,
                isRegistered: false,
                unavailableReason: "Save a Brave Search key in Settings › Permissions and turn Web Search on for the session"
            )
        case .xcodeMCP where !context.xcodeMCPEnabled:
            return .init(
                id: id,
                isRegistered: false,
                unavailableReason: "Enable Xcode MCP in Settings > Agents > Experimental"
            )
        case .delegateModel where !context.hasDelegateModel:
            return .init(id: id, isRegistered: false, unavailableReason: "Configure a delegate model")
        case .repositoryMap:
            return context.hasWorkspace
                ? .init(id: id, isRegistered: true, unavailableReason: nil)
                : .init(id: id, isRegistered: false, unavailableReason: "Choose a workspace")
        case .capableWorkspace:
            return context.hasWorkspace
                ? .init(id: id, isRegistered: true, unavailableReason: nil)
                : .init(id: id, isRegistered: false, unavailableReason: "Choose a workspace")
        default:
            return .init(id: id, isRegistered: true, unavailableReason: nil)
        }
    }
}
