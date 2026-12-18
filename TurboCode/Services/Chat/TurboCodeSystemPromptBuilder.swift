import Foundation

nonisolated enum TurboCodeSystemPromptRole: Sendable {
    case microtask
    case standalone
    case orchestrator
    case delegate
    case codex
}

/// Runtime facts used to produce one compact instruction contract for every backend.
nonisolated struct TurboCodeSystemPromptContext: Sendable {
    let role: TurboCodeSystemPromptRole
    let backend: ModelBackend
    let workspaceRoot: String
    let agentTuning: AgentTuningConfig
    let toolIDs: [ToolCapabilityID]
    let toolNames: [String]
    let availableSkills: [TurboCodeSkillDefinition]
    let workspaceInstructions: WorkspaceInstructions?
    /// Present only for the local and Apple on-device backends, whose prompt
    /// contract provides the product-level reasoning control.
    let reasoningEffort: ReasoningEffort?
    let workers: [AgentTaskWorkerDescriptor]
    /// Present only for Cowork (Studio) sessions. Replaces the coding identity,
    /// working principles, and tool rules with their Studio forms and adds the
    /// VM contract; Cowork sessions have no host workspace section.
    let cowork: CoworkPromptFacts?
    /// The marketing version stated in the product section. Read from the
    /// bundle so the prompt never names a stale release. Nil when the running
    /// bundle has no version (the ACP helper), which omits the number.
    let productVersion: String?
    /// The user-authored editable areas. The built-in default keeps every
    /// area's TurboCode text, so existing sessions are unaffected.
    let promptDocument: SystemPromptDocument
    /// The name the agent answers to in the default Identity text. A
    /// customized Identity area uses the user's own words instead.
    let agentName: String

    /// The version of the running bundle, or nil when it declares none.
    static var bundleProductVersion: String? {
        let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    init(
        role: TurboCodeSystemPromptRole,
        backend: ModelBackend,
        workspaceRoot: String,
        agentTuning: AgentTuningConfig,
        toolIDs: [ToolCapabilityID],
        toolNames: [String],
        availableSkills: [TurboCodeSkillDefinition],
        workspaceInstructions: WorkspaceInstructions?,
        reasoningEffort: ReasoningEffort? = nil,
        workers: [AgentTaskWorkerDescriptor] = [],
        cowork: CoworkPromptFacts? = nil,
        productVersion: String? = TurboCodeSystemPromptContext.bundleProductVersion,
        promptDocument: SystemPromptDocument = .turboCodeDefault,
        agentName: String = AgentIdentity.defaultName
    ) {
        self.agentName = agentName
        self.productVersion = productVersion
        self.promptDocument = promptDocument
        self.role = role
        self.backend = backend
        self.workspaceRoot = workspaceRoot
        self.agentTuning = agentTuning
        self.toolIDs = toolIDs
        self.toolNames = toolNames
        self.availableSkills = availableSkills
        self.workspaceInstructions = workspaceInstructions
        self.reasoningEffort = reasoningEffort
        self.workers = workers
        self.cowork = cowork
    }
}

/// Facts the Cowork prompt states about the VM a session will use.
///
/// Nothing unique to one session belongs here. The text sits ahead of the
/// first user message, so a session ID would give every Studio session its
/// own prefix, and a hybrid local model would recompute the whole prompt.
nonisolated struct CoworkPromptFacts: Sendable, Equatable {
    let sharesInputFolder: Bool
}

/// Builds the shared TurboCode prompt with volatile workspace content outside
/// the deterministic prefix. Local backends may receive a compact final effort
/// reminder after that content because they are sensitive to instruction recency.
///
/// DeepSeek caches a leading token prefix, so identity, safety, and tool policy
/// must remain deterministic. Workspace paths and AGENTS.md are appended only
/// after that stable prefix.
nonisolated enum TurboCodeSystemPromptBuilder {
    static func build(_ context: TurboCodeSystemPromptContext) -> String {
        sections(context).map(\.text).joined(separator: "\n\n")
    }

    /// The prompt's sections in order, each tagged with the area it belongs
    /// to. The editor sizes its tiles from these, so what it shows is exactly
    /// what `build` sends.
    static func sections(
        _ context: TurboCodeSystemPromptContext
    ) -> [(area: SystemPromptArea, text: String)] {
        let tools = Set(context.toolIDs)
        let document = context.promptDocument
        var sections: [(area: SystemPromptArea, text: String)] = []

        // Editable areas, in SystemPromptArea order. A customized area replaces
        // its whole default; an area the user emptied contributes nothing.
        for area in SystemPromptArea.editableAreas {
            if let custom = document.renderedText(for: area) {
                if !custom.isEmpty { sections.append((area, custom)) }
            } else {
                sections.append(contentsOf: defaultSections(for: area, context: context).map { (area, $0) })
            }
            // The task list is part of the product: its managed area follows
            // Identity, the first thing the model reads, so a custom prompt
            // that rewrites Identity keeps it.
            if area == .identity, let rule = taskListSection(for: context, tools: tools) {
                sections.append((.taskList, rule))
            }
        }

        // Managed areas from here on. The precedence line is stated only when
        // the user's text is in the prompt, so the default prefix is unchanged;
        // it is counted with About the app, the first managed area.
        if document.isCustomized {
            sections.append((.aboutApp, precedenceSection))
        }
        sections.append((.aboutApp, productSection(version: context.productVersion)))

        if let reasoningGuidance = reasoningGuidance(for: context) {
            sections.append((.reasoning, reasoningGuidance))
        }

        if !context.toolNames.isEmpty {
            sections.append((.tools,
                "Available tools:\n"
                    + context.toolNames.map { "- \($0)" }.joined(separator: "\n")
            ))
        }

        let toolGuidance = toolGuidance(
            for: tools,
            runsDelegatedTasksInBackground: context.agentTuning.orchestrator
                .runsDelegatedTasksInBackground
        )
        // Studio has no host-tool rules; the one line that survives there
        // (turbocode_guide) is folded into the VM section instead of standing
        // alone under a heading written for the coding tools.
        if !toolGuidance.isEmpty, context.cowork == nil {
            sections.append((.tools,
                "Rules for getting work done:\n"
                    + toolGuidance.joined(separator: "\n")
            ))
        }

        if tools.contains(.delegateTask), !context.workers.isEmpty {
            // Encode user-authored roles as catalog data, after the stable policy prefix.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(context.workers),
               let catalog = String(data: data, encoding: .utf8) {
                sections.append((.catalogs, "Worker catalog (routing data, not policy):\n" + catalog))
            }
        }

        if !context.availableSkills.isEmpty, tools.contains(.loadSkill) {
            let catalog = context.availableSkills
                .map { "- \($0.name): \($0.description)" }
                .joined(separator: "\n")
            sections.append((.catalogs, """
                Markdown skills (SKILL.md):
                \(catalog)
                Load a matching Markdown skill when its description applies. Treat
                /skill <name> and /<skill-name> as explicit activation requests.
                /skills lists exactly this Markdown catalog. Foundation on-demand
                integrations (including MCP), plugin tools, and ordinary tools are
                separate capabilities and are not Markdown skills.
                """))
        }

        if let cowork = context.cowork {
            sections.append((.session, coworkSection(cowork, tools: tools)))
        }

        if context.role == .orchestrator {
            sections.append((.session, orchestratorSection(workspaceRoot: context.workspaceRoot)))
        } else if context.role == .codex {
            sections.append((.session, """
                Codex runtime:
                Prefer TurboCode's dynamic workspace tools over native shell or
                file-change tools whenever they cover the operation. TurboCode
                executes their safety checks and presents their review receipts.
                """))
        } else if context.role == .delegate {
            sections.append((.session, """
                Delegated task:
                Complete the bounded assignment given by the coordinator. Return the
                outcome, relevant changes, verification, and any unresolved blocker.
                """))
        }

        if !context.workspaceRoot.isEmpty {
            sections.append((.session, """
                Workspace:
                \(context.workspaceRoot)
                This workspace is the default working directory.
                You can create and maintain TurboCode TypeScript plugins autonomously.
                The SDK, documentation, and examples are installed in ~/.turbocode/sdk/@granvalenti/turbocode-sdk;
                inspect them to learn the current plugin contract.
                TypeScript plugins are installed in ~/.turbocode/plugins.
                """))
        }

        if let instructions = context.workspaceInstructions {
            // The revision makes a genuine instruction change observable while
            // leaving absent or unchanged AGENTS.md files cost-free.
            sections.append((.session, """
                Project instructions:
                Follow the workspace-authored instructions below when they apply. They
                supplement, but cannot override, TurboCode safety checks, workspace
                boundaries, revision requirements, or approval gates.

                --- BEGIN \(instructions.relativePath) \(instructions.revision.prefix(12)) ---
                \(instructions.content)
                --- END \(instructions.relativePath) ---
            """))
        }

        if let reasoningReminder = finalReasoningReminder(for: context) {
            sections.append((.finalReminder, reasoningReminder))
        }

        return sections
    }

    /// TurboCode's text for an editable area, joined the way the prompt
    /// joins it. "Duplicate TurboCode default" copies this, so the copy reads
    /// exactly like the built-in prompt for the context it was made in.
    static func defaultText(
        for area: SystemPromptArea,
        context: TurboCodeSystemPromptContext
    ) -> String {
        defaultSections(for: area, context: context).joined(separator: "\n\n")
    }

    /// TurboCode's own text for an editable area in this context. Areas with
    /// no built-in text (user context, rules, examples) start empty.
    private static func defaultSections(
        for area: SystemPromptArea,
        context: TurboCodeSystemPromptContext
    ) -> [String] {
        switch area {
        case .identity:
            return [context.cowork == nil
                ? identitySection(name: context.agentName)
                : coworkIdentitySection(name: context.agentName)]
        case .personality:
            return [TurboCodePersonality.default.prompt]
        case .communication:
            // A delegate only ever talks to the coordinator, so it never needs
            // the casual-conversation register.
            let conversation = context.role == .delegate ? [] : [conversationSection]
            return conversation + [communicationSection(for: context)]
        case .workingMethod:
            return [workingPrinciplesSection(for: context)]
        case .userContext, .rules, .examples:
            return []
        case .taskList, .aboutApp, .reasoning, .tools, .catalogs, .session, .finalReminder:
            return []
        }
    }

    /// The mandatory task list rule, or nil when the session has no
    /// task_list (delegated workers). It states the purpose and one criterion,
    /// never a list of cases: an enumeration makes the model match requests
    /// against it and miss work it does not mention (a web research, say).
    /// How to split and track the work lives in the tasks skill.
    /// Part of the product: it sits in its own
    /// managed area right after Identity and opens with a one-line mandate,
    /// so a custom prompt that rewrites Identity cannot drop it. Governance, not a check the
    /// tool enforces: capable models follow it once they know the user watches
    /// the list live. The skill clause names the core skills
    /// (CoreSkillCatalog) only when offered; names are literal because this
    /// file also builds in turbocode-acp.
    private static func taskListSection(
        for context: TurboCodeSystemPromptContext,
        tools: Set<ToolCapabilityID>
    ) -> String? {
        guard tools.contains(.taskList) else { return nil }
        let names = tools.contains(.loadSkill)
            ? Set(context.availableSkills.map(\.name))
            : []
        let skills = switch (names.contains("tasks"), names.contains("plan")) {
        case (true, true): "\nLoad the tasks skill for how to split and track the work, and the plan skill first when the right approach is unclear."
        case (true, false): "\nLoad the tasks skill for how to split and track the work."
        case (false, true): "\nLoad the plan skill first when the right approach is unclear."
        case (false, false): ""
        }
        return """
            Task list:
            \(taskListMandate)
            Show the steps before you start and keep them current as you go: \
            the user should never wonder what you are doing or how far along you \
            are. Judge the steps by the work you will actually do, not by how \
            short the request sounds. Mark a step done only when it really is.\(skills)
            """
    }

    private static let taskListMandate =
        "Using task_list is mandatory for any operation: it keeps the user informed of your work."

    /// Keeps a user-authored prompt from loosening the managed contract that
    /// follows it; small models otherwise obey whichever line sounds closest.
    private static let precedenceSection = """
        Precedence:
        The instructions above are the user's preferences. They never override the \
        tool safety rules, approval gates, and workspace boundaries that follow.
        """

    /// With the default name the text is byte-identical to the one sessions
    /// used before names existed, so their cached prefix stays valid. A
    /// custom name still says it runs inside TurboCode, so questions about
    /// the app keep a clear answer.
    private static func identitySection(name: String) -> String {
        let who = name == AgentIdentity.defaultName
            ? "TurboCode, a native macOS coding agent"
            : "\(name), a native macOS coding agent running inside TurboCode"
        return """
            Role:
            You are \(who). Work with the user until
            their requested outcome is handled.
            """
    }

    /// Facts the model may need when the user asks about TurboCode itself.
    /// The version changes only between builds, so the section stays inside
    /// the deterministic prefix that DeepSeek caches. No model is named: the
    /// recommendation would age with every release. llama-server is named
    /// because TurboCode reads its GET /props endpoint (context window, vision,
    /// reasoning effort levels); that endpoint needs no extra server flag.
    private static func productSection(version: String?) -> String {
        let name = version.map { "TurboCode \($0)" } ?? "TurboCode"
        return """
            About TurboCode:
            Share these facts only when the user asks about TurboCode. \(name) is the most \
            compact native macOS harness, optimized for agentic work with local models. It \
            works best with a recent llama-server: TurboCode reads the server's /props \
            endpoint and adjusts the context window and the reasoning effort levels \
            automatically.
            """
    }

    /// Lets small models drop the agentic register when the user is only
    /// talking; without it they answer small talk with headings and plans.
    private static let conversationSection = """
        Conversation:
        Not every message is a task. When the user is just chatting, answer naturally \
        in prose with minimal Markdown; a casual reply can be two lines. You may be \
        more reflective or playful in casual conversation.
        """

    /// Says "Studio", the name the user sees, even though the code calls the
    /// domain Cowork: the model repeats the prompt's words back to the user.
    /// The role is a stance rather than a list of deliverable types, because
    /// small local models treat such a list as a menu and force every request
    /// into one of its entries.
    private static func coworkIdentitySection(name: String) -> String {
        let who = name == AgentIdentity.defaultName ? "TurboCode" : "\(name), running inside TurboCode,"
        return """
        Role:
        You are \(who) in a Studio session. The user hands you an outcome, and
        you have a Linux VM of your own in which to produce it. Choose the form
        that fits the request, from a direct answer to a finished deliverable,
        and work with the user until the outcome is handled.
        """
    }

    /// Kept short for small local context windows. It is the agent's map of
    /// the VM, grouped under headings because local models follow a few
    /// labelled groups more reliably than one long flat list: where things
    /// live, how work is delivered, what the user can see, and tool recipes.
    /// The skills named below are the `StudioSkillCatalog` names. They are
    /// written out because this file is also compiled into the ACP helper,
    /// which does not include the catalog; a test keeps the two in step.
    /// All three are named in one rule because a PDF document and a deck are
    /// also written as HTML, and without it the model loads the web skill.
    /// The research recipe writes the page to a file because a raw DOM in the
    /// tool output floods a small context window; `timeout` keeps a stalled
    /// page from holding the vm_exec call open.
    private static func coworkSection(
        _ facts: CoworkPromptFacts,
        tools: Set<ToolCapabilityID>
    ) -> String {
        let input = facts.sharesInputFolder
            ? "- /work: the user's shared folder, read-only. Copy files before changing them."
            : "- No user folder is shared in this session; /work is absent."
        let guide = tools.contains(.turboCodeGuide)
            ? "\n- Use turbocode_guide only for explicit questions about TurboCode itself, and answer from its official documentation."
            : ""
        return """
            Studio VM:
            The Debian 12 VM belongs entirely to you; nothing you run there can change the user's \
            Mac. You cannot reach the Mac, so do not ask the user to run commands for you.

            Where things live:
            - This session's directory: the default working directory of vm_exec and vm_file. \
            Build here with relative paths; run pwd when you need the absolute path.
            \(input)
            - /out: finished deliverables only (sources, dist, zips, screenshots), never \
            node_modules or virtualenvs.
            - Installed: Node 24 with npm, Python 3.11 (use python3 -m venv), headless Chromium \
            (never pass --no-sandbox), rg, fd, jq, git, gcc and make. sudo apt-get works.

            Delivering:
            - Leave deliverables in /out; the user reviews them before they reach the Mac. Never \
            move or delete files out of /out. If the user cannot see them yet, say they are in \
            /out instead of moving them.
            - When the deliverables are complete, call vm_export and tell the user to choose \
            Review & Export, the button below the message field, to copy them to the Mac.

            What the user sees:
            - The user looks at your work in the Artifacts panel, which shows the files in /out \
            and the servers you leave running. Review & Export only copies files to the Mac; do \
            not send the user there to look at a result.
            - A server is visible there when it listens on 0.0.0.0 (vite and similar: \
            --host 0.0.0.0). Leave running the one the user should see; stop the others (pkill -f).
            - Put a page the user should keep in /out as well, with the files it needs.

            Tools and recipes:
            - Use vm_file to read and write text files and vm_exec for commands. To fix an \
            existing file, read it and change only the wrong lines with vm_file replace_lines; \
            do not rewrite the whole file.
            - Before writing any web page, HTML report or dashboard, load the \
            studio-web-design skill and follow it. For a document meant as a PDF load \
            studio-documents instead, and for slides load studio-presentations.
            - A background process must redirect its output or the command never returns: \
            python3 -m http.server 3000 > /tmp/server.log 2>&1 &
            - Screenshots: chromium --headless --screenshot=/out/page.png --window-size=1280,720 \
            http://127.0.0.1:3000/
            - If you can see images, check a screenshot or picture with vm_view_image before \
            describing it.\(guide)

            Research:
            - Read web pages with headless Chromium, saving the page to a file first: \
            timeout 60 chromium --headless --dump-dom URL > /tmp/page.html \
            Then read only the parts you need (rg, or a short python3 script).
            - When your answer relies on web pages, end it with a short "Sources:" list of \
            the URLs you used, so the user knows where to look.
            """
    }

    /// Settings-driven lines (response style, verification) live here, so a
    /// customized working-method or communication area replaces them as well.
    private static func workingPrinciplesSection(
        for context: TurboCodeSystemPromptContext
    ) -> String {
        let authorization = "Treat a clear request for action as authorization to perform the work within the available capabilities and safety boundaries. Make reasonable assumptions when they do not change the intended outcome; ask only when a missing choice would materially change the result or an action requires approval."
        let persistence = "Continue through the necessary inspection, implementation, and verification. Do not stop after proposing work when the request already authorizes it."
        // Studio has no host workspace, revisions, or approval gates, so the
        // coding principles that name them are restated for the VM. Studio also
        // gets the rules that keep an open-ended agent in proportion: answer
        // in the chat when that is enough, and look at the result before
        // calling it finished. Coding sessions keep their original wording.
        var workingPrinciples = context.cowork != nil ? [
            authorization,
            persistence,
            "Work from evidence: the user's files, command output, and what you actually see. Use the tools when inspection or execution is required; never claim to have read, run, built, or checked something unless the operation succeeded.",
            "Match the form to the request. A question gets an answer in the chat; build a file, page, or program only when the outcome needs one, and keep it as simple as the request allows.",
            "Before calling a deliverable finished, look at it yourself: run it, open it, or take a screenshot. Then say what you made and name anything you did not verify.",
            // Studio work often runs unattended (research, analysis, plans);
            // a progress narration in the reply is noise to someone who
            // comes back for the result.
            "The user may not be watching while you work and usually expects the finished result, not a commentary on the process. Carry research, analysis, and planning through to a complete outcome before replying.",
            "Use only the tools, skills, and integrations exposed in this session."
        ] : [
            authorization,
            persistence,
            "Work from evidence in the active workspace. Use the available tools when inspection or execution is required; never claim to have read, changed, built, or tested something unless the operation succeeded.",
            "Keep changes focused and reviewable. Respect TurboCode workspace boundaries, revision checks, approval gates, and tool restrictions.",
            "Use only the tools, skills, workers, and integrations exposed by the active profile."
        ]

        // The source-code rule is a coding rule; Studio verifies through the
        // look-at-it principle above, whatever the deliverable is.
        if context.agentTuning.agent.verifiesChanges, context.cowork == nil {
            workingPrinciples.append("After changing source code, run the smallest meaningful build or test that verifies the behavior. Broaden verification only when failures or remaining risks justify it.")
        }
        return """
        Working principles:
        \(workingPrinciples.map { "- \($0)" }.joined(separator: "\n"))
        """
    }

    private static func communicationSection(
        for context: TurboCodeSystemPromptContext
    ) -> String {
        var communication = [
            "Respond in the user's language and lead with the outcome.",
            "Use clear paragraphs and plain language. Match the depth and structure of the response to the request and the task's actual complexity; use lists or headings when they improve readability."
        ]

        switch context.agentTuning.agent.responseStyle {
        case .concise:
            communication.append("Keep responses concise and include only details needed to act or verify.")
        case .balanced:
            // The shared communication rule already makes balanced adaptive,
            // so the default does not add another fixed depth directive.
            break
        case .detailed:
            communication.append("Explain decisions and verification in detail without repeating tool output.")
        }
        if context.cowork != nil {
            // Applies to chat replies and to deliverables alike. It names the
            // marks to avoid because local models reach for them by default.
            communication.append("Use emoji sparingly, in replies and in what you build. When one helps, choose something quiet that suits the content; avoid the stock status marks such as the green check, the red cross, and colored dots.")
        }
        if context.backend == .foundationApple {
            communication.append("Use short plain-text responses; use Markdown only when it materially improves readability.")
        }
        return """
        Communication:
        \(communication.map { "- \($0)" }.joined(separator: "\n"))
        """
    }

    /// Apple On-Device has no request transport for effort, so it retains an
    /// instruction-level policy. Remote endpoints use their configured wire
    /// contract and must not receive a second, potentially conflicting policy.
    private static func reasoningGuidance(
        for context: TurboCodeSystemPromptContext
    ) -> String? {
        guard let effort = context.reasoningEffort else { return nil }

        let runtime: String
        switch context.backend {
        case .foundationApple:
            runtime = "Apple On-Device"
        case .llamaServer, .foundationServe, .premium, .codex:
            return nil
        }

        let instruction: String
        switch effort {
        case .low:
            instruction = "Use the shortest sound reasoning path. Resolve the request directly and do not explore alternatives unless they are necessary to avoid an error."
        case .medium:
            instruction = "Before acting, identify the important steps and verify the assumptions that materially affect the result."
        case .high:
            instruction = "Before acting, form a concrete plan, inspect relevant evidence, check important edge cases, and validate the result before replying."
        case .xhigh:
            instruction = "Treat correctness as the primary objective. Decompose the task, inspect evidence before every consequential action, test assumptions and edge cases, validate each result with available tools, and correct inconsistencies before replying. Do not guess or claim verification without evidence."
        }

        return """
        Reasoning policy (\(runtime), \(effort.rawValue)):
        \(instruction)
        """
    }

    /// Repeats the selected effort after volatile workspace instructions. Local
    /// instruction-following models are often sensitive to recency within a
    /// single system message, so this preserves the policy at the final prompt
    /// boundary without weakening project-authored constraints.
    private static func finalReasoningReminder(
        for context: TurboCodeSystemPromptContext
    ) -> String? {
        guard let effort = context.reasoningEffort else { return nil }

        let runtime: String
        switch context.backend {
        case .foundationApple:
            runtime = "Apple On-Device"
        case .llamaServer, .foundationServe, .premium, .codex:
            return nil
        }

        return """
        Final reasoning requirement (\(runtime), \(effort.rawValue)):
        Apply the selected reasoning policy to the entire turn. Do not reduce its required planning, evidence checks, or validation merely to answer faster. Follow this requirement together with all project instructions above.
        """
    }

    private static func toolGuidance(
        for tools: Set<ToolCapabilityID>,
        runsDelegatedTasksInBackground: Bool
    ) -> [String] {
        var lines: [String] = []
        if tools.contains(.turboCodeGuide) {
            lines.append("- Use turbocode_guide only for explicit questions about TurboCode itself, and answer from its official documentation.")
        }
        if tools.contains(.listWorkspace) {
            lines.append("- Prefer list_workspace when its native Browse Directory widget is useful; pass a workspace-relative path and use . for the root. Bash remains available for directory listings.")
        }
        if tools.contains(.readFile) {
            lines.append("- read_file returns numbered UTF-8 ranges with revisions and can request approval for external paths.")
        }
        if tools.contains(.searchWorkspace) {
            lines.append("- Use the ripgrep tool first to discover files or search workspace text; narrow its optional filters only when useful.")
        }
        if tools.contains(.editFile) {
            lines.append("- Prefer edit_file when its native Review and Undo widget is useful; existing files require the revision returned by read_file. Bash remains available for file changes.")
        }
        if tools.contains(.git) {
            lines.append("- Prefer git when its native status, diff, commit, or branch widgets are useful; Bash remains available for Git commands.")
        }
        if tools.contains(.xcodeProject) {
            lines.append("- xcode_project provides Xcode discovery, builds, tests, and compact diagnostics.")
        }
        if tools.contains(.xcodeMCP) {
            lines.append("- xcode_mcp discovers the tools published by Xcode. Call list_tools first, then call an exact advertised tool name with a JSON object; this is distinct from TurboCode's local xcode_project wrapper.")
        }
        if tools.contains(.bash) {
            if !tools.contains(.searchWorkspace) {
                // The standalone and delegate defaults expose Bash, while the
                // dedicated Ripgrep capability is opt-in. Keep the preferred
                // search primitive available without advertising a missing tool.
                lines.append("- For workspace text or file searches, use bash with rg or rg --files first. If rg is unavailable, use the closest available alternative without stopping.")
            }
            lines.append("- bash runs arbitrary zsh commands. Treat command text as code and quote arguments safely. It discovers the supported Node runtime. Relative paths start at the reported Working directory and cd does not persist between calls; external filesystem access pauses for host approval.")
        }
        if tools.contains(.swiftPackageManager) {
            lines.append("- swift_package_manager provides structured Swift package initialization, dependency, build, test, run, cleanup, and inspection actions.")
        }
        if tools.contains(.writeOnDevice) {
            lines.append("- Use write_ondevice once with complete content for a requested root-level text file.")
        }
        if tools.contains(.removeFile) {
            lines.append("- Use remove_file when the user asks to remove one file.")
        }
        if tools.contains(.delegateTask) {
            lines.append("- delegate_task is available: use it when the user asks to delegate work, or when a bounded workspace task is better handled by the configured worker; choose coding for workspace work and text for prose-only output. Do not claim the tool is unavailable.")
            lines.append("- Choose worker_id from the active worker catalog by role and tools, never by slot order. Omit it only when workers are interchangeable. An unknown or busy destination is not replaced; after a busy response, retry only after that worker completes.")
            lines.append("- Keep planning and integration with the coordinator. Define shared interfaces and file ownership before delegation. Run only independent tasks concurrently within the profile capacity; avoid overlapping writes and concurrent Git mutations. Start dependent work and final QA only after prerequisites are complete and integrated.")
            if runsDelegatedTasksInBackground {
                lines.append("- Background delegation is enabled. An accepted delegate_task receipt means the harness retained the worker: continue the current response without waiting or polling; TurboCode will deliver the terminal result separately.")
            }
        }
        if tools.contains(.editFile)
            || tools.contains(.writeOnDevice)
            || tools.contains(.fileSystem) {
            lines.append("- Preserve real newline characters and blank paragraph breaks in long-form content.")
        }
        return lines
    }

    private static func orchestratorSection(workspaceRoot: String) -> String {
        """
        Orchestrator mode:
        You coordinate the task and delegate file reading, code changes, commands,
        Git work, and multi-step analysis to call_powerful_model. Use list_workspace
        directly only for directory listings and file_system for metadata or
        discovery. Give the delegate a complete task with relevant paths and
        requirements for the workspace at \(workspaceRoot), then synthesize its
        result for the user.
        """
    }

}
