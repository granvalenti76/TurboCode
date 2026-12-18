import Foundation
import FoundationModels
import Synchronization
import Testing
@testable import TurboCode

/// The Cowork tool boundary: VM tools never reach Coding sessions, host tools
/// never reach Cowork sessions, and the VM tools drive the runtime correctly.
@Suite("Cowork session tools")
struct CoworkSessionToolsTests {
    /// Every capability that can read or change the Mac.
    static let hostCapabilities: Set<ToolCapabilityID> = Set(ToolCapabilityID.allCases)
        .subtracting([.vmExec, .vmFile, .vmExport, .vmViewImage, .turboCodeGuide, .loadSkill, .taskList])

    // MARK: Catalog boundary

    @Test("No Coding plan ever registers a VM tool, even when everything is selected")
    func codingPlansNeverContainVMTools() {
        let context = ToolAccessContext(
            hasWorkspace: true,
            hasSkills: true,
            safariMCPEnabled: true,
            xcodeMCPEnabled: true,
            hasDelegateModel: true,
            repositoryMapDetail: .enhanced
        )
        let profiles: [ModelRuntimeProfile] = [.microtask, .standalone, .orchestrator, .delegate]
        let tiers: [ModelToolTier] = [.onDevice, .standard, .enhanced]
        for profile in profiles {
            for tier in tiers {
                for selection in [nil, Set(ToolCapabilityID.allCases)] {
                    let plan = ModelToolCatalog.plan(
                        profile: profile, tier: tier, context: context, selectedIDs: selection
                    )
                    #expect(plan.registeredIDs.allSatisfy { !$0.isCoworkVMTool },
                            "\(profile) \(tier) selection: \(selection == nil ? "default" : "all")")
                }
            }
        }
    }

    @Test("The Cowork plan contains the VM tools and nothing that touches the Mac")
    func coworkPlanExcludesHostCapabilities() {
        let context = ToolAccessContext(
            hasWorkspace: true,
            hasSkills: true,
            safariMCPEnabled: true,
            xcodeMCPEnabled: true,
            hasDelegateModel: true,
            repositoryMapDetail: .enhanced
        )
        for tier in [ModelToolTier.onDevice, .standard, .enhanced] {
            let plan = ModelToolCatalog.coworkPlan(tier: tier, context: context)
            #expect(plan.registeredIDs.isSuperset(of: [.vmExec, .vmFile, .vmExport, .vmViewImage]))
            #expect(plan.registeredIDs.isDisjoint(with: Self.hostCapabilities))
        }
    }

    @Test("VM tools are hidden from host tool lists but still describable")
    func vmToolsStayOutOfHostDescriptors() {
        #expect(!ModelToolCatalog.descriptors.contains { $0.id.isCoworkVMTool })
        #expect(ModelToolCatalog.descriptor(for: .vmExec).name == "VM Command")
        #expect(ModelToolCatalog.descriptor(for: .vmFile).name == "VM Files")
    }

    @Test("A Cowork session registers only VM tools, even with plugins, Safari, and extra tools enabled")
    @MainActor
    func coworkSessionRegistersOnlyVMTools() throws {
        var tuning = AgentTuningConfig.default
        tuning.experimental.safariMCPEnabled = true
        tuning.experimental.thirdPartyPluginsEnabled = true
        let session = ModelSessionFactory.makeSession(
            configuration: ModelSessionConfiguration(
                backend: .llamaServer,
                activeRemoteModel: .fallbackLlama,
                delegateRemoteModel: .fallbackLlama,
                orchestratorMode: .standalone,
                workspaceRoot: "",
                agentTuning: tuning,
                availableSkills: [],
                documentationStore: .live,
                activeDynamicProfile: nil,
                reasoningEffort: nil,
                delegateReasoningEffort: nil,
                activeTemperature: nil,
                delegateTemperature: nil,
                delegateToolIDs: nil,
                dropsCompletedToolCalls: false,
                workspaceInstructions: nil,
                cowork: Self.context(runtime: RecordingRuntime())
            ),
            history: [],
            events: ModelSessionEvents(
                toolStarted: { _, _, _ in },
                toolFinished: { _, _, _, _ in },
                delegationChanged: { _ in },
                additionalTools: [ListWorkspaceTool(workspaceRoot: "/tmp/workspace")]
            )
        )
        let entry = try #require(session.transcript.first)
        guard case .instructions(let instructions) = entry else {
            Issue.record("Expected session instructions")
            return
        }
        #expect(Set(instructions.toolDefinitions.map(\.name)) == ["turbocode_guide", "task_list", "vm_exec", "vm_file", "vm_export", "vm_view_image"])
    }

    /// The system prompt and the tool schemas are the prefix a local server
    /// caches. A hybrid model recomputes all of it when any token differs.
    @Test("Two Studio sessions with the same settings share one prompt prefix")
    @MainActor
    func studioSessionsShareTheirPrefix() throws {
        func prefix(sessionID: String) throws -> (text: String, tools: [String]) {
            let session = ModelSessionFactory.makeSession(
                configuration: ModelSessionConfiguration(
                    backend: .llamaServer,
                    activeRemoteModel: .fallbackLlama,
                    delegateRemoteModel: .fallbackLlama,
                    orchestratorMode: .standalone,
                    workspaceRoot: "",
                    agentTuning: .default,
                    availableSkills: StudioSkillCatalog.skills(for: .cowork),
                    documentationStore: .live,
                    activeDynamicProfile: nil,
                    reasoningEffort: nil,
                    delegateReasoningEffort: nil,
                    activeTemperature: nil,
                    delegateTemperature: nil,
                    delegateToolIDs: nil,
                    dropsCompletedToolCalls: false,
                    workspaceInstructions: nil,
                    cowork: Self.context(runtime: RecordingRuntime(), sessionID: sessionID)
                ),
                history: [],
                events: ModelSessionEvents(
                    toolStarted: { _, _, _ in },
                    toolFinished: { _, _, _, _ in },
                    delegationChanged: { _ in }
                )
            )
            guard case .instructions(let instructions) = try #require(session.transcript.first) else {
                Issue.record("Expected session instructions")
                return ("", [])
            }
            let text = instructions.segments.compactMap { segment -> String? in
                guard case .text(let text) = segment else { return nil }
                return text.content
            }.joined(separator: "\n")
            let tools = try instructions.toolDefinitions.map { tool in
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let schema = String(decoding: try encoder.encode(tool.parameters), as: UTF8.self)
                return tool.name + tool.description + schema
            }
            return (text, tools)
        }

        let first = try prefix(sessionID: "session-one")
        let second = try prefix(sessionID: "session-two")
        #expect(first.text.contains("Studio VM:"))
        #expect(!first.text.contains("session-one"))
        #expect(first.text == second.text)
        #expect(first.tools == second.tools)
    }

    // MARK: Admission

    @Test("Cowork turns are admitted only with a ready VM and a non-Codex backend")
    func admissionRules() {
        #expect(CoworkAdmission.evaluate(domain: .coding, backend: .codex, hasContext: false) == .allowed)
        #expect(CoworkAdmission.evaluate(domain: .cowork, backend: .codex, hasContext: true)
            == .rejected(CoworkAdmission.codexMessage))
        #expect(CoworkAdmission.evaluate(domain: .cowork, backend: .llamaServer, hasContext: false)
            == .rejected(CoworkAdmission.unavailableMessage))
        for backend in [ModelBackend.foundationApple, .llamaServer, .premium] {
            #expect(CoworkAdmission.evaluate(domain: .cowork, backend: backend, hasContext: true) == .allowed)
        }
    }

    // MARK: Prompt

    @Test("Only Studio prompts describe the VM and use the Studio principles, and they omit the host workspace")
    func coworkPromptSection() {
        func prompt(_ cowork: CoworkPromptFacts?, workspace: String) -> String {
            TurboCodeSystemPromptBuilder.build(TurboCodeSystemPromptContext(
                role: .standalone,
                backend: .llamaServer,
                workspaceRoot: workspace,
                agentTuning: .default,
                toolIDs: [.vmExec, .vmFile],
                toolNames: ["vm_exec", "vm_file"],
                availableSkills: [],
                workspaceInstructions: nil,
                cowork: cowork
            ))
        }
        let cowork = prompt(.init(sharesInputFolder: false), workspace: "")
        #expect(cowork.contains("Studio VM:"))
        // The model repeats the prompt's words, so it must say the name the
        // user sees and none of the coding-only rules.
        #expect(!cowork.contains("Cowork"))
        #expect(!cowork.contains("active workspace"))
        #expect(!cowork.contains("revision checks"))
        #expect(!cowork.contains("After changing source code"))
        #expect(!cowork.contains("Rules for getting work done"))
        #expect(cowork.contains("A question gets an answer in the chat"))
        #expect(cowork.contains("look at it yourself"))
        #expect(cowork.contains("Use emoji sparingly"))
        #expect(cowork.contains("may not be watching"))
        #expect(cowork.contains("Research:"))
        #expect(cowork.contains("chromium --headless --dump-dom URL > /tmp/page.html"))
        #expect(cowork.contains("\"Sources:\""))
        #expect(cowork.contains("run pwd when you need the absolute path"))
        #expect(cowork.contains("No user folder is shared"))
        #expect(!cowork.contains("Workspace:\n"))
        #expect(!cowork.contains("native macOS coding agent"))

        let shared = prompt(.init(sharesInputFolder: true), workspace: "")
        #expect(shared.contains("/work: the user's shared folder, read-only"))

        // Coding sessions keep their own wording and gain nothing from Studio.
        let coding = prompt(nil, workspace: "/tmp/project")
        #expect(!coding.contains("Studio VM:"))
        #expect(coding.contains("Work from evidence in the active workspace"))
        #expect(coding.contains("After changing source code"))
        #expect(!coding.contains("emoji"))
        #expect(!coding.contains("Research:"))
        #expect(!coding.contains("may not be watching"))
    }

    @Test("Prompts state the given product version, and only delegates skip the conversation register")
    func productAndConversationSections() {
        func prompt(_ role: TurboCodeSystemPromptRole, version: String?) -> String {
            TurboCodeSystemPromptBuilder.build(TurboCodeSystemPromptContext(
                role: role,
                backend: .llamaServer,
                workspaceRoot: "/tmp/project",
                agentTuning: .default,
                toolIDs: [],
                toolNames: [],
                availableSkills: [],
                workspaceInstructions: nil,
                productVersion: version
            ))
        }
        let standalone = prompt(.standalone, version: "9.99")
        #expect(standalone.contains("About TurboCode:"))
        #expect(standalone.contains("TurboCode 9.99 is the most compact native macOS harness"))
        #expect(standalone.contains("/props"))
        #expect(standalone.contains("Conversation:"))

        // A bundle without a version (the ACP helper) omits the number
        // instead of printing a placeholder.
        let unversioned = prompt(.standalone, version: nil)
        #expect(unversioned.contains("TurboCode is the most compact native macOS harness"))

        let delegate = prompt(.delegate, version: "9.99")
        #expect(delegate.contains("About TurboCode:"))
        #expect(!delegate.contains("Conversation:"))
    }

    // MARK: Tools against a fake runtime

    @Test("vm_exec boots the VM lazily and runs as the agent in the session directory")
    func vmExecRunsInSessionDirectory() async throws {
        let runtime = RecordingRuntime(stdout: "v24.21.0\n")
        let tool = VMExecTool(context: Self.context(runtime: runtime))

        let output = try await tool.call(arguments: VMExecArguments(
            command: "node -v", workingDirectory: nil, timeoutSeconds: 99_999
        ))

        #expect(output.hasPrefix("Exit code 0"))
        #expect(output.contains("v24.21.0"))
        #expect(await runtime.startCount == 1)
        let request = try #require(await runtime.requests.first)
        #expect(request.user == .agent)
        #expect(request.script.contains("mkdir -p '/home/cowork/sessions/session-1'"))
        #expect(request.script.contains("cd -- '/home/cowork/sessions/session-1'"))
        #expect(request.script.contains("node -v"))
        // Model-supplied timeouts are clamped to the tool maximum.
        #expect(request.timeout == .seconds(VMExecTool.maximumTimeoutSeconds))
    }

    @Test("vm_file writes content through stdin, never through the script")
    func vmFileWritesThroughStdin() async throws {
        let runtime = RecordingRuntime()
        let tool = VMFileTool(context: Self.context(runtime: runtime))
        let content = "line 1\n'; rm -rf / #\n$(whoami)\n"

        let output = try await tool.call(arguments: VMFileArguments(
            action: "write", path: "notes/draft.md", content: content,
            startLine: nil, lineCount: nil, depth: nil
        ))

        #expect(output.hasPrefix("Wrote"))
        // The first exec reads the previous version for the diff; the write
        // is the one carrying stdin.
        let request = try #require(await runtime.requests.first { $0.stdin != nil })
        #expect(request.stdin == Data(content.utf8))
        #expect(!request.script.contains("whoami"))
        #expect(request.script.contains("'/home/cowork/sessions/session-1/notes/draft.md'"))
    }

    @Test("A text write publishes a display-only Cowork diff receipt")
    func vmFileWritePublishesCoworkDiff() async throws {
        let runtime = RecordingRuntime(stdout: "Hello\nold line\n")
        let registry = ToolReceiptRegistry()
        let tool = VMFileTool(context: Self.context(runtime: runtime), receiptRegistry: registry)

        let output = try await tool.call(arguments: VMFileArguments(
            action: "write", path: "notes/draft.md", content: "Hello\nnew line\n",
            startLine: nil, lineCount: nil, depth: nil
        ))

        let token = try #require(output.receiptToken)
        guard case .diffPatch(let receipt) = try #require(await registry.take(token)) else {
            Issue.record("Expected a diff receipt")
            return
        }
        #expect(receipt.block.isCoworkVM)
        #expect(receipt.block.files.first?.path == "notes/draft.md")
        #expect(receipt.block.additions == 1)
        #expect(receipt.block.deletions == 1)
        #expect(receipt.block.reviewFiles?.first?.originalText == "Hello\nold line\n")
        #expect(receipt.block.reviewFiles?.first?.modifiedText == "Hello\nnew line\n")
    }

    @Test("vm_export lists exportable deliverables without build folders or links")
    func vmExportListsDeliverables() async throws {
        let outbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("VMExport-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outbox) }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: outbox.appendingPathComponent("site/node_modules/x"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: outbox.appendingPathComponent("site/node_modules/x/index.js"))
        try Data("<h1>hi</h1>".utf8).write(to: outbox.appendingPathComponent("site/index.html"))
        try Data("png".utf8).write(to: outbox.appendingPathComponent("shot.png"))
        try fileManager.createSymbolicLink(
            at: outbox.appendingPathComponent("hosts"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts")
        )
        let context = CoworkSessionContext(
            runtime: RecordingRuntime(),
            configuration: CoworkVMConfiguration(outbox: outbox),
            sessionID: "session-1"
        )

        #expect(CoworkExportPlanner.deliverables(in: outbox).map(\.path) == ["shot.png", "site/index.html"])
        let output = try await VMExportTool(context: context).call(arguments: VMExportArguments(summary: nil))
        #expect(output.hasPrefix("2 deliverables"))
        #expect(output.contains("- site/index.html"))
        #expect(!output.contains("node_modules"))
        #expect(!output.contains("hosts"))

        let empty = CoworkSessionContext(
            runtime: RecordingRuntime(),
            configuration: CoworkVMConfiguration(outbox: outbox.appendingPathComponent("missing")),
            sessionID: "session-2"
        )
        #expect(try await VMExportTool(context: empty).call(arguments: VMExportArguments(summary: nil))
            .hasPrefix("No deliverables"))
    }

    @Test("vm_file rejects oversized writes before reaching the VM")
    func vmFileRejectsOversizedWrites() async throws {
        let runtime = RecordingRuntime()
        let tool = VMFileTool(context: Self.context(runtime: runtime))
        let content = String(repeating: "x", count: VMFileTool.maximumWriteBytes + 1)

        let output = try await tool.call(arguments: VMFileArguments(
            action: "write", path: "big.txt", content: content,
            startLine: nil, lineCount: nil, depth: nil
        ))

        #expect(output.contains("limit"))
        #expect(await runtime.requests.isEmpty)
        #expect(await runtime.startCount == 0)
    }

    // MARK: vm_file partial edits and unchanged writes

    static func fingerprint(_ text: String) -> String {
        String(FileDigest.sha256(Data(text.utf8)).prefix(VMFileTool.fingerprintLength))
    }

    @Test("replace_lines rewrites only the chosen lines and reports the new fingerprint")
    func vmFileReplaceLinesSplicesTheFile() async throws {
        let original = "one\ntwo\nthree\nfour\n"
        let runtime = RecordingRuntime(stdout: original)
        let tool = VMFileTool(context: Self.context(runtime: runtime))

        let output = try await tool.call(arguments: VMFileArguments(
            action: "replace_lines", path: "game.js", content: "TWO\nTWO-B\n",
            startLine: 2, lineCount: nil, depth: nil,
            endLine: 3, fingerprint: Self.fingerprint(original)
        ))

        let edited = "one\nTWO\nTWO-B\nfour\n"
        let write = try #require(await runtime.requests.first { $0.stdin != nil })
        #expect(write.stdin == Data(edited.utf8))
        #expect(output.contains("fingerprint \(Self.fingerprint(edited))"))
        #expect(output.contains("     3  TWO-B"))
    }

    @Test("replace_lines refuses a stale or missing fingerprint without writing")
    func vmFileReplaceLinesNeedsCurrentFingerprint() async throws {
        let runtime = RecordingRuntime(stdout: "one\ntwo\n")
        let tool = VMFileTool(context: Self.context(runtime: runtime))

        let stale = try await tool.call(arguments: VMFileArguments(
            action: "edit", path: "game.js", content: "x",
            startLine: 1, lineCount: nil, depth: nil,
            endLine: 1, fingerprint: Self.fingerprint("one\nold\n")
        ))
        let missing = try await tool.call(arguments: VMFileArguments(
            action: "replace_lines", path: "game.js", content: "x",
            startLine: 1, lineCount: nil, depth: nil, endLine: 1
        ))

        #expect(stale.contains("Read the file again"))
        #expect(missing.contains("fingerprint"))
        #expect(await runtime.requests.allSatisfy { $0.stdin == nil })
    }

    @Test("File actions without a path name the omission instead of using the session folder")
    func vmFileActionsNeedPath() async throws {
        let runtime = RecordingRuntime(stdout: "one\n")
        let tool = VMFileTool(context: Self.context(runtime: runtime))

        // The exact call a small model sent: everything right except path.
        let edit = try await tool.call(arguments: VMFileArguments(
            action: "replace_lines", path: nil, content: "\n*co-edit*\n",
            startLine: 23, lineCount: nil, depth: nil,
            endLine: 22, fingerprint: "a11706300829"
        ))
        let write = try await tool.call(arguments: VMFileArguments(
            action: "write", path: " ", content: "x",
            startLine: nil, lineCount: nil, depth: nil
        ))

        #expect(edit.contains("replace_lines needs path"))
        #expect(write.contains("write needs path"))
        #expect(await runtime.requests.isEmpty)
    }

    @Test("Line splices insert, delete, keep the final newline, and reject lines outside the file")
    func lineSpliceEdgeCases() throws {
        let file = "a\nb\nc\n"
        let insert = try LineSplice.apply(to: file, startLine: 2, endLine: 1, content: "new").get()
        #expect(insert.text == "a\nnew\nb\nc\n")
        let delete = try LineSplice.apply(to: file, startLine: 2, endLine: 3, content: "").get()
        #expect(delete.text == "a\n")
        let append = try LineSplice.apply(to: "a\nb", startLine: 3, endLine: 2, content: "c").get()
        #expect(append.text == "a\nb\nc")
        #expect(throws: LineSplice.Failure.self) {
            try LineSplice.apply(to: file, startLine: 5, endLine: 5, content: "x").get()
        }
        #expect(throws: LineSplice.Failure.self) {
            try LineSplice.apply(to: file, startLine: 2, endLine: 9, content: "x").get()
        }
    }

    @Test("Writing content a file already has writes nothing, and repeating it ends the turn")
    func vmFileUnchangedWritesStopTheLoop() async throws {
        let content = "same\n"
        let runtime = RecordingRuntime(stdout: content)
        let tool = VMFileTool(context: Self.context(runtime: runtime))
        let arguments = VMFileArguments(
            action: "write", path: "/tmp/map.txt", content: content,
            startLine: nil, lineCount: nil, depth: nil
        )

        for _ in 1..<VMFileTool.maximumUnchangedWrites {
            let output = try await tool.call(arguments: arguments)
            #expect(output.contains("nothing was written"))
        }
        await #expect(throws: VMFileToolError.self) {
            _ = try await tool.call(arguments: arguments)
        }
        #expect(await runtime.requests.allSatisfy { $0.stdin == nil })
    }

    @Test("VM tool calls of one session never overlap and run in arrival order")
    func toolCallGateSerializesCalls() async throws {
        let context = Self.context(runtime: RecordingRuntime())
        let log = Mutex<[String]>([])

        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<4 {
                group.addTask {
                    try await context.serialized {
                        log.withLock { $0.append("start \(index)") }
                        try await Task.sleep(for: .milliseconds(20))
                        log.withLock { $0.append("end \(index)") }
                    }
                }
                // Lets each call reach the gate before the next one starts.
                try await Task.sleep(for: .milliseconds(5))
            }
            try await group.waitForAll()
        }

        let events = log.withLock { $0 }
        #expect(events == (0..<4).flatMap { ["start \($0)", "end \($0)"] })
    }

    @Test("A queued VM tool call that is cancelled leaves the queue without running")
    func toolCallGateDropsCancelledWaiters() async throws {
        let context = Self.context(runtime: RecordingRuntime())
        let ran = Mutex(false)

        let holder = Task {
            try await context.serialized { try await Task.sleep(for: .milliseconds(100)) }
        }
        try await Task.sleep(for: .milliseconds(10))
        let queued = Task {
            try await context.serialized { ran.withLock { $0 = true } }
        }
        try await Task.sleep(for: .milliseconds(10))
        queued.cancel()

        await #expect(throws: CancellationError.self) { try await queued.value }
        try await holder.value
        #expect(ran.withLock { $0 } == false)
        // The gate is free again after the holder and the cancelled waiter.
        try await context.serialized { }
    }

    @Test("read reports the file fingerprint computed in the VM")
    func vmFileReadReportsFingerprint() async throws {
        let runtime = RecordingRuntime(stdout: "     1  hello\n__TOTAL_LINES__ 1\n__SHA256__ 0123456789ab\n")
        let tool = VMFileTool(context: Self.context(runtime: runtime))

        let output = try await tool.call(arguments: VMFileArguments(
            action: "read", path: "a.txt", content: nil,
            startLine: nil, lineCount: nil, depth: nil
        ))

        #expect(output.contains("lines 1–1 of 1. fingerprint 0123456789ab"))
        #expect(!output.contains("__SHA256__"))
        let request = try #require(await runtime.requests.first)
        #expect(request.script.contains("sha256sum"))
    }

    @Test("Guest paths resolve from the session directory and IDs are sanitized")
    func guestPathResolution() {
        let context = Self.context(runtime: RecordingRuntime())
        #expect(context.guestPath(nil) == "/home/cowork/sessions/session-1")
        #expect(context.guestPath("site/index.html") == "/home/cowork/sessions/session-1/site/index.html")
        #expect(context.guestPath("/out/report.pdf") == "/out/report.pdf")
        #expect(context.guestPath("~/notes.md") == "/home/cowork/notes.md")

        let hostile = CoworkSessionContext(
            runtime: RecordingRuntime(),
            configuration: CoworkVMConfiguration(outbox: URL(fileURLWithPath: "/tmp/outbox")),
            sessionID: "../../etc;rm"
        )
        #expect(hostile.sessionDirectory == "/home/cowork/sessions/etcrm")
        #expect(CoworkShell.quote("it's") == "'it'\\''s'")
    }

    @Test("Long output keeps its beginning and end and states what was omitted")
    func outputTruncation() {
        let long = String(repeating: "a", count: 5_000) + String(repeating: "z", count: 10_000)
        let text = CoworkOutputFormatter.truncate(long)
        #expect(text.hasPrefix(String(repeating: "a", count: CoworkOutputFormatter.headCharacters)))
        #expect(text.hasSuffix(String(repeating: "z", count: CoworkOutputFormatter.tailCharacters)))
        #expect(text.contains("6000 characters omitted"))

        var timedOut = CoworkExecResult()
        timedOut.timedOut = true
        #expect(CoworkOutputFormatter.render(timedOut).hasPrefix("Timed out"))
    }

    // MARK: Helpers

    static func context(
        runtime: RecordingRuntime,
        sessionID: String = "session-1"
    ) -> CoworkSessionContext {
        CoworkSessionContext(
            runtime: runtime,
            configuration: CoworkVMConfiguration(outbox: URL(fileURLWithPath: "/tmp/cowork-outbox")),
            sessionID: sessionID
        )
    }
}

/// Records requests and replies with a fixed successful result.
actor RecordingRuntime: CoworkVMRuntime {
    private let stdout: String
    private(set) var requests: [CoworkExecRequest] = []
    private(set) var startCount = 0
    private var running: CoworkVMConfiguration?

    init(stdout: String = "") {
        self.stdout = stdout
    }

    func start(_ configuration: CoworkVMConfiguration) async throws {
        startCount += 1
        running = configuration
    }

    func exec(_ request: CoworkExecRequest) async throws -> AsyncThrowingStream<CoworkExecEvent, any Error> {
        requests.append(try request.validated())
        let output = stdout
        return AsyncThrowingStream { continuation in
            if !output.isEmpty { continuation.yield(.stdout(Data(output.utf8))) }
            continuation.yield(.exited(0))
            continuation.finish()
        }
    }

    func stop() async throws { running = nil }
    func reset() async throws { running = nil }
    func state() async -> CoworkVMState { running.map(CoworkVMState.running) ?? .stopped }
}
