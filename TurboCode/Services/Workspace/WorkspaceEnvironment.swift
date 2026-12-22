import Foundation

/// What the inspector's Environment section says about `AGENTS.md`.
///
/// `unusable` is kept apart from `missing` on purpose: the loader returns
/// nothing for both, but offering to create a file that already exists would
/// invite overwriting the user's instructions.
nonisolated enum WorkspaceInstructionsStatus: Equatable, Sendable {
    case missing
    case loaded(WorkspaceInstructions)
    /// Present but never sent to a model: empty, too large, not UTF-8, or a
    /// link that leaves the workspace.
    case unusable

    static func read(workspaceRoot: String) -> WorkspaceInstructionsStatus {
        if let instructions = WorkspaceInstructionsLoader.load(from: workspaceRoot) {
            return .loaded(instructions)
        }
        let path = URL(fileURLWithPath: workspaceRoot)
            .appendingPathComponent(WorkspaceInstructionsLoader.fileName)
            .path
        // `attributesOfItem` does not follow links, so a broken one counts too.
        return (try? FileManager.default.attributesOfItem(atPath: path)) == nil
            ? .missing
            : .unusable
    }
}

nonisolated enum WorkspaceEnvironment {
    /// The draft offered by Create. The user sends it, so the new file goes
    /// through the same tools and review receipt as any other edit.
    static let createInstructionsPrompt = """
    Create an AGENTS.md file at the root of this workspace. First inspect the \
    project, then write concise instructions for coding agents: what the \
    project is, its layout, how to build and test it, and the conventions to \
    follow. State only what you verified in the files.
    """

    /// Adds the request without discarding text already in the composer.
    static func draft(addingCreateRequestTo existing: String) -> String {
        if existing.contains(createInstructionsPrompt) { return existing }
        let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            ? createInstructionsPrompt
            : "\(trimmed)\n\n\(createInstructionsPrompt)"
    }
}
