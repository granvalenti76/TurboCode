import SwiftUI

/// What a finished turn left behind: the files it edited and the commands it
/// ran. Built from the tools' own receipts, never from the answer's text.
nonisolated struct TurnReceipt: Equatable, Sendable {
    /// Edit receipts, in order. Their blocks carry Undo and Review.
    let edits: [ChatBlock]
    let commands: [CommandRun]

    /// Nil when the turn has nothing to show.
    init?(blocks: [ChatBlock]) {
        edits = blocks.filter { $0.diffPatch != nil }
        commands = blocks.flatMap { $0.commandRuns ?? [] }
        if edits.isEmpty && commands.isEmpty { return nil }
    }

    /// Whether the receipt draws this block, so the turn must not repeat it.
    static func contains(_ block: ChatBlock) -> Bool {
        block.diffPatch != nil || block.commandRuns != nil
    }
}

/// The receipt under the answer. Edits keep their own card; the commands join
/// the last one, so a usual turn shows a single card.
struct TurnReceiptView: View {
    let receipt: TurnReceipt

    var body: some View {
        VStack(spacing: 8) {
            ForEach(receipt.edits) { block in
                if let patch = block.diffPatch {
                    DiffPatchWidget(
                        blockID: block.id,
                        patch: patch,
                        commands: block.id == receipt.edits.last?.id ? receipt.commands : []
                    )
                }
            }
            if receipt.edits.isEmpty {
                CommandRunsView(runs: receipt.commands, startsExpanded: false)
                    .background(.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(.separator.opacity(0.7), lineWidth: 1)
                    }
            }
        }
    }
}

/// The commands of the turn in progress, the running ones included. It sits
/// where the receipt will be, so the end of the turn does not move it.
struct LiveCommandRunsView: View {
    let runs: [CommandRun]
    @Environment(ChatStore.self) private var chatStore

    var body: some View {
        let running = CommandRunsPresentation.running(in: chatStore.toolActivities, finished: runs)
        if !runs.isEmpty || !running.isEmpty {
            CommandRunsView(runs: runs, running: running, startsExpanded: true)
                .background(.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(.separator.opacity(0.7), lineWidth: 1)
                }
        }
    }
}

nonisolated enum CommandRunsPresentation {
    /// Commands still running. The result arrives a moment before the activity
    /// ends; without this check the same command would show twice.
    static func running(in activities: [ToolActivity], finished: [CommandRun]) -> [ToolActivity] {
        activities.filter { activity in
            activity.command != nil && !finished.contains { $0.id == activity.id }
        }
    }

    static func title(finished: [CommandRun], runningCount: Int) -> String {
        func commands(_ count: Int) -> String { "\(count) \(count == 1 ? "command" : "commands")" }
        guard !finished.isEmpty else { return "Running \(commands(runningCount))" }
        let failed = finished.count { $0.status != .succeeded }
        return [
            "Ran \(commands(finished.count))",
            failed > 0 ? "\(failed) failed" : nil,
            runningCount > 0 ? "\(runningCount) running" : nil
        ].compactMap { $0 }.joined(separator: ", ")
    }
}

/// Commands of a turn: one line that opens to the single commands.
struct CommandRunsView: View {
    let runs: [CommandRun]
    let running: [ToolActivity]
    @State private var isExpanded: Bool
    @State private var showsAll = false

    /// The last commands are usually the ones that verify the work.
    private static let visibleCount = 3

    /// Closed when the turn edited nothing: the commands of a question are
    /// mostly searches, and would weigh more than the answer.
    init(runs: [CommandRun], running: [ToolActivity] = [], startsExpanded: Bool) {
        self.runs = runs
        self.running = running
        _isExpanded = State(initialValue: startsExpanded)
    }

    private var hiddenCount: Int {
        // Running commands always show and take their part of the space.
        showsAll ? 0 : max(0, runs.count - max(0, Self.visibleCount - running.count))
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text(CommandRunsPresentation.title(finished: runs, runningCount: running.count))
                        .font(.system(size: 12.5, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

            if isExpanded {
                VStack(spacing: 0) {
                    if hiddenCount > 0 {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) { showsAll = true }
                        } label: {
                            Text("Show \(hiddenCount) earlier \(hiddenCount == 1 ? "command" : "commands")")
                                .font(AppTypography.metadata)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(runs.dropFirst(hiddenCount)) { run in
                        CommandRunRow(run: run)
                    }
                    ForEach(running) { activity in
                        RunningCommandRow(command: activity.command ?? "", startedAt: activity.startedAt)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
        }
    }
}

/// A script can span lines; the row shows the first and marks the rest.
private func firstLine(of command: String) -> String {
    let lines = command.split(separator: "\n", maxSplits: 1)
    return (lines.first.map(String.init) ?? "") + (lines.count > 1 ? " …" : "")
}

/// Same metrics as `CommandRunRow`, which replaces it when the command ends.
private struct RunningCommandRow: View {
    let command: String
    let startedAt: Date

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.6)
                .frame(width: 14, height: 14)
                .accessibilityHidden(true)
            Text(firstLine(of: command))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            // Includes any wait for the user's approval, unlike the final time.
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                Text(TurnElapsedFormat.string(seconds: context.date.timeIntervalSince(startedAt)))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .accessibilityHidden(true)
        }
        .font(.system(size: 12, design: .monospaced))
        .frame(minHeight: 26)
        .help(command)
        .accessibilityElement(children: .combine)
        .accessibilityValue("Running")
    }
}

private struct CommandRunRow: View {
    let run: CommandRun

    private var outcome: String {
        switch run.status {
        case .succeeded: run.exitCode.map { "exit \($0)" } ?? "passed"
        case .failed: run.exitCode.map { "exit \($0)" } ?? "failed"
        case .timedOut: "timed out"
        case .cancelled: "stopped"
        case .blocked: "blocked"
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: run.status == .succeeded ? "checkmark" : "xmark")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(run.status == .succeeded ? Color.green : Color.red)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(firstLine(of: run.command))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Text(outcome)
                .foregroundStyle(run.status == .succeeded ? Color.secondary : Color.red)
            if let duration = run.duration {
                Text(Self.format(duration))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 44, alignment: .trailing)
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .frame(minHeight: 26)
        .contentShape(Rectangle())
        .help(run.command)
        .contextMenu {
            Button("Copy Command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(run.command, forType: .string)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private static func format(_ seconds: Double) -> String {
        guard seconds >= 60 else {
            return seconds.formatted(.number.precision(.fractionLength(1))) + "s"
        }
        let whole = Int(seconds.rounded())
        return "\(whole / 60)m \(whole % 60)s"
    }
}
