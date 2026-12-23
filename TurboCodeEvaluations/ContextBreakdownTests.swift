import Foundation
import FoundationModels
import Testing
@testable import TurboCode

@Suite("Context breakdown")
struct ContextBreakdownTests {
    @Test("The parts add up to the measured total")
    func partsAddUpToMeasuredTotal() throws {
        let breakdown = try #require(ContextBreakdown(
            sessionTranscript: Transcript(entries: conversation()),
            measuredTokens: 11_515
        ))

        #expect(breakdown.totalTokens == 11_515)
        #expect(breakdown.requestCount == 1)
        #expect(breakdown.items.map(\.tokens) == breakdown.items.map(\.tokens).sorted(by: >))
    }

    @Test("Without a measurement the raw estimates are kept")
    func unmeasuredKeepsEstimates() throws {
        let breakdown = try #require(ContextBreakdown(
            sessionTranscript: Transcript(entries: [
                .instructions(Transcript.Instructions(
                    segments: [text(String(repeating: "a", count: 400))],
                    toolDefinitions: []
                ))
            ]),
            measuredTokens: nil
        ))
        #expect(breakdown.items == [.init(part: .systemPrompt, tokens: 100)])
    }

    @Test("Structured tool results count as conversation")
    func structuredResultsCount() throws {
        let long = String(repeating: "x", count: 4_000)
        let output = Transcript.Segment.structure(Transcript.StructuredSegment(
            source: "ToolCommandOutput",
            content: GeneratedContent(properties: ["text": long])
        ))
        let breakdown = try #require(ContextBreakdown(
            sessionTranscript: Transcript(entries: conversation(output: output)),
            measuredTokens: nil
        ))
        #expect(tokens(.conversation, in: breakdown) >= 1_000)
    }

    /// Uses the session the app really builds: a hand-made transcript cannot
    /// show that the source passed to the breakdown lacks the instructions.
    @Test("A live session shows every part and no excluded exchange")
    @MainActor
    func liveSessionHasEveryPart() async throws {
        let runtime = FoundationModelsSessionRuntime(
            backend: .llamaServer,
            modelBuilder: { _ in SystemLanguageModel.default }
        )
        let history = Array(
            conversation(output: text(String(repeating: "x", count: 40_000))).dropFirst()
        )
        func breakdown(excluding ids: [String]) async throws -> ContextBreakdown {
            await runtime.rebuild(
                configuration: Self.codingConfiguration(),
                canonicalHistory: history,
                projection: TranscriptContextProjection(excludedToolCallIDs: ids),
                events: ModelSessionEvents(
                    toolStarted: { _, _, _ in },
                    toolFinished: { _, _, _, _ in },
                    delegationChanged: { _ in }
                )
            )
            return try #require(ContextBreakdown(
                sessionTranscript: await runtime.transcript,
                measuredTokens: nil
            ))
        }

        let all = try await breakdown(excluding: [])
        #expect(Set(all.items.map(\.part)) == Set(ContextBreakdown.Part.allCases))
        #expect(all.toolCount > 0)
        #expect(all.requestCount == 1)

        let reduced = try await breakdown(excluding: ["call"])
        #expect(tokens(.conversation, in: all) - tokens(.conversation, in: reduced) >= 10_000)
    }

    @Test("AGENTS.md is separated from a prompt made by the real builder")
    func projectInstructionsMatchTheBuilder() throws {
        let content = "Use four spaces.\n--- END of a rule ---\nLast line of the file."
        let prompt = TurboCodeSystemPromptBuilder.build(TurboCodeSystemPromptContext(
            role: .standalone,
            backend: .llamaServer,
            workspaceRoot: "/tmp/project",
            agentTuning: .default,
            toolIDs: [.readFile],
            toolNames: ["read_file"],
            availableSkills: [],
            workspaceInstructions: WorkspaceInstructions(
                relativePath: "AGENTS.md",
                content: content,
                revision: "0123456789abcdef"
            )
        ))
        let section = try #require(ContextBreakdown.projectInstructions(in: prompt))
        #expect(section.hasPrefix("Project instructions:"))
        #expect(section.contains("Last line of the file."))
        #expect(section.hasSuffix("--- END AGENTS.md ---"))
        #expect(ContextBreakdown.projectInstructions(in: "No instructions here") == nil)
    }

    @Test("An image's cost goes to the conversation, not to the tools")
    func imagesStayInConversation() {
        let fitted = ContextBreakdown.fit(
            [.tools: 400, .systemPrompt: 100, .conversation: 50],
            to: 2_000,
            conversationTakesRemainder: true
        )
        #expect(fitted == [.tools: 400, .systemPrompt: 100, .conversation: 1_500])
    }

    @Test("An empty transcript has no breakdown")
    func emptyTranscript() {
        #expect(ContextBreakdown(
            sessionTranscript: Transcript(entries: []),
            measuredTokens: 10
        ) == nil)
    }

    @MainActor
    private static func codingConfiguration() -> ModelSessionConfiguration {
        ModelSessionConfiguration(
            backend: .llamaServer,
            activeRemoteModel: .fallbackLlama,
            delegateRemoteModel: .fallbackLlama,
            orchestratorMode: .standalone,
            workspaceRoot: FileManager.default.temporaryDirectory.path,
            agentTuning: .default,
            availableSkills: [],
            documentationStore: .live,
            activeDynamicProfile: nil,
            reasoningEffort: nil,
            delegateReasoningEffort: nil,
            activeTemperature: nil,
            delegateTemperature: nil,
            delegateToolIDs: nil,
            dropsCompletedToolCalls: false,
            workspaceInstructions: WorkspaceInstructions(
                relativePath: "AGENTS.md",
                content: "Use four spaces.",
                revision: "0123456789abcdef"
            )
        )
    }

    private func tokens(_ part: ContextBreakdown.Part, in breakdown: ContextBreakdown) -> Int {
        breakdown.items.first { $0.part == part }?.tokens ?? 0
    }

    private func text(_ value: String) -> Transcript.Segment {
        .text(Transcript.TextSegment(content: value))
    }

    private func conversation(output: Transcript.Segment? = nil) -> [Transcript.Entry] {
        let call = Transcript.ToolCall(
            id: "call",
            toolName: "read_file",
            arguments: GeneratedContent(properties: ["path": "README.md"])
        )
        return [
            .instructions(Transcript.Instructions(
                segments: [text("You are a careful coding agent.")],
                toolDefinitions: []
            )),
            .prompt(Transcript.Prompt(segments: [text("Inspect the project")])),
            .toolCalls(Transcript.ToolCalls([call])),
            .toolOutput(Transcript.ToolOutput(
                id: call.id,
                toolName: call.toolName,
                segments: [output ?? text("Project contents")]
            )),
            .response(Transcript.Response(assetIDs: [], segments: [text("Done.")]))
        ]
    }
}
