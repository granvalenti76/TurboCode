import Foundation

/// The commits offered under the latest receipt. Each one is a request for the
/// composer: the user reads it, changes it and sends it, so the commit goes
/// through the model's tools and their approvals like any other work.
nonisolated struct CommitRequest: Equatable, Sendable, Identifiable {
    let title: String
    let prompt: String
    var id: String { title }

    /// - Parameters:
    ///   - chatFiles: Uncommitted files this chat edited.
    ///   - allFiles: Every uncommitted file, those of the chat included.
    static func offers(chatFiles: [String], allFiles: [String]) -> [CommitRequest] {
        guard !chatFiles.isEmpty else { return [] }
        let name = chatFiles.count == 1
            ? (chatFiles[0] as NSString).lastPathComponent
            : "\(chatFiles.count) files from this chat"
        let ofChat = CommitRequest(
            title: "Commit \(name)…",
            prompt: """
            Commit only \(chatFiles.count == 1 ? "this file" : "these files"): \
            \(chatFiles.map { "`\($0)`" }.joined(separator: ", ")). Read the diff \
            first and write a message that says what changed and why. Leave every \
            other change as it is, and do not push.
            """
        )
        guard allFiles.count > chatFiles.count else { return [ofChat] }
        let ofAll = CommitRequest(
            title: "Commit all \(allFiles.count) files…",
            prompt: """
            Commit all \(allFiles.count) uncommitted files. Read the diff first. If \
            some look like build products, secrets, or unrelated work, tell me \
            before committing. Write a message that says what changed and why, and \
            do not push.
            """
        )
        return [ofChat, ofAll]
    }

    /// Adds the request to the text in the composer. Another offered request
    /// already there is replaced: the two contradict each other.
    func draft(addingTo existing: String, replacing offers: [CommitRequest]) -> String {
        let kept = offers
            .reduce(existing) { $0.replacingOccurrences(of: $1.prompt, with: "") }
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return kept.isEmpty ? prompt : "\(kept)\n\n\(prompt)"
    }
}
