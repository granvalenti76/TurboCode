import Foundation
import FoundationModels

/// What fills the model's context, shown when the user clicks Context in the
/// composer.
///
/// The provider reports only the total. The parts are estimated from the
/// transcript with the four-characters-per-token rule of
/// `CapabilityContextEstimate`, then scaled so that they add up to that total.
/// They answer "what takes the space", not "how many tokens exactly", so the
/// view must always mark them as approximate.
nonisolated struct ContextBreakdown: Equatable, Sendable {
    enum Part: CaseIterable, Sendable {
        case tools
        case conversation
        case systemPrompt
        case projectInstructions
    }

    struct Item: Equatable, Sendable, Identifiable {
        let part: Part
        let tokens: Int
        var id: Part { part }
    }

    /// Non-empty parts, largest first.
    let items: [Item]
    let toolCount: Int
    let requestCount: Int

    var totalTokens: Int { items.reduce(0) { $0 + $1.tokens } }

    /// Returns nil when the transcript holds nothing to describe.
    /// - Parameters:
    ///   - sessionTranscript: the transcript of the live session. Do not pass
    ///     the canonical one: it leaves out the instructions, so the tools, the
    ///     prompt and AGENTS.md would all be counted as conversation. The live
    ///     one also has no tool exchanges the user excluded from the context.
    ///   - measuredTokens: the total from the provider, or nil before the first
    ///     turn reports one; the raw estimates are kept in that case.
    init?(sessionTranscript: Transcript, measuredTokens: Int?) {
        var estimates: [Part: Int] = [:]
        var toolCount = 0
        var requestCount = 0
        var hasUnestimatedContent = false

        for entry in sessionTranscript {
            switch entry {
            case .instructions(let instructions):
                for definition in instructions.toolDefinitions {
                    estimates[.tools, default: 0] += ToolDefinitionSizeStore.tokens(for: definition)
                    toolCount += 1
                }
                let prompt = Self.text(instructions.segments)
                let project = Self.projectInstructions(in: prompt) ?? ""
                let projectTokens = CapabilityContextEstimate.estimatedTokens(for: project)
                estimates[.projectInstructions, default: 0] += projectTokens
                estimates[.systemPrompt, default: 0] += max(
                    0,
                    CapabilityContextEstimate.estimatedTokens(for: prompt) - projectTokens
                )
            case .prompt(let prompt):
                requestCount += 1
                hasUnestimatedContent = hasUnestimatedContent
                    || Self.containsAttachment(prompt.segments)
                estimates[.conversation, default: 0] += Self.tokens(prompt.segments)
            case .response(let response):
                estimates[.conversation, default: 0] += Self.tokens(response.segments)
            case .reasoning(let reasoning):
                estimates[.conversation, default: 0] += Self.tokens(reasoning.segments)
            case .toolCalls(let calls):
                for call in calls {
                    estimates[.conversation, default: 0] += CapabilityContextEstimate
                        .estimatedTokens(for: "\(call.toolName) \(call.arguments.jsonString)")
                }
            case .toolOutput(let output):
                hasUnestimatedContent = hasUnestimatedContent
                    || Self.containsAttachment(output.segments)
                estimates[.conversation, default: 0] += Self.tokens(output.segments)
            @unknown default:
                break
            }
        }

        let fitted = Self.fit(
            estimates,
            to: measuredTokens,
            conversationTakesRemainder: hasUnestimatedContent
        )
        items = Part.allCases
            .compactMap { part in
                guard let tokens = fitted[part], tokens > 0 else { return nil }
                return Item(part: part, tokens: tokens)
            }
            .sorted { $0.tokens > $1.tokens }
        guard !items.isEmpty else { return nil }
        self.toolCount = toolCount
        self.requestCount = requestCount
    }

    /// Scales the estimates to the measured total. The rounding difference goes
    /// to the largest part, so the items always add up to the number shown in
    /// the composer.
    ///
    /// An image has no text to estimate. Scaling would then spread its cost
    /// over the tools and the prompt, so the conversation, which contains it,
    /// takes everything the other parts do not explain.
    static func fit(
        _ estimates: [Part: Int],
        to measuredTokens: Int?,
        conversationTakesRemainder: Bool
    ) -> [Part: Int] {
        let estimated = estimates.values.reduce(0, +)
        guard let measuredTokens, measuredTokens > 0, estimated > 0 else { return estimates }

        if conversationTakesRemainder {
            let fixed = estimated - (estimates[.conversation] ?? 0)
            if fixed < measuredTokens {
                var result = estimates
                result[.conversation] = measuredTokens - fixed
                return result
            }
        }

        var result = estimates.mapValues { $0 * measuredTokens / estimated }
        if let largest = Part.allCases.max(by: { (result[$0] ?? 0) < (result[$1] ?? 0) }) {
            result[largest, default: 0] += measuredTokens - result.values.reduce(0, +)
        }
        return result
    }

    /// The `AGENTS.md` section that `TurboCodeSystemPromptBuilder` appends to
    /// the system prompt, markers included. The heading and markers must match
    /// the builder; a test builds a real prompt to keep the two aligned.
    static func projectInstructions(in prompt: String) -> String? {
        guard let heading = prompt.range(of: "Project instructions:\n"),
              let begin = prompt.range(
                  of: "--- BEGIN ",
                  range: heading.upperBound..<prompt.endIndex
              ),
              // Backwards: the file itself may contain a similar line.
              let end = prompt.range(
                  of: "--- END ",
                  options: .backwards,
                  range: begin.upperBound..<prompt.endIndex
              ) else { return nil }
        let endOfLine = prompt[end.upperBound...].firstIndex(of: "\n") ?? prompt.endIndex
        return String(prompt[heading.lowerBound..<endOfLine])
    }

    private static func tokens(_ segments: [Transcript.Segment]) -> Int {
        CapabilityContextEstimate.estimatedTokens(for: text(segments))
    }

    /// Structured segments count too: most TurboCode tools return one, and
    /// their results are often the largest part of a conversation.
    private static func text(_ segments: [Transcript.Segment]) -> String {
        segments.compactMap { segment in
            switch segment {
            case .text(let value): value.content
            case .structure(let value): value.content.jsonString
            default: nil
            }
        }
        .joined(separator: "\n")
    }

    private static func containsAttachment(_ segments: [Transcript.Segment]) -> Bool {
        segments.contains { if case .attachment = $0 { true } else { false } }
    }
}
