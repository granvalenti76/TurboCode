import Foundation
import FoundationModels
import Synchronization

/// Decodes a tool's arguments itself so a call the model shaped wrongly is
/// answered inside the turn instead of ending it.
///
/// FoundationModels decodes a tool's `@Generable` arguments before `call`
/// runs. When an argument object misses a required field or has the wrong
/// type, the framework throws a `ToolCallError` that ends the whole turn, and
/// the model never learns what was wrong. Small local models do this
/// regularly (a `task_list` set without `action`). This wrapper declares
/// `GeneratedContent` as its arguments, so the framework only parses the JSON,
/// and performs the typed decoding itself: on failure it returns one
/// corrective sentence as the tool output, the model reads it and calls again.
///
/// What must stay true:
/// - The model sees exactly the wrapped tool's name, description, and schema.
/// - A successful call returns the wrapped tool's own output value, so the
///   transcript, tool receipts, and the llama-server cache prefix are unchanged.
/// - Text that is not JSON still fails in the framework before this runs;
///   such a turn ends and is kept in history by the response coordinator.
/// - Guidance is bounded by `ArgumentGuidanceBudget`; past the bound the
///   original failure is thrown so a model cannot loop on a broken call.
nonisolated struct ArgumentGuardedTool<Base: Tool>: Tool {
    typealias Arguments = GeneratedContent
    typealias Output = Base.Output

    let base: Base
    let budget: ArgumentGuidanceBudget

    init(base: Base, budget: ArgumentGuidanceBudget = .shared) {
        self.base = base
        self.budget = budget
    }

    // Forwarded explicitly: the protocol's default `name` is the type name,
    // which here would be the wrapper's.
    var name: String { base.name }
    var description: String { base.description }
    var parameters: GenerationSchema { base.parameters }
    var includesSchemaInInstructions: Bool { base.includesSchemaInInstructions }

    func call(arguments: GeneratedContent) async throws -> Base.Output {
        let decoded: Base.Arguments
        do {
            decoded = try Base.Arguments(arguments)
        } catch {
            let raw = arguments.jsonString
            let parsing = error as? GeneratedContent.ParsingError
            let detail = parsing?.debugDescription ?? String(describing: error)
            guard budget.allowsGuidance(for: base.name),
                  let outputType = Base.Output.self as? any ArgumentGuidanceOutput.Type,
                  let output = outputType.argumentGuidance(
                      Self.guidance(toolName: base.name, raw: raw, detail: detail)
                  ) as? Base.Output else {
                // The same error the framework would have raised, so the
                // diagnostics added for parse failures still see the raw text.
                throw parsing ?? GeneratedContent.ParsingError(
                    rawContent: raw,
                    underlyingError: error,
                    debugDescription: detail
                )
            }
            return output
        }
        budget.recordSuccess(for: base.name)
        return try await base.call(arguments: decoded)
    }

    /// The model-facing text. The "Error:" prefix lets diagnostics count the
    /// call as failed; the sentence itself comes from `ToolArgumentDiagnosis`.
    static func guidance(toolName: String, raw: String, detail: String) -> String {
        let diagnosis = ToolArgumentDiagnosis(rawArguments: raw, frameworkDetail: detail)
        return "Error: " + diagnosis.modelGuidance(toolName: toolName)
    }
}

/// Marks an already wrapped tool so wrapping is idempotent.
nonisolated protocol ArgumentGuarded {}
extension ArgumentGuardedTool: ArgumentGuarded {}

nonisolated enum ArgumentGuard {
    /// Wraps one tool unless it already decodes its own arguments
    /// (`GeneratedContent`, as plugin and MCP adapters do) or is wrapped.
    static func guarding<T: Tool>(_ tool: T) -> any Tool {
        if tool is any ArgumentGuarded || T.Arguments.self == GeneratedContent.self {
            return tool
        }
        return ArgumentGuardedTool(base: tool)
    }

    static func guarding(_ tools: [any Tool]) -> [any Tool] {
        tools.map { guarding($0) }
    }
}

extension Tool {
    /// Builder-friendly form for profiles that register tools one by one.
    nonisolated func guardingArguments() -> ArgumentGuardedTool<Self> {
        ArgumentGuardedTool(base: self)
    }
}

/// Output types that can carry a corrective sentence in place of a result.
/// A tool whose output type does not conform keeps today's behavior: the
/// decoding failure is thrown and ends the turn.
nonisolated protocol ArgumentGuidanceOutput {
    static func argumentGuidance(_ text: String) -> Self
}

extension String: ArgumentGuidanceOutput {
    nonisolated static func argumentGuidance(_ text: String) -> String { text }
}

extension ToolCommandOutput: ArgumentGuidanceOutput {
    nonisolated static func argumentGuidance(_ text: String) -> ToolCommandOutput {
        ToolCommandOutput(text: text)
    }
}

extension Prompt: ArgumentGuidanceOutput {
    nonisolated static func argumentGuidance(_ text: String) -> Prompt { Prompt(text) }
}

extension WorkspaceListingToolOutput: ArgumentGuidanceOutput {
    nonisolated static func argumentGuidance(_ text: String) -> WorkspaceListingToolOutput {
        WorkspaceListingToolOutput(
            path: "",
            entries: [],
            totalCount: 0,
            isTruncated: false,
            errorMessage: text
        )
    }
}

/// Bounds corrective answers per tool name: after `limit` consecutive
/// decoding failures the next one is thrown, and a decoded call resets it.
///
/// It is process-wide on purpose. Profiles rebuild their tool values when the
/// framework re-evaluates `body`, so state kept in the wrapper could reset
/// between rounds and never stop a loop. Sharing by name means two sessions
/// failing the same tool at the same moment share one budget; the only effect
/// is that one of them ends its turn a call earlier, as it would have before.
nonisolated final class ArgumentGuidanceBudget: Sendable {
    static let shared = ArgumentGuidanceBudget(limit: 2)

    let limit: Int
    private let failures = Mutex<[String: Int]>([:])

    init(limit: Int) {
        self.limit = limit
    }

    func allowsGuidance(for toolName: String) -> Bool {
        failures.withLock { counts in
            let count = counts[toolName, default: 0]
            guard count < limit else {
                // Thrown this time; the turn ends, so start the next one fresh.
                counts[toolName] = 0
                return false
            }
            counts[toolName] = count + 1
            return true
        }
    }

    func recordSuccess(for toolName: String) {
        failures.withLock { counts in
            counts[toolName] = nil
        }
    }
}
