import Foundation
import Observation

/// Replays a `DemoScript` into the live timeline so a session can be screen
/// recorded at a controlled pace.
///
/// The player writes only to the two presentation stores the real runtime
/// also feeds (`ChatTimelineStore` and `ToolInteractionStore`). It never
/// starts a provider turn, runs a tool, or reads the workspace, which keeps a
/// demo unable to change anything outside the transcript. `ChatStore` folds
/// `isPlaying` into `busy` so the composer and activity indicator behave as
/// they do during a real turn.
@MainActor
@Observable
final class DemoSessionPlayer {
    private(set) var isPlaying = false

    @ObservationIgnored private let timeline: ChatTimelineStore
    @ObservationIgnored private let tools: ToolInteractionStore
    @ObservationIgnored private var playback: Task<Void, Never>?

    init(timeline: ChatTimelineStore, tools: ToolInteractionStore) {
        self.timeline = timeline
        self.tools = tools
    }

    /// Plays `script` to the end, or until `stop()` cancels it. `model` is the
    /// label stamped on assistant blocks; callers pass the composer's current
    /// model so the demo never hardcodes a model name.
    func play(
        _ script: DemoScript,
        model: String,
        pacing: DemoPacing = .recording,
        effects: DemoEffects = DemoEffects()
    ) async {
        stop()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var run = DemoRun(script: script, model: model, pacing: pacing, effects: effects)
            await self.perform(&run)
        }
        playback = task
        isPlaying = true
        await task.value
        // A newer play() may have replaced this task while it unwound.
        if playback == task {
            playback = nil
            isPlaying = false
        }
    }

    /// Cancels playback. Wired to the composer's Stop button through
    /// `ChatStore.interrupt()`, so recording can be aborted the usual way.
    func stop() {
        playback?.cancel()
        playback = nil
        isPlaying = false
    }

    // MARK: - Playback

    /// Mutable state of one playback: the open assistant placeholder and
    /// stable ids for widgets that update in place.
    private struct DemoRun {
        let script: DemoScript
        let model: String
        let pacing: DemoPacing
        let effects: DemoEffects
        var placeholderID: String?
        var taskListIDs: [String: String] = [:]
        var counter = 0

        mutating func nextID(_ prefix: String) -> String {
            counter += 1
            return "demo-\(prefix)-\(counter)-\(UUID().uuidString.prefix(8))"
        }
    }

    private func perform(_ run: inout DemoRun) async {
        for step in run.script.steps {
            guard !Task.isCancelled else { break }
            await apply(step, in: &run)
        }
        closeTurn(&run)
        tools.clearActivities()
        timeline.liveAssistant = ""
        timeline.liveReasoning = ""
    }

    private func apply(_ step: DemoStep, in run: inout DemoRun) async {
        switch step {
        case .user(let text):
            closeTurn(&run)
            let id = run.nextID("reply")
            timeline.beginResponse(displayText: text, placeholderID: id, model: run.model)
            run.placeholderID = id
            await wait(0.9, run.pacing)

        case .reasoning(let text):
            ensureTurn(&run)
            await stream(text, pacing: run.pacing) { self.timeline.liveReasoning = $0 }
            timeline.liveReasoning = ""
            timeline.presentReasoning(text, model: run.model)
            await wait(0.4, run.pacing)

        case .assistant(let text):
            ensureTurn(&run)
            await stream(text, pacing: run.pacing) { self.timeline.liveAssistant = $0 }
            if let id = run.placeholderID {
                timeline.finalizeResponse(
                    placeholderID: id,
                    assistantBlock: ChatBlock(kind: .assistant, text: text, model: run.model)
                )
                timeline.finishResponse(placeholderID: id)
            }
            run.placeholderID = nil
            await wait(0.5, run.pacing)

        case .tool(let name, let summary, let seconds):
            ensureTurn(&run)
            let id = run.nextID("tool")
            tools.beginActivity(id: id, toolName: name, summary: summary)
            await wait(seconds, run.pacing)
            tools.endActivity(id: id)
            await wait(0.3, run.pacing)

        case .taskList(let title, let steps, let completed):
            ensureTurn(&run)
            let id = run.taskListIDs[title] ?? run.nextID("tasks")
            run.taskListIDs[title] = id
            timeline.presentTaskList(Self.taskList(id: id, title: title, steps: steps, completed: completed))
            await wait(0.6, run.pacing)

        case .listing(let path, let entries):
            ensureTurn(&run)
            timeline.presentWorkspaceListing(
                Self.listing(id: run.nextID("listing"), path: path, entries: entries, root: run.script.workspaceRoot)
            )
            await wait(0.8, run.pacing)

        case .edit(let edits):
            ensureTurn(&run)
            await presentEdit(edits, in: &run)

        case .artifact(let path, let contents):
            ensureTurn(&run)
            await run.effects.writeArtifact(path, contents)
            await presentEdit([DemoFileEdit(path: "/out/\(path)", original: nil, modified: contents)], in: &run)

        case .showArtifact(let path):
            await run.effects.showArtifact(path)
            await wait(1.2, run.pacing)

        case .gitStatus(let branch, let files):
            ensureTurn(&run)
            timeline.presentGitStatus(
                GitStatusBlock(
                    workspaceRoot: run.script.workspaceRoot,
                    branch: branch,
                    files: files,
                    changedFilesCount: files.count,
                    isClean: files.isEmpty,
                    capturedAt: .now,
                    errorMessage: nil
                )
            )
            await wait(0.8, run.pacing)

        case .gitCommit(let message, let branch):
            ensureTurn(&run)
            let hash = Self.fakeHash(for: message)
            let files = timeline.blocks
                .compactMap(\.gitStatus)
                .last?
                .files
                .map { GitCommitFileChange(path: $0.path, additions: $0.additions, deletions: $0.deletions) } ?? []
            timeline.presentGitCommit(
                GitCommitBlock(
                    workspaceRoot: run.script.workspaceRoot,
                    hash: hash,
                    shortHash: String(hash.prefix(7)),
                    message: message,
                    branch: branch,
                    files: files,
                    status: .committed,
                    errorMessage: nil
                )
            )
            await wait(0.8, run.pacing)

        case .pause(let seconds):
            await wait(seconds, run.pacing)
        }
    }

    /// Shows an edit receipt running, then applied. Studio receipts carry the
    /// VM location so the widget offers no Undo or Git review, exactly like a
    /// real `vm_file` write.
    private func presentEdit(_ edits: [DemoFileEdit], in run: inout DemoRun) async {
        let id = run.nextID("edit")
        let receipt = Self.diffReceipt(for: edits)
        timeline.beginDiffPatch(
            id: id,
            editGroupID: nil,
            workspaceRoot: run.script.workspaceRoot,
            patch: receipt.patch,
            files: receipt.files,
            reviewFiles: receipt.reviewFiles,
            status: .running
        )
        if run.script.domain == .cowork,
           let index = timeline.blocks.firstIndex(where: { $0.id == id }) {
            timeline.blocks[index].diffPatch?.location = .coworkVM
        }
        await wait(0.8, run.pacing)
        timeline.updateDiffPatch(id: id, status: .applied, errorMessage: nil)
        await wait(0.6, run.pacing)
    }

    /// Tool receipts are inserted before the open assistant placeholder; after
    /// an assistant paragraph closed it, the next beat of the same turn needs
    /// a fresh one, exactly as a real multi-segment reply does.
    private func ensureTurn(_ run: inout DemoRun) {
        guard run.placeholderID == nil else { return }
        let id = run.nextID("reply")
        timeline.beginResponse(displayText: nil, placeholderID: id, model: run.model)
        run.placeholderID = id
    }

    /// Removes an unused placeholder so a turn never ends on an empty bubble.
    private func closeTurn(_ run: inout DemoRun) {
        guard let id = run.placeholderID else { return }
        timeline.finalizeResponse(placeholderID: id, assistantBlock: nil)
        timeline.finishResponse(placeholderID: id)
        run.placeholderID = nil
    }

    private func stream(_ text: String, pacing: DemoPacing, update: (String) -> Void) async {
        guard pacing.wordsPerSecond.isFinite, pacing.wordsPerSecond > 0 else {
            update(text)
            return
        }
        // Split on spaces but keep them, so Markdown (lists, code fences)
        // reflows exactly as streamed provider text does.
        var visible = ""
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        let tick = 1 / pacing.wordsPerSecond
        for (index, word) in words.enumerated() {
            guard !Task.isCancelled else { break }
            visible += (index == 0 ? "" : " ") + word
            update(visible)
            try? await Task.sleep(for: .seconds(tick))
        }
    }

    private func wait(_ seconds: Double, _ pacing: DemoPacing) async {
        let scaled = seconds * pacing.scale
        guard scaled > 0 else { return }
        try? await Task.sleep(for: .seconds(scaled))
    }

    // MARK: - Receipt builders

    static func taskList(id: String, title: String, steps: [String], completed: Int) -> TaskListBlock {
        TaskListBlock(
            id: id,
            title: title,
            steps: steps.enumerated().map { index, step in
                let state: TaskListBlock.StepState = index < completed
                    ? .done
                    : (index == completed ? .active : .pending)
                return TaskListBlock.Step(title: step, state: state)
            }
        )
    }

    private static func listing(
        id: String,
        path: String,
        entries: [DemoListingEntry],
        root: String
    ) -> WorkspaceListingBlock {
        WorkspaceListingBlock(
            toolCallID: id,
            path: path,
            entries: entries.map { entry in
                let relative = path == "." ? entry.name : "\(path)/\(entry.name)"
                let ext = entry.isDirectory ? nil : (entry.name as NSString).pathExtension
                return WorkspaceListingEntry(
                    name: entry.name,
                    relativePath: relative,
                    kind: entry.isDirectory ? .directory : .file,
                    sizeBytes: entry.sizeBytes,
                    modifiedAt: nil,
                    fileExtension: ext?.isEmpty == false ? ext : nil
                )
            },
            totalCount: entries.count,
            isTruncated: false,
            errorMessage: nil,
            capturedAt: .now,
            workspaceName: (root as NSString).lastPathComponent
        )
    }

    struct DiffReceipt {
        let patch: String
        let files: [DiffPatchFileChange]
        let reviewFiles: [DiffReviewFileSnapshot]
    }

    /// Builds widget counts and a compact unified patch from before/after
    /// text. The patch is illustrative (one hunk per file, no context lines);
    /// the review sheet renders the full snapshots, which are exact.
    static func diffReceipt(for edits: [DemoFileEdit]) -> DiffReceipt {
        var patches: [String] = []
        var files: [DiffPatchFileChange] = []
        var reviews: [DiffReviewFileSnapshot] = []
        for edit in edits {
            let before = edit.original.map(Self.lines) ?? []
            let after = Self.lines(edit.modified)
            let difference = after.difference(from: before)
            let removed = difference.removals.compactMap { change -> String? in
                if case .remove(_, let line, _) = change { return "-" + line }
                return nil
            }
            let inserted = difference.insertions.compactMap { change -> String? in
                if case .insert(_, let line, _) = change { return "+" + line }
                return nil
            }
            let oldPath = edit.original == nil ? "/dev/null" : "a/\(edit.path)"
            patches.append(
                ([
                    "--- \(oldPath)",
                    "+++ b/\(edit.path)",
                    "@@ -1,\(before.count) +1,\(after.count) @@"
                ] + removed + inserted).joined(separator: "\n")
            )
            files.append(DiffPatchFileChange(path: edit.path, additions: inserted.count, deletions: removed.count))
            reviews.append(DiffReviewFileSnapshot(path: edit.path, originalText: edit.original, modifiedText: edit.modified))
        }
        return DiffReceipt(patch: patches.joined(separator: "\n"), files: files, reviewFiles: reviews)
    }

    private static func lines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// Stable 40-character hex so the same script always shows the same hash.
    private static func fakeHash(for message: String) -> String {
        var value: UInt64 = 1469598103934665603
        var hex = ""
        for round in 0..<3 {
            for byte in message.utf8 {
                value = (value ^ UInt64(byte)) &* 1099511628211
            }
            value = value &+ UInt64(round)
            hex += String(format: "%016llx", value)
        }
        return String(hex.prefix(40))
    }
}
