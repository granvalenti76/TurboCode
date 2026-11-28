import Foundation
import Testing
@testable import TurboCode

@Suite("Task list")
struct TaskListTests {
    // MARK: Tool state

    @Test("Set shows the steps and update marks them in order")
    func setThenUpdateTracksProgress() async throws {
        let state = TaskListState()
        let created = try await state.apply(Self.set("Move house", ["Book van", "Pack boxes", "Ask friends"])).get()
        #expect(created.title == "Move house")
        #expect(created.steps.map(\.state) == [.pending, .pending, .pending])

        _ = try await state.apply(Self.update(1, "active")).get()
        let first = try await state.apply(Self.update(1, "done")).get()
        let second = try await state.apply(Self.update(2, "active")).get()

        #expect(first.id == created.id)
        #expect(second.id == created.id)
        #expect(second.steps.map(\.state) == [.done, .active, .pending])
        #expect(second.completedCount == 1)
    }

    @Test("A new set keeps the state of unchanged steps and the same widget")
    func resetKeepsProgressWhenAddingWork() async throws {
        let state = TaskListState()
        let first = try await state.apply(Self.set("Fix", ["Find cause", "Fix it"])).get()
        _ = try await state.apply(Self.update(1, "done")).get()
        let grown = try await state.apply(Self.set("Fix", ["Find cause", "Update the parser", "Fix it"])).get()
        #expect(grown.id == first.id)
        #expect(grown.steps.map(\.state) == [.done, .pending, .pending])
        let other = try await state.apply(Self.set("Trip", ["Book train"])).get()
        #expect(other.id != first.id)
    }

    @Test("Only one step is active; an abandoned active step goes back to pending")
    func startingAStepClearsTheOtherActiveOne() async throws {
        let state = TaskListState()
        _ = try await state.apply(Self.set("Plan", ["A", "B"])).get()
        _ = try await state.apply(Self.update(1, "active")).get()
        let list = try await state.apply(Self.update(2, "active")).get()
        #expect(list.steps.map(\.state) == [.pending, .active])
    }

    @Test("Invalid calls return guidance instead of changing the list")
    func invalidCallsAreRejected() async {
        let state = TaskListState()
        #expect(Self.message(await state.apply(Self.update(1, "done")))?.contains("set first") == true)
        #expect(Self.message(await state.apply(Self.set("Empty", ["  "])))?.contains("at least one") == true)
        let tooMany = (1...9).map { "Step \($0)" }
        #expect(Self.message(await state.apply(Self.set("Big", tooMany)))?.contains("at most 8") == true)
        _ = await state.apply(Self.set("Plan", ["A"]))
        #expect(Self.message(await state.apply(Self.update(2, "done")))?.contains("from 1 to 1") == true)
        #expect(Self.message(await state.apply(Self.update(1, "pending")))?.contains("active or done") == true)
        #expect(Self.message(await state.apply(TaskListArguments(action: "clear")))?.contains("set or update") == true)
        #expect(await state.current?.steps.first?.state == .pending)
    }

    @Test("The model sees a compact text form of the list")
    func summaryMarksEachState() {
        let list = TaskListBlock(title: "Trip", steps: [
            .init(title: "Book train", state: .done),
            .init(title: "Pack", state: .active),
            .init(title: "Leave")
        ])
        #expect(list.summary == "Task list \"Trip\" (1 of 3 done):\n[x] 1. Book train\n[>] 2. Pack\n[ ] 3. Leave")
    }

    @Test("The tool reply points at the current or next step without enforcing it")
    func replyRemindsWhereTheWorkStands() async throws {
        let state = TaskListState()
        let created = try await state.apply(Self.set("Plan", ["A", "B"])).get()
        #expect(TaskListTool.reply(for: created).hasSuffix("Next: 1. A. Mark it active when you start."))
        // Marking a pending step done is accepted: a reminder, not a gate.
        let skipped = try await state.apply(Self.update(2, "done")).get()
        #expect(skipped.steps.map(\.state) == [.pending, .done])
        let active = try await state.apply(Self.update(1, "active")).get()
        #expect(TaskListTool.reply(for: active).hasSuffix("Now: 1. A. Mark it done when it ends."))
        let finished = try await state.apply(Self.update(1, "done")).get()
        #expect(TaskListTool.reply(for: finished).hasSuffix("All steps are done."))
    }

    @Test("The prompt asks to pace the list only when task_list is registered")
    func promptGovernsPacing() {
        func prompt(_ tools: [ToolCapabilityID]) -> String {
            TurboCodeSystemPromptBuilder.build(TurboCodeSystemPromptContext(
                role: .standalone,
                backend: .llamaServer,
                workspaceRoot: "/tmp/project",
                agentTuning: .default,
                toolIDs: tools,
                toolNames: tools.map(\.runtimeName),
                availableSkills: [],
                workspaceInstructions: nil
            ))
        }
        #expect(prompt([.taskList]).contains("keep them current as you go"))
        #expect(!prompt([.readFile]).contains("Task list:"))
    }

    @Test("The task rule opens with the mandate right after Identity and survives a custom prompt")
    func taskRuleIsEarlyAndMandatory() {
        func sections(_ document: SystemPromptDocument) -> [(area: SystemPromptArea, text: String)] {
            TurboCodeSystemPromptBuilder.sections(TurboCodeSystemPromptContext(
                role: .standalone,
                backend: .llamaServer,
                workspaceRoot: "/tmp/project",
                agentTuning: .default,
                toolIDs: [.taskList],
                toolNames: ["task_list"],
                availableSkills: [],
                workspaceInstructions: nil,
                promptDocument: document
            ))
        }
        let standard = sections(.turboCodeDefault)
        let index = standard.firstIndex { $0.text.hasPrefix("Task list:") }
        #expect(index != nil)
        #expect(index.map { standard[$0].area } == .taskList)
        #expect(index.map { standard[$0 - 1].area } == .identity)
        #expect(index.map { standard[$0].text.contains("\nUsing task_list is mandatory for any operation") } == true)

        var custom = SystemPromptDocument()
        custom.setBlocks([SystemPromptBlock(title: "Mine", text: "Work my way.")], for: .workingMethod)
        let overridden = sections(custom)
        #expect(overridden.contains { $0.area == .taskList && $0.text.hasPrefix("Task list:") })
        custom.setBlocks([SystemPromptBlock(title: "Me", text: "You are Pallando.")], for: .identity)
        #expect(sections(custom).contains { $0.text.contains("Using task_list is mandatory") })
        #expect(SystemPromptArea.taskList.isManaged)
    }

    // MARK: Timeline and persistence

    @Test("Updates replace the drawn list in place instead of adding a widget")
    @MainActor
    func timelineUpdatesTheSameBlock() {
        let store = ChatTimelineStore()
        var list = TaskListBlock(title: "Plan", steps: [.init(title: "A"), .init(title: "B")])
        store.presentTaskList(list)
        list.steps[0].state = .done
        store.presentTaskList(list)
        store.presentTaskList(TaskListBlock(title: "Next", steps: [.init(title: "C")]))

        let lists = store.blocks.compactMap(\.taskList)
        #expect(store.blocks.filter { $0.kind == .taskList }.count == 2)
        #expect(lists.first?.steps.first?.state == .done)
        #expect(lists.last?.title == "Next")
    }

    @Test("A task list survives saving and reloading the session")
    func taskListPersists() async throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TaskListTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let repository = DiskConversationRepository(directoryURL: directoryURL)
        var block = ChatBlock(kind: .taskList, text: "")
        block.taskList = TaskListBlock(title: "Plan", steps: [.init(title: "A", state: .done), .init(title: "B")])
        try await repository.save(ConversationSnapshot(
            conversation: Conversation(id: "task-list", title: "Task list"),
            modelBackend: ModelBackend.foundationApple.rawValue,
            blocks: [ChatBlock(kind: .user, text: "Do it"), block],
            transcript: nil
        ))

        let loaded = try #require(try await repository.load(id: "task-list"))
        #expect(loaded.blocks.last?.kind == .taskList)
        #expect(loaded.blocks.last?.taskList == block.taskList)
    }

    @Test("Blocks saved before task lists still decode")
    func legacyBlockDecodes() throws {
        let json = Data(#"{"id":"b","kind":"assistant","text":"Hi","createdAt":0}"#.utf8)
        let block = try JSONDecoder().decode(StoredBlock.self, from: json)
        #expect(block.taskList == nil)
    }

    // MARK: Availability

    @Test("Coding and Studio sessions get task_list, on-device included; workers do not")
    func availabilityFollowsTheSessionKind() {
        let context = ToolAccessContext(hasWorkspace: true, hasSkills: true, hasDelegateModel: true, repositoryMapDetail: nil)
        for profile in [ModelRuntimeProfile.standalone, .orchestrator] {
            #expect(ModelToolCatalog.plan(profile: profile, tier: .standard, context: context).registeredIDs.contains(.taskList))
        }
        #expect(!ModelToolCatalog.plan(profile: .delegate, tier: .standard, context: context).registeredIDs.contains(.taskList))
        #expect(ModelToolCatalog.plan(profile: .microtask, tier: .onDevice, context: context).registeredIDs.contains(.taskList))
        #expect(ModelToolCatalog.coworkPlan(tier: .standard, context: context).registeredIDs.contains(.taskList))
        #expect(ModelToolCatalog.studioRequiredToolIDs.contains(.taskList))
    }

    @Test("A default Coding session actually registers task_list")
    @MainActor
    func defaultCodingSessionDefinesTheTool() throws {
        let session = ModelSessionFactory.makeSession(
            configuration: ModelSessionConfiguration(
                backend: .llamaServer,
                activeRemoteModel: .fallbackLlama,
                delegateRemoteModel: .fallbackLlama,
                orchestratorMode: .standalone,
                workspaceRoot: FileManager.default.temporaryDirectory.path,
                agentTuning: .default,
                availableSkills: [],
                documentationStore: .live,
                activeDynamicProfile: nil,
                reasoningEffort: nil,
                delegateReasoningEffort: nil,
                activeTemperature: nil,
                delegateTemperature: nil,
                delegateToolIDs: nil,
                dropsCompletedToolCalls: false,
                workspaceInstructions: nil
            ),
            history: [],
            events: ModelSessionEvents(
                toolStarted: { _, _, _ in },
                toolFinished: { _, _, _, _ in },
                delegationChanged: { _ in }
            )
        )
        let entry = try #require(session.transcript.first)
        guard case .instructions(let instructions) = entry else {
            Issue.record("Expected session instructions")
            return
        }
        #expect(instructions.toolDefinitions.map(\.name).contains("task_list"))
    }

    // MARK: Helpers

    private static func set(_ title: String, _ steps: [String]) -> TaskListArguments {
        TaskListArguments(action: "set", title: title, steps: steps)
    }

    private static func update(_ step: Int, _ state: String) -> TaskListArguments {
        TaskListArguments(action: "update", step: step, state: state)
    }

    private static func message(_ result: Result<TaskListBlock, TaskListFailure>) -> String? {
        if case .failure(let failure) = result { return failure.message }
        return nil
    }
}
