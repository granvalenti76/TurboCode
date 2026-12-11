import Foundation
import FoundationModels
import Testing
@testable import TurboCode

/// The Messages API half of the Anthropic provider: request shape, transcript
/// conversion and stream parsing. Nothing here reaches the network.
@Suite("Anthropic Messages client")
struct AnthropicMessagesClientTests {
    private static func text(_ value: String) -> Transcript.Segment {
        .text(Transcript.TextSegment(content: value))
    }

    private static func isAdaptiveDroppingStaleBlocks(_ value: Any?) -> Bool {
        guard let thinking = value as? [String: Any] else { return false }
        return thinking["type"] as? String == "adaptive"
            && thinking["display"] as? String == "summarized"
            && (thinking["block_binding"] as? [String: String]) == ["prefix_mismatch_behavior": "drop_block"]
    }

    private static func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("The request carries adaptive thinking, caching and no sampling values")
    func requestShape() throws {
        let tool = Transcript.ToolDefinition(
            name: "read_file",
            description: "Reads a file",
            parameters: ReadFileArguments.generationSchema
        )
        let body = try Self.json(AnthropicMessagesRequest.body(
            model: "example-model",
            maxTokens: 64_000,
            entries: [
                .instructions(Transcript.Instructions(segments: [Self.text("Be brief.")], toolDefinitions: [])),
                .prompt(Transcript.Prompt(segments: [Self.text("Hi")])),
            ],
            tools: [tool],
            toolChoice: AnthropicMessagesRequest.toolChoice(for: .required)
        ))

        #expect(body["model"] as? String == "example-model")
        #expect(body["max_tokens"] as? Int == 64_000)
        #expect(body["stream"] as? Bool == true)
        #expect(body["temperature"] == nil)
        #expect(body["top_p"] == nil)
        #expect(Self.isAdaptiveDroppingStaleBlocks(body["thinking"]))
        #expect(body["cache_control"] as? [String: String] == ["type": "ephemeral"])
        #expect((body["system"] as? [[String: String]])?.first?["text"] == "Be brief.")
        // A required call goes out as `auto`: forced tool use is a 400.
        #expect(body["tool_choice"] as? [String: String] == ["type": "auto"])
        let tools = try #require(body["tools"] as? [[String: Any]])
        let schema = try #require(tools.first?["input_schema"] as? [String: Any])
        #expect(tools.first?["name"] as? String == "read_file")
        #expect(schema["type"] as? String == "object")
    }

    @Test("An effort choice is sent as output_config with adaptive thinking")
    func effortIsSent() throws {
        let body = try Self.json(AnthropicMessagesRequest.body(
            model: "m", maxTokens: 1_000,
            entries: [.prompt(Transcript.Prompt(segments: [Self.text("Hi")]))],
            tools: [], toolChoice: .auto, reasoning: .effort("xhigh")
        ))
        #expect(body["output_config"] as? [String: String] == ["effort": "xhigh"])
        #expect(Self.isAdaptiveDroppingStaleBlocks(body["thinking"]))
    }

    @Test("Off is sent in the model's own shape and without an effort")
    func offShapes() throws {
        for (mode, type) in [(RemoteThinkingOffMode.disabled, "disabled"), (.betweenTools, "between_tools")] {
            let body = try Self.json(AnthropicMessagesRequest.body(
                model: "m", maxTokens: 1_000,
                entries: [.prompt(Transcript.Prompt(segments: [Self.text("Hi")]))],
                tools: [], toolChoice: .auto, reasoning: .off(mode)
            ))
            #expect(body["thinking"] as? [String: String] == ["type": type])
            #expect(body["output_config"] == nil)
        }
    }

    @Test("Directives map to effort, off, or the model default")
    func directiveMapping() {
        #expect(AnthropicReasoning(directive: .effortLevel("low"), offMode: .disabled) == .effort("low"))
        #expect(AnthropicReasoning(directive: .disabled, offMode: .betweenTools) == .off(.betweenTools))
        #expect(AnthropicReasoning(directive: .effortLevel("none"), offMode: .disabled) == .off(.disabled))
        // A model that cannot turn thinking off ignores a shared Off preference.
        #expect(AnthropicReasoning(directive: .disabled, offMode: .unavailable) == .modelDefault)
        #expect(AnthropicReasoning(directive: .disabled, offMode: nil) == .modelDefault)
        #expect(AnthropicReasoning(directive: .tokenBudget(512), offMode: .disabled) == .modelDefault)
        #expect(AnthropicReasoning(directive: nil, offMode: .disabled) == .modelDefault)
    }

    @Test("Disallowed tool calling maps to tool_choice none")
    func disallowedToolChoice() {
        #expect(AnthropicMessagesRequest.toolChoice(for: .disallowed) == .none)
        #expect(AnthropicMessagesRequest.toolChoice(for: nil) == .auto)
    }

    @Test("A tool turn replays signed thinking and groups results before the next prompt")
    func toolTurnConversion() throws {
        let call = Transcript.ToolCall(
            id: "toolu_1",
            toolName: "read_file",
            arguments: GeneratedContent(properties: ["path": "README.md"])
        )
        let entries: [Transcript.Entry] = [
            .prompt(Transcript.Prompt(segments: [Self.text("Read it")])),
            .reasoning(Transcript.Reasoning(segments: [Self.text("Need the file.")], signature: Data("sig-1".utf8))),
            .response(Transcript.Response(assetIDs: [], segments: [Self.text("Reading.")])),
            .toolCalls(Transcript.ToolCalls([call])),
            .prompt(Transcript.Prompt(segments: [Self.text("Also check the date")])),
            .toolOutput(Transcript.ToolOutput(id: call.id, toolName: call.toolName, segments: [Self.text("Contents")])),
            .reasoning(Transcript.Reasoning(segments: [Self.text("Unsigned, from another model")])),
            .response(Transcript.Response(assetIDs: [], segments: [Self.text("Done")])),
        ]

        let messages = try AnthropicMessagesRequest.conversation(from: entries).messages

        #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "user", "assistant"])
        let assistant = try #require(messages[1]["content"] as? [[String: Any]])
        #expect(assistant.map { $0["type"] as? String } == ["thinking", "text", "tool_use"])
        #expect(assistant[0]["signature"] as? String == "sig-1")
        #expect(assistant[0]["thinking"] as? String == "Need the file.")
        #expect((assistant[2]["input"] as? [String: String]) == ["path": "README.md"])

        let results = try #require(messages[2]["content"] as? [[String: Any]])
        #expect(results.map { $0["type"] as? String } == ["tool_result", "text"])
        #expect(results[0]["tool_use_id"] as? String == "toolu_1")

        // Reasoning without a signature cannot be verified and is left out.
        let final = try #require(messages[3]["content"] as? [[String: Any]])
        #expect(final.map { $0["type"] as? String } == ["text"])
    }

    @Test("Redacted thinking is replayed with its encrypted data")
    func redactedThinkingRoundTrip() throws {
        let reasoning = Transcript.Reasoning(
            segments: [],
            signature: Data((AnthropicMessagesRequest.redactedMarker + "opaque").utf8)
        )
        let block = try #require(AnthropicMessagesRequest.thinkingBlock(reasoning))
        #expect(block["type"] as? String == "redacted_thinking")
        #expect(block["data"] as? String == "opaque")
    }

    @Test("A stream becomes reasoning, signature, text, arguments and usage")
    func streamParsing() throws {
        let lines = [
            #"event: message_start"#,
            #"data: {"type":"message_start","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":90,"cache_creation_input_tokens":0,"output_tokens":1}}}"#,
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Plan."}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig-1"}}"#,
            #"data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hi"}}"#,
            #"data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}"#,
            #"data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"path\":"}}"#,
            #"data: {"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"\"a\"}"}}"#,
            #"data: {"type":"content_block_stop","index":2}"#,
            #"data: {"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"toolu_2","name":"list","input":{}}}"#,
            #"data: {"type":"content_block_stop","index":3}"#,
            #"data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":42}}"#,
            #"data: {"type":"message_stop"}"#,
        ]
        var parser = AnthropicStreamParser()
        let events = try lines.flatMap { try parser.consume(line: $0) }

        #expect(events == [
            .reasoningText(block: 0, text: "Plan."),
            .reasoningSignature(block: 0, signature: "sig-1"),
            .text(block: 1, text: "Hi"),
            .toolArguments(block: 2, id: "toolu_1", name: "read_file", delta: #"{"path":"#),
            .toolArguments(block: 2, id: "toolu_1", name: "read_file", delta: #""a"}"#),
            // A call without parameters still gets a valid empty object.
            .toolArguments(block: 3, id: "toolu_2", name: "list", delta: "{}"),
            .usage(input: 100, cachedInput: 90, output: 42),
        ])
        #expect(parser.terminalError == nil)
    }

    @Test("The cache log splits input by billing and hashes only the stable prefix")
    func cacheLogRecord() throws {
        var parser = AnthropicStreamParser()
        _ = try parser.consume(line: #"data: {"type":"message_start","message":{"usage":{"input_tokens":12,"cache_read_input_tokens":900,"cache_creation_input_tokens":40,"output_tokens":1}}}"#)
        _ = try parser.consume(line: #"data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"n","input":{}}}"#)
        _ = try parser.consume(line: #"data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":30}}"#)

        let record = AnthropicCacheUsageLog.record(model: "m", prefixDigest: "abc", parser: parser)
        #expect(record["inputTokens"] as? Int == 12)
        #expect(record["cacheReadTokens"] as? Int == 900)
        #expect(record["cacheCreationTokens"] as? Int == 40)
        #expect(record["outputTokens"] as? Int == 30)
        #expect(record["toolCallCount"] as? Int == 1)
        #expect(record["stopReason"] as? String == "tool_use")

        // The digest ignores the conversation, so appending turns keeps it.
        func body(_ prompt: String) throws -> Data {
            try AnthropicMessagesRequest.body(
                model: "m", maxTokens: 1,
                entries: [
                    .instructions(Transcript.Instructions(segments: [Self.text("Rules")], toolDefinitions: [])),
                    .prompt(Transcript.Prompt(segments: [Self.text(prompt)])),
                ],
                tools: [], toolChoice: .auto
            )
        }
        let first = AnthropicCacheUsageLog.prefixDigest(ofBody: try body("one"))
        #expect(first.count == 12)
        #expect(first == AnthropicCacheUsageLog.prefixDigest(ofBody: try body("two")))
    }

    @Test("Tool output JSON is the same bytes live and after a restore")
    func structuredOutputIsCanonical() throws {
        let live = try GeneratedContent(json: #"{"text":"ok","receiptToken":"r/1"}"#)
        let restored = try GeneratedContent(json: #"{"receiptToken":"r/1","text":"ok"}"#)
        #expect(AnthropicMessagesRequest.canonicalJSON(live) == #"{"receiptToken":"r/1","text":"ok"}"#)
        #expect(AnthropicMessagesRequest.canonicalJSON(live) == AnthropicMessagesRequest.canonicalJSON(restored))
    }

    @Test("Dropped thinking blocks are counted for the cache log")
    func droppedThinkingIsCounted() throws {
        var parser = AnthropicStreamParser()
        _ = try parser.consume(line: #"data: {"type":"message_start","message":{"usage":{"input_tokens":1},"input_transformations":[{"type":"thinking_dropped","reason":"prefix_binding_mismatch"},{"type":"thinking_dropped","reason":"prefix_binding_mismatch"},{"type":"future_kind"}]}}"#)
        #expect(parser.droppedThinkingBlocks == 2)
        let record = AnthropicCacheUsageLog.record(model: "m", prefixDigest: "", parser: parser)
        #expect(record["droppedThinkingBlocks"] as? Int == 2)
    }

    @Test("Refusals and error events end the turn with a readable error")
    func terminalStops() throws {
        var refusal = AnthropicStreamParser()
        _ = try refusal.consume(line: #"data: {"type":"message_delta","delta":{"stop_reason":"refusal"}}"#)
        #expect(refusal.terminalError == .refusal)

        var overloaded = AnthropicStreamParser()
        _ = try overloaded.consume(line: #"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
        #expect(overloaded.terminalError == .streamError("Overloaded"))
    }

    @Test("A stored transcript keeps the thinking signature across a restart")
    func signatureSurvivesTranscriptCoding() throws {
        let transcript = Transcript(entries: [
            .reasoning(Transcript.Reasoning(segments: [Self.text("Plan.")], signature: Data("sig-1".utf8))),
        ])
        let restored = try JSONDecoder().decode(Transcript.self, from: JSONEncoder().encode(transcript))

        guard case .reasoning(let reasoning)? = Array(restored).first else {
            Issue.record("The reasoning entry did not survive coding")
            return
        }
        #expect(reasoning.signature == Data("sig-1".utf8))
    }

    @Test("Anthropic sessions keep completed tool exchanges")
    func anthropicKeepsCompleteHistory() {
        #expect(!ModelHistoryPolicy.dropsCompletedToolCalls(
            backend: .premium,
            reasoningTransport: .anthropicThinking
        ))
    }
}

@Generable
private struct ReadFileArguments {
    @Guide(description: "Path to read")
    var path: String
}
