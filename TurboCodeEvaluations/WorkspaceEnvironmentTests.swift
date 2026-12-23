import Foundation
import Testing
@testable import TurboCode

@Suite("Inspector environment")
struct WorkspaceEnvironmentTests {
    @Test("A missing AGENTS.md is told apart from one that cannot be loaded")
    func instructionsStatus() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("AGENTS.md")

        #expect(WorkspaceInstructionsStatus.read(workspaceRoot: root.path) == .missing)

        try "  \n".write(to: file, atomically: true, encoding: .utf8)
        #expect(WorkspaceInstructionsStatus.read(workspaceRoot: root.path) == .unusable)

        try "Run the tests.".write(to: file, atomically: true, encoding: .utf8)
        let loaded = try #require(WorkspaceInstructionsLoader.load(from: root.path))
        #expect(WorkspaceInstructionsStatus.read(workspaceRoot: root.path) == .loaded(loaded))
    }

    @Test("The inspector opens at its minimum and never leaves its limits")
    func inspectorWidth() {
        #expect(InspectorWidth.clamped(300, available: 2_000) == 300)
        #expect(InspectorWidth.clamped(900, available: 2_000) == 720)
        #expect(InspectorWidth.clamped(700, available: 500) == 500)
        #expect(InspectorWidth.clamped(500, available: 100) == 300)
    }

    @Test("Create keeps the current draft and is added only once")
    func createRequestDraft() {
        let draft = WorkspaceEnvironment.draft(addingCreateRequestTo: "Also use tabs.")
        #expect(draft.hasPrefix("Also use tabs.\n\n"))
        #expect(draft.hasSuffix(WorkspaceEnvironment.createInstructionsPrompt))
        #expect(WorkspaceEnvironment.draft(addingCreateRequestTo: draft) == draft)
    }
}
