import Foundation

/// Finds which uncommitted files a chat edited, for "This chat" in the
/// inspector.
///
/// The evidence is the edit receipts in the timeline, so only the edit tools
/// count. A file changed by a shell command has no receipt and appears only
/// among all uncommitted files: guessing its author from timestamps would
/// sometimes blame the wrong chat.
nonisolated enum ChatEditedFiles {
    /// Absolute paths edited on the Mac by the applied receipts in `blocks`.
    /// An undone, rejected or failed edit left nothing behind, and a Studio
    /// edit happened inside the VM.
    static func paths(in blocks: [ChatBlock]) -> Set<String> {
        var paths: Set<String> = []
        for block in blocks {
            guard let patch = block.diffPatch,
                  patch.status == .applied,
                  !patch.isCoworkVM else { continue }
            let root = URL(fileURLWithPath: patch.workspaceRoot, isDirectory: true)
            for file in patch.files {
                paths.insert(normalized(root.appendingPathComponent(file.path)))
            }
        }
        return paths
    }

    /// Whether the Git path `gitPath` is one of the `edited` absolute paths.
    ///
    /// Git reports tracked files relative to the repository and untracked ones
    /// relative to the workspace. The two differ when the workspace is a folder
    /// inside the repository, so both readings are tried.
    static func contains(
        _ gitPath: String,
        in edited: Set<String>,
        workspaceRoot: String
    ) -> Bool {
        guard !edited.isEmpty, !workspaceRoot.isEmpty else { return false }
        let root = URL(fileURLWithPath: workspaceRoot, isDirectory: true)
        if edited.contains(normalized(root.appendingPathComponent(gitPath))) { return true }

        // Walk up only through folders the Git path names itself: for
        // `app/Sources/A.swift` in the workspace `/repo/app`, the repository
        // is the folder that makes the path start with the workspace.
        let rootComponents = URL(fileURLWithPath: normalized(root)).pathComponents
        let pathComponents = gitPath.split(separator: "/").map(String.init)
        for count in stride(from: min(rootComponents.count, pathComponents.count) - 1, to: 0, by: -1)
        where Array(rootComponents.suffix(count)) == Array(pathComponents.prefix(count)) {
            let repository = rootComponents.dropLast(count)
            let path = NSString.path(withComponents: Array(repository) + pathComponents)
            if edited.contains(path) { return true }
        }
        return false
    }

    /// Receipts store the resolved root, while the workspace keeps the path the
    /// user picked, which may go through a symbolic link such as `/tmp`.
    private static func normalized(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
