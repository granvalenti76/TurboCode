import Foundation
import Testing
@testable import TurboCode

@Suite("Files edited by a chat")
struct ChatEditedFilesTests {
    private let root = "/Users/someone/project"

    @Test("Only applied edits on the Mac count")
    func onlyAppliedEditsCount() {
        let paths = ChatEditedFiles.paths(in: [
            edit("applied.swift", .applied),
            edit("undone.swift", .undone),
            edit("failed.swift", .failed),
            edit("rejected.swift", .rejected),
            edit("vm.html", .applied, location: .coworkVM),
            ChatBlock(kind: .user, text: "Edit the file")
        ])
        #expect(paths == ["\(root)/applied.swift"])
    }

    @Test("A Git path matches the file the chat edited, not a namesake")
    func matchesTheExactFile() {
        let edited = ChatEditedFiles.paths(in: [edit("Sources/main.swift", .applied)])
        #expect(contains("Sources/main.swift", edited, root))
        #expect(!contains("main.swift", edited, root))
        #expect(!contains("Tests/Sources/main.swift", edited, root))
    }

    @Test("A workspace inside the repository matches repository paths")
    func matchesInsideASubfolder() {
        let edited = ChatEditedFiles.paths(in: [edit("Sources/main.swift", .applied)])
        // The repository is /Users/someone, the workspace its project folder.
        #expect(contains("project/Sources/main.swift", edited, root))
        #expect(!contains("other/Sources/main.swift", edited, root))
    }

    @Test("Without edits nothing belongs to the chat")
    func emptyChat() {
        #expect(!contains("main.swift", [], root))
        #expect(!contains("main.swift", ["/main.swift"], ""))
    }

    private func contains(_ path: String, _ edited: Set<String>, _ root: String) -> Bool {
        ChatEditedFiles.contains(path, in: edited, workspaceRoot: root)
    }

    private func edit(
        _ path: String,
        _ status: DiffPatchStatus,
        location: DiffPatchLocation? = nil
    ) -> ChatBlock {
        ChatBlock(
            kind: .diffPatch,
            text: "",
            diffPatch: DiffPatchBlock(
                workspaceRoot: root,
                patch: "",
                patches: nil,
                files: [DiffPatchFileChange(path: path, additions: 1, deletions: 0)],
                reviewFiles: nil,
                status: status,
                errorMessage: nil,
                location: location
            )
        )
    }
}
