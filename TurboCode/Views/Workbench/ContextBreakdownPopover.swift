import SwiftUI

/// What fills the model's context, opened from Context in the composer.
///
/// The total comes from the provider; the parts are estimates and always carry
/// "≈" (see `ContextBreakdown`).
struct ContextBreakdownPopover: View {
    let usage: ContextUsage?
    let dismiss: () -> Void

    @Environment(ChatStore.self) private var chatStore
    @State private var breakdown: ContextBreakdown?
    @State private var isLoaded = false

    /// Reads the transcript again when a turn reports a new total or ends, and
    /// when the user opens another chat.
    private struct RefreshKey: Equatable {
        let threadID: String?
        let usedTokens: Int?
        let busy: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            if let breakdown {
                shares(breakdown)
                VStack(spacing: 8) {
                    ForEach(breakdown.items) { item in
                        row(item, in: breakdown)
                    }
                }
            } else if isLoaded {
                Text(unavailableText)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            footer
        }
        .font(AppTypography.control)
        .padding(16)
        .frame(width: 400)
        .task(id: RefreshKey(
            threadID: chatStore.activeThreadId,
            usedTokens: usage?.usedTokens,
            busy: chatStore.busy
        )) {
            let value = await chatStore.contextBreakdown(measuredTokens: usage?.usedTokens)
            guard !Task.isCancelled else { return }
            breakdown = value
            isLoaded = true
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Context")
                .font(.system(size: 14, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Text(totalText)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var totalText: String {
        if let usage {
            let free = max(0, usage.contextSize - usage.usedTokens)
            return "\(usage.usedTokens.formatted(.number)) used, \(free.formatted(.number)) free"
        }
        guard let breakdown else { return "" }
        return "≈ \(breakdown.totalTokens.formatted(.number)), not measured yet"
    }

    private var unavailableText: String {
        chatStore.activeBackend == .codex
            ? "Codex keeps its own context, so its parts are not available here."
            : "Nothing in the context yet."
    }

    /// Shares of the used part, not of the whole window: early in a chat the
    /// parts would otherwise be too thin to compare.
    private func shares(_ breakdown: ContextBreakdown) -> some View {
        GeometryReader { geometry in
            let gaps = CGFloat(breakdown.items.count - 1) * 2
            let available = max(0, geometry.size.width - gaps)
            HStack(spacing: 2) {
                ForEach(breakdown.items) { item in
                    Rectangle()
                        .fill(color(item.part))
                        .frame(
                            width: available * CGFloat(item.tokens)
                                / CGFloat(max(1, breakdown.totalTokens))
                        )
                }
            }
        }
        .frame(height: 8)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }

    private func row(
        _ item: ContextBreakdown.Item,
        in breakdown: ContextBreakdown
    ) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(color(item.part))
                .frame(width: 10, height: 10)
                .accessibilityHidden(true)
            Text(title(item.part))
            Text(detail(item.part, in: breakdown))
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text("≈ \(item.tokens.formatted(.number))")
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if chatStore.supportsContextCompaction {
                Text(
                    chatStore.autoCompactThresholdPercent > 0
                        ? "Compacts by itself at \(chatStore.autoCompactThresholdPercent)%"
                        : "Automatic compaction is off"
                )
                .font(AppTypography.metadata)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Transcript") {
                dismiss()
                chatStore.presentTranscript()
            }
            .disabled(chatStore.activeThreadId == nil)
            // Only models that support /compact offer it here.
            if chatStore.supportsContextCompaction {
                Button("Compact Now") {
                    dismiss()
                    Task { await chatStore.compactContext() }
                }
                .disabled(chatStore.busy || (breakdown?.requestCount ?? 0) == 0)
                .help("Summarize earlier messages to free context, like /compact")
            }
        }
    }

    private func title(_ part: ContextBreakdown.Part) -> String {
        switch part {
        case .tools: "Tools"
        case .conversation: "Conversation"
        case .systemPrompt: "System prompt"
        case .projectInstructions: WorkspaceInstructionsLoader.fileName
        }
    }

    private func detail(
        _ part: ContextBreakdown.Part,
        in breakdown: ContextBreakdown
    ) -> String {
        switch part {
        case .tools:
            breakdown.toolCount == 1 ? "1 definition" : "\(breakdown.toolCount) definitions"
        case .conversation:
            breakdown.requestCount == 1 ? "1 request" : "\(breakdown.requestCount) requests"
        case .systemPrompt: ""
        case .projectInstructions: "Workspace instructions"
        }
    }

    /// Steps of one hue, so the parts also differ in lightness.
    private func color(_ part: ContextBreakdown.Part) -> Color {
        switch part {
        case .tools: Color.accentColor.mix(with: .black, by: 0.4)
        case .conversation: Color.accentColor
        case .systemPrompt: Color.accentColor.opacity(0.45)
        case .projectInstructions: Color.secondary
        }
    }
}
