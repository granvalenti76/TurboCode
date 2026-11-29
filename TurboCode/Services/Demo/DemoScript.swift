import Foundation

/// A scripted session replayed by `DemoSessionPlayer` for marketing
/// recordings. A real local-model session on a medium project can take half an
/// hour; a script reproduces the same timeline widgets in about a minute,
/// without a provider, tools, or workspace access.
///
/// Scripts are values only: they never touch the filesystem, and every path
/// they mention lives under a fictional workspace root so that a stray click
/// on a receipt (Undo, Review) cannot reach the user's real files.
nonisolated struct DemoScript: Identifiable, Sendable {
    let id: String
    /// Shown in the Developer ▸ Demo Sessions menu and used as the thread title.
    let title: String
    /// Fictional root shared by every diff, listing, and Git receipt.
    let workspaceRoot: String
    let steps: [DemoStep]
    /// `.cowork` replays into a new Studio session: edit receipts are marked
    /// as VM changes (display-only, no Undo) and artifacts can be shown.
    var domain: SessionDomain = .coding
}

/// One beat of a scripted session. Durations are in seconds and are scaled by
/// `DemoPacing` so a whole script can be sped up without editing it.
nonisolated enum DemoStep: Sendable {
    /// Starts a new turn with the user's prompt, as if typed in the composer.
    case user(String)
    /// Streams model thinking, then keeps it as a collapsed reasoning block.
    case reasoning(String)
    /// Streams one assistant paragraph and closes it as a timeline block.
    case assistant(String)
    /// Shows the live tool indicator for `seconds`. `name` is the runtime tool
    /// name so the indicator picks the same icon as a real call.
    case tool(name: String, summary: String, seconds: Double)
    /// Draws or updates the task list widget. Steps before `completed` are
    /// done, the one at `completed` is active, the rest are pending.
    case taskList(title: String, steps: [String], completed: Int)
    /// Shows a workspace listing widget for `path` under the demo root.
    case listing(path: String, entries: [DemoListingEntry])
    /// Shows an edit receipt that runs briefly and then reports applied.
    case edit([DemoFileEdit])
    case gitStatus(branch: String, files: [GitStatusFileChange])
    case gitCommit(message: String, branch: String)
    /// Studio only: shows a `vm_file` creation receipt for `/out/<path>` and
    /// asks the host to place `contents` in the session outbox, so the
    /// Artifacts inspector has a real file to preview.
    case artifact(path: String, contents: String)
    /// Studio only: opens the Artifacts inspector on the artifact at `path`.
    case showArtifact(path: String)
    case pause(Double)
}

/// Side effects a script may ask for beyond the timeline. The player stays
/// presentation-only; `ChatStore` supplies these for Studio demos and tests
/// leave them as no-ops.
@MainActor
struct DemoEffects {
    var writeArtifact: (_ path: String, _ contents: String) async -> Void = { _, _ in }
    var showArtifact: (_ path: String) async -> Void = { _ in }
}

nonisolated struct DemoListingEntry: Sendable {
    let name: String
    let isDirectory: Bool
    let sizeBytes: Int?

    static func directory(_ name: String) -> DemoListingEntry {
        DemoListingEntry(name: name, isDirectory: true, sizeBytes: nil)
    }

    static func file(_ name: String, bytes: Int) -> DemoListingEntry {
        DemoListingEntry(name: name, isDirectory: false, sizeBytes: bytes)
    }
}

/// Before/after text for one file. `original == nil` means a new file. The
/// player derives line counts and a compact patch from the two texts, so the
/// widget numbers always match what the review sheet shows.
nonisolated struct DemoFileEdit: Sendable {
    let path: String
    let original: String?
    let modified: String
}

/// Playback speed for a script. `scale` multiplies every pause and tool
/// duration; `wordsPerSecond` sets the streaming speed of prose.
nonisolated struct DemoPacing: Sendable {
    var scale: Double
    var wordsPerSecond: Double

    static let recording = DemoPacing(scale: 1, wordsPerSecond: 38)
    /// Used by tests: no waiting, prose arrives in one chunk.
    static let instant = DemoPacing(scale: 0, wordsPerSecond: .infinity)
}
