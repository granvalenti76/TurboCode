import Foundation
import FoundationModels
import Testing
@testable import TurboCode

@Suite("Argument guarded tools")
struct ArgumentGuardedToolTests {
    @Test("Valid arguments reach the wrapped tool and return its own output")
    func validArgumentsReachTheTool() async throws {
        let recorder = CallRecorder()
        let tool = ArgumentGuardedTool(
            base: RecordingTaskTool(recorder: recorder),
            budget: ArgumentGuidanceBudget(limit: 2)
        )

        let output = try await tool.call(
            arguments: GeneratedContent(json: #"{"action":"set","title":"Plan"}"#)
        )

        #expect(output == ToolCommandOutput(text: "set Plan", receiptToken: "receipt"))
        #expect(recorder.calls == ["set"])
    }

    @Test("A missing field returns guidance and never calls the tool")
    func missingFieldReturnsGuidance() async throws {
        let recorder = CallRecorder()
        let tool = ArgumentGuardedTool(
            base: RecordingTaskTool(recorder: recorder),
            budget: ArgumentGuidanceBudget(limit: 2)
        )

        // The shape recorded from a local llama session on 2026-11-29.
        let output = try await tool.call(
            arguments: GeneratedContent(json: #"{"steps":["Inspect","Build"],"title":"Plan"}"#)
        )

        #expect(output.text.hasPrefix("Error: The arguments of `stub_tasks`"))
        #expect(output.text.contains("`action`"))
        #expect(output.receiptToken == nil)
        #expect(recorder.calls.isEmpty)
        #expect(AgentDiagnosticsRecorder.classifyToolOutput(
            output.text,
            toolName: "stub_tasks"
        ) == (.failed, .argumentParsing))
    }

    @Test("Guidance is bounded and then the original failure is thrown")
    func guidanceIsBounded() async throws {
        let tool = ArgumentGuardedTool(
            base: RecordingTaskTool(recorder: CallRecorder()),
            budget: ArgumentGuidanceBudget(limit: 2)
        )
        let broken = try GeneratedContent(json: #"{"title":"Plan"}"#)

        _ = try await tool.call(arguments: broken)
        _ = try await tool.call(arguments: broken)
        await #expect(throws: GeneratedContent.ParsingError.self) {
            _ = try await tool.call(arguments: broken)
        }
    }

    @Test("A decoded call resets the bound")
    func decodedCallResetsTheBound() async throws {
        let tool = ArgumentGuardedTool(
            base: RecordingTaskTool(recorder: CallRecorder()),
            budget: ArgumentGuidanceBudget(limit: 1)
        )
        let broken = try GeneratedContent(json: #"{"title":"Plan"}"#)
        let valid = try GeneratedContent(json: #"{"action":"set","title":"Plan"}"#)

        _ = try await tool.call(arguments: broken)
        _ = try await tool.call(arguments: valid)
        let again = try await tool.call(arguments: broken)

        #expect(again.text.hasPrefix("Error:"))
    }

    @Test("An output type without guidance keeps throwing")
    func outputWithoutGuidanceThrows() async throws {
        let tool = ArgumentGuardedTool(
            base: OpaqueOutputTool(),
            budget: ArgumentGuidanceBudget(limit: 2)
        )

        await #expect(throws: GeneratedContent.ParsingError.self) {
            _ = try await tool.call(arguments: GeneratedContent(json: #"{}"#))
        }
    }

    @Test("The model sees the wrapped tool's name and schema")
    func wrapperForwardsNameAndSchema() throws {
        let base = RecordingTaskTool(recorder: CallRecorder())
        let tool = ArgumentGuardedTool(base: base)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        #expect(tool.name == "stub_tasks")
        #expect(tool.description == base.description)
        #expect(tool.includesSchemaInInstructions == base.includesSchemaInInstructions)
        #expect(try encoder.encode(tool.parameters) == encoder.encode(base.parameters))
    }

    @Test("Wrapping skips tools that already decode their own arguments")
    func wrappingIsIdempotentAndSkipsRawTools() {
        let wrapped = ArgumentGuard.guarding(RecordingTaskTool(recorder: CallRecorder()))
        let twice = ArgumentGuard.guarding([wrapped])
        let raw = ArgumentGuard.guarding(RawArgumentsTool())

        #expect(wrapped is ArgumentGuardedTool<RecordingTaskTool>)
        #expect(twice.first is ArgumentGuardedTool<RecordingTaskTool>)
        #expect(raw is RawArgumentsTool)
    }
}

private final class CallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var calls: [String] { lock.withLock { recorded } }

    func record(_ value: String) {
        lock.withLock { recorded.append(value) }
    }
}

@Generable
private struct StubTaskArguments {
    @Guide(description: "set or update")
    var action: String
    var title: String?
}

private struct RecordingTaskTool: Tool {
    let recorder: CallRecorder
    let name = "stub_tasks"
    let description = "Stub task tool for argument guard tests."
    var includesSchemaInInstructions: Bool { true }

    func call(arguments: StubTaskArguments) async throws -> ToolCommandOutput {
        recorder.record(arguments.action)
        return ToolCommandOutput(
            text: "\(arguments.action) \(arguments.title ?? "")",
            receiptToken: "receipt"
        )
    }
}

@Generable
private struct OpaqueArguments {
    var value: String
}

private struct OpaqueOutput: PromptRepresentable {
    var promptRepresentation: Prompt { Prompt("opaque") }
}

/// Its output type cannot carry a corrective sentence.
private struct OpaqueOutputTool: Tool {
    let name = "opaque"
    let description = "Stub tool whose output has no guidance form."

    func call(arguments: OpaqueArguments) async throws -> OpaqueOutput { OpaqueOutput() }
}

/// Decodes its own arguments, like the plugin and MCP adapters.
private struct RawArgumentsTool: Tool {
    let name = "raw"
    let description = "Stub tool with raw arguments."
    var parameters: GenerationSchema { OpaqueArguments.generationSchema }

    func call(arguments: GeneratedContent) async throws -> String { "" }
}
