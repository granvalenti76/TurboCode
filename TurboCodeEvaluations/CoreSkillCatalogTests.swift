import Foundation
import Testing
@testable import TurboCode

@MainActor
@Suite("Core skills")
struct CoreSkillCatalogTests {
    @Test("plan and tasks ship with the app, small and self-contained")
    func coreSkillsAreBundled() throws {
        let skills = CoreSkillCatalog.skills()
        #expect(skills.map(\.name) == [CoreSkillCatalog.planSkillName, CoreSkillCatalog.tasksSkillName])
        for skill in skills {
            #expect(!skill.description.isEmpty)
            // Loaded into sessions with as little as 32K of context.
            #expect(skill.prompt.utf8.count < 4_000, "\(skill.name)")
        }
        let tasks = try #require(skills.last)
        #expect(tasks.prompt.contains("task_list"))
        #expect(tasks.prompt.contains("Done means done"))
        #expect(tasks.prompt.contains("Do not hide work"))
        #expect(tasks.prompt.contains("Reassess before the next step"))
    }

    @Test("Studio offers the core skills next to its own; Coding gets them through the session catalog")
    func coreSkillsReachBothDomains() {
        let studio = Set(StudioSkillCatalog.skills(for: .cowork).map(\.name))
        #expect(studio.isSuperset(of: [CoreSkillCatalog.planSkillName, CoreSkillCatalog.tasksSkillName]))
        let coding = Set(CoreSkillCatalog.adding(to: []).map(\.name))
        #expect(coding == [CoreSkillCatalog.planSkillName, CoreSkillCatalog.tasksSkillName])
        let locked = DynamicProfileRuntimeSelection.lockedStudioSkillNames(bundled: StudioSkillCatalog.skills(for: .cowork))
        #expect(locked.isSuperset(of: [CoreSkillCatalog.planSkillName, CoreSkillCatalog.tasksSkillName]))
    }

    @Test("A user skill named like a core skill replaces it")
    func userSkillReplacesCoreSkill() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("core-skill-\(UUID().uuidString).md")
        try "---\nname: plan\ndescription: \"Mine.\"\n---\nMy own planning.".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        let mine = try TurboCodeSkillDefinition(contentsOf: url)

        let catalog = CoreSkillCatalog.adding(to: [mine])
        #expect(catalog.filter { $0.name == "plan" }.map(\.description) == ["Mine."])
        #expect(catalog.contains { $0.name == "tasks" })
    }

    @Test("task_list is in every conversational session, custom profiles included; never for workers")
    func taskListIsMandatory() {
        let context = ToolAccessContext(hasWorkspace: true, hasSkills: true, hasDelegateModel: true, repositoryMapDetail: nil)
        for profile in [ModelRuntimeProfile.standalone, .orchestrator, .microtask] {
            let custom = ModelToolCatalog.plan(profile: profile, tier: .standard, context: context, selectedIDs: [.readFile])
            #expect(custom.registeredIDs.contains(.taskList), "\(profile)")
        }
        let worker = ModelToolCatalog.plan(profile: .delegate, tier: .standard, context: context, selectedIDs: [.readFile])
        #expect(!worker.registeredIDs.contains(.taskList))
    }

    @Test("The prompt tells the model when to load tasks and plan, only when task_list is there")
    func promptNamesTheMoment() {
        func prompt(tools: [ToolCapabilityID]) -> String {
            TurboCodeSystemPromptBuilder.build(TurboCodeSystemPromptContext(
                role: .standalone,
                backend: .llamaServer,
                workspaceRoot: "/tmp/project",
                agentTuning: .default,
                toolIDs: tools,
                toolNames: tools.map(\.runtimeName),
                availableSkills: CoreSkillCatalog.skills(),
                workspaceInstructions: nil
            ))
        }
        let with = prompt(tools: [.loadSkill, .taskList])
        #expect(with.contains("Using task_list is mandatory for any operation"))
        // One criterion only: no competing threshold next to the mandate.
        #expect(!with.contains("more than one action"))
        #expect(with.contains("not by how short the request sounds"))
        // Purpose, not a catalogue of cases: the split rules live in the skill.
        #expect(!with.contains("analysis or investigation"))
        #expect(with.contains("Load the tasks skill for how to split and track the work, and the plan skill first"))
        // One rule only: the vague catalog line is gone.
        #expect(!with.contains("several steps"))
        #expect(!prompt(tools: [.loadSkill]).contains("Task list:"))
        // Without load_skill the threshold stays, the skill clause goes.
        let bare = prompt(tools: [.taskList])
        #expect(bare.contains("mandatory for any operation"))
        #expect(!bare.contains("tasks skill"))
    }
}
