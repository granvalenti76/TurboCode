import SwiftUI
import MarkdownUI

// MARK: - MessageTimelineView — scrollable, turn-based message list

/// Replicates Kun's MessageTimeline: block-based rendering with auto-scroll,
/// live streaming updates, and turn grouping.
struct MessageTimelineView: View {
    @Environment(ChatStore.self) private var chatStore
    @Environment(SettingsStore.self) private var settings
    @Environment(\.chatFontSize) private var chatFontSize

    /// SwiftUI owns the concrete offset; the timeline only asks for the
    /// semantic bottom edge when the user is following the live response.
    @State private var scrollPosition = ScrollPosition(
        idType: String.self,
        edge: .bottom
    )
    /// These related flags move through one reducer so geometry and phase
    /// callbacks cannot leave the timeline in a contradictory state.
    @State private var scrollFollowState = TimelineScrollFollowState()
    /// Fast tool calls remain legible long enough to communicate intent, then
    /// briefly acknowledge completion instead of flashing in and out.
    @State private var retainedToolActivity: ToolActivity?
    @State private var toolActivityStartedAt: Date?
    @State private var toolActivityIsComplete = false
    @State private var toolActivityDismissalGeneration = UUID()
    /// Turn, or part of the live reply, that crosses the top edge.
    @State private var topEdge = TopEdgeTracker()

    /// The live reply is drawn outside the turns, under these identifiers.
    private static let liveItemIDs = ["live-reasoning", "live-assistant"]

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                // Empty state
                if chatStore.blocks.isEmpty && chatStore.liveReasoning.isEmpty && chatStore.liveAssistant.isEmpty {
                    emptyState
                        .id("empty-state")
                }

                // Group blocks into turns
                let turns = groupBlocks(chatStore.blocks)
                // Studio files stay in the VM, so there is nothing to commit.
                let commitTurnID = chatStore.busy || chatStore.activeDomain == .cowork
                    ? nil
                    : turns.last { TurnReceipt(blocks: $0.blocks) != nil }?.id

                ForEach(turns) { turn in
                    TurnView(
                        turn: turn,
                        isRunning: chatStore.busy && turn.id == turns.last?.id,
                        offersCommit: turn.id == commitTurnID,
                        topEdge: topEdge
                    )
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                }

                // Live reasoning block (streaming)
                if !chatStore.liveReasoning.isEmpty {
                    LiveReasoningBlock(text: chatStore.liveReasoning)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .modifier(TopEdgeReader(id: "live-reasoning", tracker: topEdge))
                        .id("live-reasoning")
                }

                // Live assistant block (streaming)
                if !chatStore.liveAssistant.isEmpty {
                    LiveAssistantBlock(text: chatStore.liveAssistant)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .modifier(TopEdgeReader(id: "live-assistant", tracker: topEdge))
                        .id("live-assistant")
                }

                // A running command has its own row, with the same news.
                if chatStore.activeToolActivity?.command == nil,
                   chatStore.busy || retainedToolActivity != nil {
                    modelActivityIndicator
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .id("model-activity")
                }

                // A stable target lets ScrollPosition preserve the bottom
                // through insertions, removals, and streamed text reflow.
                Color.clear
                    .frame(height: 1)
                    .id("bottom-anchor")
            }
            .scrollTargetLayout()
            .frame(maxWidth: CGFloat(settings.maxChatWidth))
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($scrollPosition, anchor: .bottom)
        .scrollContentBackground(.hidden)
        .coordinateSpace(.named(TopEdgeReader.coordinateSpace))
        .overlay(alignment: .top) { TimelineTopFade() }
        .overlay(alignment: .top) { pinnedRequestBar }
        .onScrollGeometryChange(
            for: TimelineScrollSnapshot.self,
            of: TimelineScrollSnapshot.init
        ) { oldSnapshot, newSnapshot in
            // Geometry also changes while streamed Markdown wraps. It may
            // update the physical offset, but must not be mistaken for the
            // user's decision to leave the live edge.
            if scrollFollowState.updateGeometry(from: oldSnapshot, to: newSnapshot) {
                scrollToBottom()
            }
        }
        .onScrollPhaseChange { _, newPhase in
            scrollFollowState.updateScrollPhase(newPhase)
        }
        .onChange(of: chatStore.busy) { _, busy in
            // A command can change or commit files without telling the app. The
            // diffs would keep offering to commit what is already committed.
            guard !busy, groupBlocks(chatStore.blocks).last?.blocks
                .contains(where: { $0.commandRuns != nil }) == true else { return }
            Task { await chatStore.reloadDiffs() }
        }
        .task(id: chatStore.activeThreadId) {
            // A restored thread may replace blocks without changing their
            // count. Wait for its first layout before selecting the bottom.
            scrollFollowState.resetForConversation()
            await Task.yield()
            scrollToBottom()
        }
        .onAppear {
            updateToolActivityPresentation(for: chatStore.activeToolActivity)
        }
        .onChange(of: chatStore.activeToolActivity) { _, activity in
            updateToolActivityPresentation(for: activity)
        }
        .onDisappear {
            toolActivityDismissalGeneration = UUID()
        }
    }

    /// Same width and margins as the messages it covers.
    private var pinnedRequestBar: some View {
        let request = topEdge.topItemID.flatMap { id in
            PinnedRequest(
                turnID: Self.liveItemIDs.contains(id) ? nil : id,
                blocks: chatStore.blocks
            )
        }
        return ZStack {
            if let request {
                PinnedRequestBar(request: request) { showRequest(request.id) }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.14), value: request?.id)
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .frame(maxWidth: CGFloat(settings.maxChatWidth))
    }

    /// Going back to the request is a choice to leave the live edge, or the
    /// next streamed words would pull the chat down again.
    private func showRequest(_ id: String) {
        scrollFollowState.leaveLiveEdge()
        withAnimation(.easeInOut(duration: 0.25)) {
            scrollPosition.scrollTo(id: id, anchor: .top)
        }
    }

    private var modelActivitySummary: String {
        if let activity = chatStore.activeToolActivity {
            return activity.summary
        }
        if chatStore.isDelegating {
            return "Waiting for the delegate model"
        }
        if !chatStore.liveAssistant.isEmpty {
            return "Composing response"
        }
        return "Preparing response"
    }

    /// Tool calls share a deliberately quiet affordance because workspace
    /// operations and fast provider transitions can look like an idle pause.
    @ViewBuilder
    private var modelActivityIndicator: some View {
        if let activity = chatStore.activeToolActivity {
            ToolActivityIndicator(activity: activity, isComplete: false)
        } else if let activity = retainedToolActivity {
            ToolActivityIndicator(
                activity: activity,
                isComplete: toolActivityIsComplete
            )
        } else {
            ModelActivityIndicator(summary: modelActivitySummary)
        }
    }

    private func updateToolActivityPresentation(for current: ToolActivity?) {
        let activity = current?.command == nil ? current : nil
        toolActivityDismissalGeneration = UUID()

        if let activity {
            if retainedToolActivity?.id != activity.id {
                toolActivityStartedAt = Date()
            }
            retainedToolActivity = activity
            toolActivityIsComplete = false
            return
        }

        guard retainedToolActivity != nil else { return }

        toolActivityIsComplete = true
        let elapsed = Date().timeIntervalSince(toolActivityStartedAt ?? Date())
        let remainingMinimum = max(0.55 - elapsed, 0)
        let delay = remainingMinimum + 0.35
        let generation = toolActivityDismissalGeneration
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard generation == toolActivityDismissalGeneration,
                  chatStore.activeToolActivity == nil else { return }
            withAnimation(.easeOut(duration: 0.18)) {
                retainedToolActivity = nil
                toolActivityStartedAt = nil
                toolActivityIsComplete = false
            }
        }
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "message.and.waveform")
                .font(.system(size: 48))
                .foregroundStyle(.tertiary)

            Text("Start a conversation")
                .font(.title3)
                .foregroundStyle(.secondary)

            Text("Ask a question, give instructions, or share code")
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: 360)
        .padding(.vertical, 80)
    }

    // MARK: - Helpers

    private func scrollToBottom() {
        // Streaming can relayout several times per second. Disabling animation
        // prevents overlapping scroll transactions and scrollbar thumb jitter.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            scrollPosition.scrollTo(edge: .bottom)
        }
    }
}

/// The small Equatable projection keeps rapid geometry changes local to the
/// timeline instead of invalidating unrelated application state.
nonisolated struct TimelineScrollSnapshot: Equatable {
    static let bottomTolerance: CGFloat = 48

    let contentHeight: CGFloat
    let visibleMaxY: CGFloat

    init(contentHeight: CGFloat, visibleMaxY: CGFloat) {
        self.contentHeight = contentHeight
        self.visibleMaxY = visibleMaxY
    }

    init(_ geometry: ScrollGeometry) {
        self.init(
            contentHeight: geometry.contentSize.height,
            visibleMaxY: geometry.visibleRect.maxY
        )
    }

    var isNearBottom: Bool {
        contentHeight - visibleMaxY <= Self.bottomTolerance
    }
}

/// Owns the user-intent invariant for live scrolling. Content growth may
/// request a bottom adjustment, but only user-driven phases may disable it.
nonisolated struct TimelineScrollFollowState: Equatable {
    private(set) var followsLatestMessage = true
    private(set) var isNearBottom = true
    private(set) var isUserScrolling = false

    /// Returns true only when a non-user layout change should remain pinned to
    /// the bottom. Streaming callers use this to avoid per-token animations.
    mutating func updateGeometry(
        from oldSnapshot: TimelineScrollSnapshot,
        to newSnapshot: TimelineScrollSnapshot
    ) -> Bool {
        isNearBottom = newSnapshot.isNearBottom
        if isUserScrolling {
            followsLatestMessage = newSnapshot.isNearBottom
            return false
        }
        return followsLatestMessage
            && oldSnapshot.contentHeight != newSnapshot.contentHeight
    }

    mutating func updateScrollPhase(_ phase: ScrollPhase) {
        switch phase {
        case .tracking, .interacting, .decelerating:
            isUserScrolling = true
        case .idle:
            if isUserScrolling {
                followsLatestMessage = isNearBottom
            }
            isUserScrolling = false
        case .animating:
            // Programmatic movement must never disable live following.
            break
        }
    }

    /// The user asked to see an earlier message.
    mutating func leaveLiveEdge() {
        followsLatestMessage = false
    }

    mutating func resetForConversation() {
        followsLatestMessage = true
        isNearBottom = true
        isUserScrolling = false
    }
}

// MARK: - Model Activity Indicator

struct ModelActivityIndicator: View {
    let summary: String

    var body: some View {
        HStack(spacing: 7) {
            ActivityPulse()

            Text(summary)
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer()
        }
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("\(summary), in progress")
    }
}

private struct ActivityPulse: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<3, id: \.self) { index in
                    let wave = (sin((time * 4.2) - (Double(index) * 0.9)) + 1) / 2
                    Capsule()
                        .fill(.secondary.opacity(0.42 + (wave * 0.4)))
                        .frame(width: 2.5, height: 5 + (wave * 5))
                }
            }
            .frame(width: 15, height: 12)
        }
    }
}

/// A compact live affordance makes every toolcall visible without adding a
/// persistent transcript row or competing with streamed assistant content.
private struct ToolActivityIndicator: View {
    let activity: ToolActivity
    let isComplete: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isComplete ? "checkmark" : activity.systemImageName)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 17)
                .background(.secondary.opacity(0.075), in: RoundedRectangle(cornerRadius: 4.5))
                .overlay {
                    RoundedRectangle(cornerRadius: 4.5)
                        .stroke(.separator.opacity(0.45), lineWidth: 0.5)
                }

            if !isComplete {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.55)
                    .frame(width: 12, height: 12)
            }

            Text(activity.summary)
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .opacity(isComplete ? 0.7 : 0.84)

            Spacer()
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            isComplete
                ? "\(activity.summary), completed"
                : "\(activity.summary), in progress"
        )
    }
}

// MARK: - Turn grouping

struct Turn: Identifiable {
    let id: String
    let blocks: [ChatBlock]
}

/// Internal so the read-only preview groups turns exactly like the live view.
func groupBlocks(_ blocks: [ChatBlock]) -> [Turn] {
    var turns: [Turn] = []
    var currentGroup: [ChatBlock] = []
    var turnIndex = 0

    for block in blocks {
        if block.kind == .user {
            if !currentGroup.isEmpty {
                turns.append(
                    Turn(
                        id: turnID(for: currentGroup, fallback: turnIndex),
                        blocks: currentGroup
                    )
                )
                turnIndex += 1
                currentGroup = []
            }
        }
        currentGroup.append(block)
    }

    if !currentGroup.isEmpty {
        turns.append(
            Turn(
                id: turnID(for: currentGroup, fallback: turnIndex),
                blocks: currentGroup
            )
        )
    }

    return turns
}

/// A turn's identity follows its first block, not its current position. This
/// prevents SwiftUI from reusing a receipt row for another session or for a
/// newly inserted tool block.
private func turnID(for blocks: [ChatBlock], fallback: Int) -> String {
    blocks.first?.id ?? "turn-\(fallback)"
}

// MARK: - Timeline Top Fade

/// Dissolves chat text into the canvas behind the transparent toolbar.
///
/// With the toolbar background hidden, the system's soft scroll edge is too
/// faint to keep text from being cut sharply at the window edge or competing
/// with the toolbar buttons. The gradient uses the canvas color, so it is
/// invisible until text scrolls under it and never reads as a band.
private struct TimelineTopFade: View {
    /// How far the fade reaches below the toolbar. Short on purpose: the
    /// first message of a chat rests just under it and must stay crisp.
    private let reach: CGFloat = 12

    var body: some View {
        Color.clear
            .frame(height: reach)
            // Filling the safe area ties the fade to the real toolbar height
            // instead of repeating that number here.
            .background(
                LinearGradient(
                    stops: [
                        .init(color: AppSurface.canvas, location: 0),
                        .init(color: AppSurface.canvas.opacity(0.92), location: 0.4),
                        .init(color: AppSurface.canvas.opacity(0.55), location: 0.7),
                        .init(color: AppSurface.canvas.opacity(0), location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                ignoresSafeAreaEdges: .top
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - TurnView — renders one user→assistant exchange

struct TurnView: View {
    let turn: Turn
    /// While the turn runs, edits stay where they happen, with their approval
    /// controls. Once it ends they move under the answer, with the commands.
    var isRunning = false
    /// Off by default: the read-only preview has no composer to fill.
    var offersCommit = false
    /// Set by the timeline to pin the request; the preview does not.
    var topEdge: TopEdgeTracker?

    private var request: ChatBlock? {
        turn.blocks.first.flatMap { $0.kind == .user ? $0 : nil }
    }

    /// Everything after the request.
    private var replyBlocks: [ChatBlock] {
        turn.blocks.dropFirst(request == nil ? 0 : 1)
            .filter { isRunning || !TurnReceipt.contains($0) }
    }

    var body: some View {
        VStack(spacing: 8) {
            if let request {
                ChatBlockView(block: request)
            }
            // Measured without the request, so the bar replaces the message
            // only once its last line has left the screen.
            VStack(spacing: 8) {
                ForEach(replyBlocks) { block in
                    ChatBlockView(block: block)
                }
                if isRunning {
                    LiveCommandRunsView(runs: turn.blocks.flatMap { $0.commandRuns ?? [] })
                }
                if !isRunning, let receipt = TurnReceipt(blocks: turn.blocks) {
                    TurnReceiptView(receipt: receipt)
                    if offersCommit {
                        CommitRequestBar()
                    }
                }
            }
            .modifier(TopEdgeReader(id: turn.id, tracker: topEdge))
            .environment(\.isTurnRunning, isRunning)
        }
    }
}

// MARK: - Live Reasoning Block (streaming)

struct LiveReasoningBlock: View {
    let text: String

    @Environment(ChatStore.self) private var chatStore
    @State private var narrator = ReasoningNarrator()
    @State private var isExpanded = false

    /// Restarts narration when the visible chat changes, and stops it while
    /// the full reasoning is open: the caption would only repeat it.
    private struct NarrationID: Equatable {
        let threadID: String?
        let isExpanded: Bool
    }

    var body: some View {
        ReasoningDisclosure(
            text: text,
            isLive: true,
            textSize: 12,
            caption: narrator.caption,
            startedAt: chatStore.agentRuntimeProjectionStore.snapshot.turn?.startedAt,
            onExpansionChange: { isExpanded = $0 }
        )
        .task(id: NarrationID(
            threadID: chatStore.activeThreadId,
            isExpanded: isExpanded
        )) {
            await narrator.run {
                isExpanded ? nil : chatStore.turnStatusContext()
            }
        }
    }
}

// MARK: - Reasoning Disclosure

struct ReasoningDisclosure: View {
    let text: String
    let isLive: Bool
    let textSize: CGFloat
    /// On-device description of the live reasoning; nil shows the plain label.
    var caption: String?
    /// Start of the running turn; nil hides the elapsed time.
    var startedAt: Date?
    var onExpansionChange: (Bool) -> Void = { _ in }

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                // While reasoning streams, a small accent wave sits beside a
                // steady label: motion signals activity without making the
                // text itself flicker. Finished reasoning shows the label only.
                HStack(spacing: 6) {
                    if isLive {
                        ReasoningWaveIndicator()
                            .transition(.opacity)
                        if let startedAt {
                            TurnElapsedLabel(startedAt: startedAt)
                        }
                        LiveReasoningLabel(text: caption ?? "Reasoning")
                    } else {
                        Text("Reasoning")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .opacity(0.86)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "Hide reasoning" : "Show reasoning")
            .accessibilityValue(caption ?? "")
            .onChange(of: isExpanded) { _, expanded in
                onExpansionChange(expanded)
            }

            if isExpanded {
                Text(formattedText(text))
                    .font(.system(size: textSize))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                    .overlay {
                        RoundedRectangle(cornerRadius: 9)
                            .stroke(.separator.opacity(0.55), lineWidth: 0.5)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}

// MARK: - Turn Elapsed Label

/// Seconds since the running turn started, tools included.
///
/// The start comes from the runtime rather than from this view appearing, so
/// leaving the chat and coming back does not restart the count. It sits
/// before the caption: after it, every new caption would move the number.
private struct TurnElapsedLabel: View {
    let startedAt: Date

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            Text(TurnElapsedFormat.string(
                seconds: context.date.timeIntervalSince(startedAt)
            ))
            .font(.system(size: 11))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
            .fixedSize()
        }
        // A value that changes every second would be noise in VoiceOver.
        .accessibilityHidden(true)
    }
}

nonisolated enum TurnElapsedFormat {
    /// "8s", then "1m 05s": seconds keep two digits past the first minute so
    /// the label does not change width while counting.
    static func string(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        guard total >= 60 else { return "\(total)s" }
        let remainder = total % 60
        return "\(total / 60)m \(remainder < 10 ? "0" : "")\(remainder)s"
    }
}

// MARK: - Live Reasoning Label

/// The line beside the wave: the narrator's caption, or the plain label.
/// Slightly larger than a finished "Reasoning" label because it is meant to
/// be read while waiting. Each new text gets its own identity, so the reveal
/// plays once per caption and never while the same caption stays on screen.
private struct LiveReasoningLabel: View {
    let text: String

    var body: some View {
        // Outgoing and incoming captions share one leading-aligned spot;
        // side by side they would push each other during the change.
        ZStack(alignment: .leading) {
            RevealedLine(text: text)
                .id(text)
                .transition(.asymmetric(
                    insertion: .identity,
                    removal: .opacity
                ))
        }
        .animation(.easeOut(duration: 0.15), value: text)
    }
}

/// One line of text uncovered from left to right behind a soft edge. With
/// Reduce Motion on, it is simply shown.
private struct RevealedLine: View {
    let text: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRevealed = false

    private let softEdge: CGFloat = 48

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .mask(alignment: .leading) {
                // The mask slides instead of resizing: the text keeps its
                // layout, and only its visible part changes.
                GeometryReader { proxy in
                    HStack(spacing: 0) {
                        Color.black.frame(width: proxy.size.width)
                        LinearGradient(
                            colors: [.black, .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: softEdge)
                    }
                    .offset(x: isRevealed || reduceMotion
                        ? 0
                        : -(proxy.size.width + softEdge))
                }
            }
            .onAppear {
                // The short delay lets the previous caption fade out first.
                withAnimation(.easeOut(duration: 0.7).delay(0.12)) {
                    isRevealed = true
                }
            }
    }
}

// MARK: - Reasoning Wave Indicator

/// Three accent dots that rise in turn while the model is reasoning.
///
/// The offsets are derived from the timeline date rather than from a
/// repeating `withAnimation`, so the wave never depends on `onAppear` timing
/// in a lazily recycled timeline row and stops as soon as the view leaves.
/// With Reduce Motion on, the dots stay still.
private struct ReasoningWaveIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let dotSize: CGFloat = 4
    private let lift: CGFloat = 3
    private let period: Double = 1.2
    private let stagger: Double = 0.15

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: dotSize, height: dotSize)
                        .offset(y: reduceMotion ? 0 : -lift * waveHeight(time: time, index: index))
                }
            }
        }
        // Reserve the lifted height so the label beside it never moves.
        .frame(height: dotSize + lift * 2)
        .accessibilityHidden(true)
    }

    /// 0…1 lift for one dot: each dot rises during the first half of its
    /// phase-shifted cycle and rests for the remainder, producing the wave.
    private func waveHeight(time: Double, index: Int) -> CGFloat {
        let phase = (time - Double(index) * stagger)
            .truncatingRemainder(dividingBy: period) / period
        let normalized = phase < 0 ? phase + 1 : phase
        guard normalized < 0.5 else { return 0 }
        return CGFloat(sin(normalized * 2 * .pi))
    }
}

// MARK: - Live Assistant Block (streaming)

struct LiveAssistantBlock: View {
    let text: String
    @Environment(\.chatFontSize) private var chatFontSize

    var body: some View {
        Markdown(ChatMarkdownPresentation.cleaned(text))
            .markdownTheme(AppTypography.chatMarkdownTheme(size: chatFontSize))
            .textSelection(.enabled)
            .frame(maxWidth: 1040, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
    }
}
