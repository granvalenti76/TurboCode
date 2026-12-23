import SwiftUI

/// The steps of a multi-step request, drawn above the model's reply.
///
/// Deliberately quiet: a hairline frame with no fill, secondary text, and the
/// accent color only on the dots. The active step gets a slow expanding ring;
/// a finished dot fills with a short spring. Reduce Motion keeps only the
/// state change. The block is updated in place by `ChatTimelineStore`, so the
/// animations run on value changes of the same view, never on reinsertion.
///
/// When several steps change at once, in one update or in updates a few
/// milliseconds apart (a model that reports two steps together), the dots
/// change one after another, at least `stagger` apart, so the eye can follow
/// them. Only the drawing is paced; the stored list is not.
struct TaskListWidget: View {
    let list: TaskListBlock

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    /// What the view currently draws; catches up with `list` step by step.
    @State private var shown: TaskListBlock?
    @State private var pacing: Task<Void, Never>?
    @State private var lastChange: ContinuousClock.Instant?

    private static let stagger: Duration = .milliseconds(250)

    var body: some View {
        content(shown ?? list)
            .onChange(of: list) { old, new in pace(from: shown ?? old, to: new) }
            .onDisappear { pacing?.cancel() }
    }

    /// Applies changed steps one at a time, each at least `stagger` after
    /// the previous change. An update arriving mid-way cancels the pacing and
    /// restarts from what is drawn, so nothing is skipped. A new list
    /// (different id or step count) and Reduce Motion are shown at once.
    private func pace(from current: TaskListBlock, to target: TaskListBlock) {
        pacing?.cancel()
        guard !reduceMotion, current.id == target.id,
              current.steps.count == target.steps.count else {
            shown = target
            lastChange = .now
            return
        }
        let changed = target.steps.indices.filter { current.steps[$0] != target.steps[$0] }
        pacing = Task { @MainActor in
            var drawn = current
            drawn.title = target.title
            for index in changed {
                if let lastChange {
                    let wait = Self.stagger - (ContinuousClock.now - lastChange)
                    if wait > .zero { try? await Task.sleep(for: wait) }
                }
                guard !Task.isCancelled else { return }
                drawn.steps[index] = target.steps[index]
                shown = drawn
                lastChange = .now
            }
            shown = target
        }
    }

    private func content(_ list: TaskListBlock) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(list.title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 12)
                Text("\(list.completedCount) of \(list.steps.count)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .contentTransition(.numericText())
            }
            .padding(.bottom, 2)

            ForEach(Array(list.steps.enumerated()), id: \.offset) { index, step in
                TaskListStepRow(
                    step: step,
                    number: index + 1,
                    total: list.steps.count,
                    reduceMotion: reduceMotion
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.separator, lineWidth: 0.5)
        }
        .opacity(appeared ? 1 : 0)
        .scaleEffect(appeared || reduceMotion ? 1 : 0.985, anchor: .top)
        .animation(.snappy(duration: 0.3), value: list)
        .onAppear {
            withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.2)) {
                appeared = true
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(list.title), \(list.completedCount) of \(list.steps.count) steps done")
    }
}

private struct TaskListStepRow: View {
    let step: TaskListBlock.Step
    let number: Int
    let total: Int
    let reduceMotion: Bool
    @Environment(\.isTurnRunning) private var isTurnRunning

    var body: some View {
        HStack(spacing: 10) {
            TaskListDot(state: step.state, reduceMotion: reduceMotion)
            Text(step.title)
                .font(.system(size: 13))
                .foregroundStyle(step.state == .active ? .primary : .secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(number) of \(total): \(step.title)")
        .accessibilityValue(stateDescription)
    }

    private var stateDescription: String {
        switch step.state {
        case .pending: "Not started"
        case .active: isTurnRunning ? "In progress" : "Not finished"
        case .done: "Done"
        }
    }
}

extension EnvironmentValues {
    /// Whether the turn that owns a block is still running. Off by default, so
    /// saved chats and previews stay still.
    @Entry var isTurnRunning = false
}

/// Empty circle, accent ring while active, filled accent dot when done.
private struct TaskListDot: View {
    /// A model can end its turn with a step still active. Without this check
    /// the ring pulsed for as long as the chat was open, redrawing the window
    /// and using a third of a core with nothing to report.
    @Environment(\.isTurnRunning) private var isTurnRunning

    let state: TaskListBlock.StepState
    let reduceMotion: Bool

    private let size: CGFloat = 10

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(state == .pending ? Color.secondary.opacity(0.55) : Color.accentColor, lineWidth: 1.2)
            Circle()
                .fill(Color.accentColor)
                .scaleEffect(state == .done ? 1 : 0.2)
                .opacity(state == .done ? 1 : 0)
                .animation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.45), value: state)
            if state == .active, isTurnRunning, !reduceMotion {
                TaskListPulse(size: size)
            }
        }
        .frame(width: size, height: size)
    }
}

/// A ring that grows and fades on a loop, drawn only for the active step.
private struct TaskListPulse: View {
    let size: CGFloat

    var body: some View {
        PhaseAnimator([false, true]) { expanded in
            Circle()
                .stroke(Color.accentColor, lineWidth: 1)
                .frame(width: size, height: size)
                .scaleEffect(expanded ? 1.9 : 0.8)
                .opacity(expanded ? 0 : 0.55)
        } animation: { expanded in
            expanded ? .easeOut(duration: 1.6) : .linear(duration: 0)
        }
        .allowsHitTesting(false)
    }
}
