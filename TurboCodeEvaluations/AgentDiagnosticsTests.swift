import Foundation
import FoundationModels
import Testing
@testable import TurboCode

@Suite("Agent diagnostics")
struct AgentDiagnosticsTests {
    @Test("Open tools are finalized when a run is cancelled")
    func openToolsAreFinalizedWhenRunIsCancelled() {
        let startedAt = Date(timeIntervalSince1970: 100)
        var run = metric(startedAt: startedAt)

        AgentDiagnosticsRecorder.finalizeOpenTools(
            in: &run,
            outcome: .cancelled,
            finishedAt: startedAt.addingTimeInterval(2.5)
        )

        #expect(run.tools[0].outcome == .cancelled)
        #expect(run.tools[0].failureCategory == .interrupted)
        #expect(run.tools[0].durationMilliseconds == 2_500)
    }

    @Test("Open tools are marked interrupted when a run fails")
    func openToolsAreInterruptedWhenRunFails() {
        let startedAt = Date(timeIntervalSince1970: 100)
        var run = metric(startedAt: startedAt)

        AgentDiagnosticsRecorder.finalizeOpenTools(
            in: &run,
            outcome: .failed,
            finishedAt: startedAt.addingTimeInterval(1)
        )

        #expect(run.tools[0].outcome == .interrupted)
        #expect(run.tools[0].durationMilliseconds == 1_000)
    }

    @Test("Common file errors receive actionable categories", arguments: [
        ("Error: File not found or not readable at path 'Missing.swift'", AgentFailureCategory.fileUnavailable),
        ("Error: startLine 40 is beyond the end of the file (12 lines).", .invalidRange),
        ("Error: Cannot read 'Asset.bin' as UTF-8 text.", .unsupportedContent),
        ("Error: fileName must be one file name in the workspace root.", .pathDenied),
        ("Error: Operations would not change 'README.md'.", .invalidEdit)
    ])
    func commonFileErrorsReceiveActionableCategories(
        detail: String,
        expected: AgentFailureCategory
    ) {
        #expect(AgentDiagnosticsRecorder.classifyFailure(detail) == expected)
    }

    @Test("Bash denial remains a failure when the shell exit code is zero")
    func bashDenialIsNotHiddenBySuccessfulShellExit() {
        let output = """
        First attempt:
        Exit code: 0

        External filesystem access denied by the user. The complete command was not rerun.
        """

        let result = AgentDiagnosticsRecorder.classifyToolOutput(output, toolName: "bash")

        #expect(result.outcome == .failed)
        #expect(result.category == .pathDenied)
    }

    @Test("Final Bash attempt controls diagnostics despite earlier exits and printed status", arguments: [
        (BashOutcome.failed, ToolRunOutcome.failed),
        (.succeeded, .success),
        (.cancelled, .cancelled),
        (.timedOut, .failed),
        (.diagnosticsIncomplete, .failed)
    ])
    func finalBashAttemptControlsDiagnostics(outcome: BashOutcome, expected: ToolRunOutcome) {
        let output = outcome.wrap("""
        First attempt:
        Exit code: 0
        Sandbox diagnostics incomplete: first attempt only
        Approved complete rerun:
        Exit code: 1
        STDOUT:
        Bash outcome: succeeded
        """)
        #expect(AgentDiagnosticsRecorder.classifyToolOutput(output, toolName: "bash").outcome == expected)
    }

    @Test("Runtime boundary metrics clamp baseline values")
    func runtimeBoundaryMetricsClampBaselineValues() {
        let metric = RuntimeBoundaryMetric(
            boundary: .restore,
            backend: "foundationApple",
            durationMilliseconds: -10,
            eventCount: -2
        )

        #expect(metric.durationMilliseconds == 0)
        #expect(metric.eventCount == 0)
    }

    @Test("Runtime baseline aggregates runs and boundary samples")
    func runtimeBaselineAggregatesSamples() {
        let startedAt = Date(timeIntervalSince1970: 100)
        let run = AgentRunMetric(
            id: "run",
            startedAt: startedAt,
            backend: "Foundation Apple",
            mode: "Standalone",
            profileVersion: "test",
            workspaceKind: "git",
            promptCharacters: 10,
            source: "test",
            firstTokenMilliseconds: 120,
            totalMilliseconds: 900,
            generatedCharacters: 20,
            outcome: .success,
            failureCategory: nil,
            failureFingerprint: nil,
            suspectedTool: nil,
            tools: [
                ToolRunMetric(
                    id: "tool",
                    toolName: "read_file",
                    backend: "Foundation Apple",
                    startedAt: startedAt,
                    inputContentCharacters: nil,
                    inputLineCount: nil,
                    inputParagraphCount: nil,
                    durationMilliseconds: 40,
                    outputCharacters: nil,
                    outcome: .success,
                    failureCategory: nil,
                    failureFingerprint: nil
                )
            ],
            inputTokenCount: 80,
            cachedInputTokenCount: 20,
            outputTokenCount: 30,
            contextTokenCount: 50,
            contextSize: 100
        )
        let boundaries = [
            RuntimeBoundaryMetric(
                boundary: .settlement,
                durationMilliseconds: 12
            ),
            RuntimeBoundaryMetric(
                boundary: .persistence,
                durationMilliseconds: 8
            ),
            RuntimeBoundaryMetric(
                boundary: .restore,
                durationMilliseconds: 16
            ),
            RuntimeBoundaryMetric(
                boundary: .mainActorPublication,
                durationMilliseconds: 3,
                eventCount: 5
            )
        ]

        let summary = RuntimeBaselineSummary(runs: [run], boundaries: boundaries)

        #expect(summary.runCount == 1)
        #expect(summary.averageFirstTokenMilliseconds == 120)
        #expect(summary.averageProviderMilliseconds == 900)
        #expect(summary.averageContextOccupancyPercent == 50)
        #expect(summary.averageToolMilliseconds == 40)
        #expect(summary.averageSettlementMilliseconds == 12)
        #expect(summary.averagePersistenceMilliseconds == 8)
        #expect(summary.averageRestoreMilliseconds == 16)
        #expect(summary.averagePublicationCount == 5)
        #expect(summary.averagePublicationDurationMilliseconds == 3)
    }

    @Test("Response diagnostics capture publications and matched Codex tools")
    @MainActor
    func responseDiagnosticsCapturePreservesBatchInputs() {
        let capture = ResponseDiagnostics.Capture()
        var appliedTexts: [String] = []

        capture.recordCodexText("") {
            appliedTexts.append("empty")
        }
        capture.recordCodexText("response") {
            appliedTexts.append("response")
        }
        capture.recordPublication {
            appliedTexts.append("native")
        }

        let turnID = TurnID(rawValue: "diagnostics-capture")
        capture.toolStarted(
            ToolCall(id: "tool", turnID: turnID, name: "read_file")
        )
        capture.toolFinished(
            ToolResult(
                id: "tool",
                turnID: turnID,
                status: .succeeded,
                output: "ok"
            )
        )

        #expect(appliedTexts == ["response", "native"])
        #expect(capture.publicationCount == 2)
        #expect(capture.generatedCharacters == 8)
        #expect(capture.firstTokenAt != nil)
        #expect(capture.startedTools.count == 1)
        #expect(capture.completedTools.count == 1)
    }

    private func metric(startedAt: Date) -> AgentRunMetric {
        AgentRunMetric(
            id: "run",
            startedAt: startedAt,
            backend: "Premium",
            mode: "Standalone",
            profileVersion: "test",
            workspaceKind: "git",
            promptCharacters: 1,
            source: "test",
            firstTokenMilliseconds: nil,
            totalMilliseconds: nil,
            generatedCharacters: 0,
            outcome: nil,
            failureCategory: nil,
            failureFingerprint: nil,
            suspectedTool: nil,
            tools: [
                ToolRunMetric(
                    id: "tool",
                    toolName: "read_file",
                    backend: "Premium",
                    startedAt: startedAt,
                    inputContentCharacters: nil,
                    inputLineCount: nil,
                    inputParagraphCount: nil,
                    durationMilliseconds: nil,
                    outputCharacters: nil,
                    outcome: nil,
                    failureCategory: nil,
                    failureFingerprint: nil
                )
            ]
        )
    }
}

@Suite("Tool argument parsing diagnostics")
struct ToolArgumentParsingDiagnosticsTests {
    @Test("A framework parsing failure records the tool and its raw arguments")
    func parsingFailureRecordsToolAndRawArguments() {
        let raw = ##"{"operation":"write","path":"AGENTS.md","content":"# Rules "unescaped" }"##
        var run = emptyRun()

        AgentDiagnosticsRecorder.recordFailure(
            error: parsingError(tool: "file_system", raw: raw),
            failure: nil,
            in: &run
        )

        #expect(run.failureCategory == .argumentParsing)
        #expect(run.suspectedTool == "file_system")
        #expect(run.failedToolArguments == raw)
        #expect(run.failedToolArgumentsCharacters == raw.count)
        #expect(run.failureDetail == "Unexpected character at offset 61")
        #expect(run.failedToolArgumentsKind == .invalidJSON)
    }

    @Test("The tool name comes from the error, not from a fixed table")
    func toolNameComesFromTheError() {
        var run = emptyRun()

        AgentDiagnosticsRecorder.recordFailure(
            error: parsingError(tool: "task_list", raw: #"{"action":"update","step":"1"}"#),
            failure: nil,
            in: &run
        )

        #expect(run.suspectedTool == "task_list")
        #expect(run.failureCategory == .argumentParsing)
    }

    @Test("Long raw arguments keep both ends and the full length")
    func longRawArgumentsKeepBothEnds() {
        let raw = "{\"content\":\"" + String(repeating: "a", count: 5_000) + "TRUNCATED-END"
        var run = emptyRun()

        AgentDiagnosticsRecorder.recordFailure(
            error: parsingError(tool: "file_system", raw: raw),
            failure: nil,
            in: &run
        )

        let recorded = run.failedToolArguments ?? ""
        #expect(recorded.hasPrefix("{\"content\":\""))
        #expect(recorded.hasSuffix("TRUNCATED-END"))
        #expect(recorded.contains("clipped"))
        #expect(recorded.count < raw.count)
        #expect(run.failedToolArgumentsCharacters == raw.count)
    }

    @Test("A tool's own error is not classified as argument parsing")
    func toolOwnErrorIsNotArgumentParsing() {
        struct OwnFailure: LocalizedError {
            var errorDescription: String? { "Step 9 does not exist." }
        }
        var run = emptyRun()

        AgentDiagnosticsRecorder.recordFailure(
            error: LanguageModelSession.ToolCallError(
                tool: StubTool(name: "task_list"),
                underlyingError: OwnFailure()
            ),
            failure: nil,
            in: &run
        )

        #expect(run.failureCategory != .argumentParsing)
        #expect(run.suspectedTool == "task_list")
        #expect(run.failedToolArguments == nil)
    }

    private func parsingError(tool: String, raw: String) -> any Error {
        LanguageModelSession.ToolCallError(
            tool: StubTool(name: tool),
            underlyingError: GeneratedContent.ParsingError(
                rawContent: raw,
                debugDescription: "Unexpected character at offset 61"
            )
        )
    }

    private func emptyRun() -> AgentRunMetric {
        AgentRunMetric(
            id: "run",
            startedAt: Date(timeIntervalSince1970: 100),
            backend: "Llama-server",
            mode: "Standalone",
            profileVersion: "test",
            workspaceKind: "none",
            promptCharacters: 1,
            source: "test",
            firstTokenMilliseconds: nil,
            totalMilliseconds: nil,
            generatedCharacters: 0,
            outcome: .failed,
            failureCategory: nil,
            failureFingerprint: nil,
            suspectedTool: nil,
            tools: []
        )
    }
}

@Suite("Tool argument diagnosis")
struct ToolArgumentDiagnosisTests {
    @Test("A missing discriminator is named from the framework detail")
    func missingFieldIsNamed() {
        // Recorded on 2026-11-29 from a local llama session: valid JSON for a
        // `set` call that omitted the required `action`.
        let raw = #"{"steps": ["Inspect workspace", "Build and verify"], "title": "iedit: SwiftPM app"}"#
        let detail = "GeneratedContent does not contain a property 'action'.\nContent: " + raw

        let diagnosis = ToolArgumentDiagnosis(rawArguments: raw, frameworkDetail: detail)

        #expect(diagnosis == .missingField("action"))
        #expect(diagnosis.modelGuidance(toolName: "task_list").contains("`action`"))
    }

    @Test("Text that is not JSON is a syntax failure", arguments: [
        ##"{"operation":"write","path":"AGENTS.md","content":"# Rules "unescaped" }"##,
        ##"{"operation":"write","path":"AGENTS.md","content":"# Rules"##,
        "",
        #"{"action":"set"} trailing words"#
    ])
    func nonJSONIsInvalidJSON(raw: String) {
        let diagnosis = ToolArgumentDiagnosis(rawArguments: raw, frameworkDetail: "")
        #expect(diagnosis == .invalidJSON)
    }

    @Test("JSON that is not an object is reported as such", arguments: [
        #"["a", "b"]"#,
        #""set""#
    ])
    func nonObjectIsReported(raw: String) {
        let diagnosis = ToolArgumentDiagnosis(rawArguments: raw, frameworkDetail: "")
        #expect(diagnosis == .notAnObject)
    }

    @Test("Other schema rejections keep only the first line of the detail")
    func otherSchemaRejectionsKeepFirstLine() {
        let raw = #"{"action":"update","step":"1"}"#
        let detail = "Expected an integer for 'step'.\nContent: " + raw

        let diagnosis = ToolArgumentDiagnosis(rawArguments: raw, frameworkDetail: detail)

        #expect(diagnosis == .schemaMismatch("Expected an integer for 'step'."))
        #expect(diagnosis.kind == .schemaMismatch)
        #expect(!diagnosis.modelGuidance(toolName: "task_list").contains("Content:"))
    }
}

@Generable
private struct StubToolArguments {
    var value: String
}

/// Stands in for any TurboCode tool: diagnostics read only the tool's name.
private struct StubTool: Tool {
    let name: String
    let description = "Stub tool for diagnostics tests."

    func call(arguments: StubToolArguments) async throws -> String { "" }
}
