import Foundation
import Testing
@testable import TurboCode

/// The catalog half of the Anthropic provider. Every request goes through a
/// fake transport, and writes go to a temporary folder, never `~/.turbocode`.
@MainActor
@Suite("Anthropic model catalog")
struct AnthropicModelCatalogTests {
    nonisolated private static let modelJSON = """
    {"id": "example-a", "display_name": "Example A", "max_input_tokens": 1000000,
     "max_tokens": 128000, "type": "model",
     "capabilities": {
       "image_input": {"supported": true},
       "thinking": {"supported": true, "types": {"enabled": {"supported": false},
                                                 "adaptive": {"supported": true}}},
       "effort": {"supported": true, "max": {"supported": true}, "low": {"supported": true},
                  "xhigh": {"supported": false}, "high": {"supported": true},
                  "medium": {"supported": true}, "ultra": {"supported": true}},
       "context_management": {"compact_20260112": {"supported": true}}
     }}
    """

    @Test("Capabilities decode into ordered effort levels and feature flags")
    func capabilitiesDecode() throws {
        let model = try JSONDecoder().decode(
            AnthropicModelDescriptor.self,
            from: Data(Self.modelJSON.utf8)
        )

        #expect(model.displayName == "Example A")
        #expect(model.maxInputTokens == 1_000_000)
        #expect(model.maxOutputTokens == 128_000)
        #expect(model.effortLevels == ["low", "medium", "high", "max", "ultra"])
        #expect(model.supportsAdaptiveThinking)
        #expect(model.supportsImageInput)
    }

    @Test("Catalog capabilities become the record's reasoning contract")
    func reasoningContractFromCapabilities() throws {
        let model = try JSONDecoder().decode(AnthropicModelDescriptor.self, from: Data(Self.modelJSON.utf8))
        #expect(model.thinkingTypes == ["adaptive"])

        let configuration = model.reasoningConfiguration
        #expect(configuration.mode == .requestEffortLevel)
        #expect(configuration.declaredServerLevels == ["low", "medium", "high", "max", "ultra"])
        // Neither off type is reported, so Off stays hidden.
        #expect(configuration.thinkingOffMode == .unavailable)
        #expect(!configuration.offersThinkingOff)
        #expect(throws: Never.self) { try configuration.validated() }

        let disabling = AnthropicModelDescriptor(
            id: "d", displayName: "D", effortLevels: ["low", "high"], thinkingTypes: ["adaptive", "disabled"]
        )
        #expect(disabling.reasoningConfiguration.thinkingOffMode == .disabled)
        let betweenTools = AnthropicModelDescriptor(
            id: "b", displayName: "B", effortLevels: ["low"], thinkingTypes: ["adaptive", "between_tools"]
        )
        #expect(betweenTools.reasoningConfiguration.thinkingOffMode == .betweenTools)
        let noEffort = AnthropicModelDescriptor(id: "n", displayName: "N")
        #expect(noEffort.reasoningConfiguration.mode == .serverManaged)
    }

    @Test("The off mode survives models.json and shared levels keep product names")
    func offModePersistsAndLevelsReadWell() throws {
        let configuration = RemoteReasoningConfiguration(
            mode: .requestEffortLevel, serverEffortLevels: ["low", "xhigh"], thinkingOffMode: .betweenTools
        )
        let restored = try JSONDecoder().decode(
            RemoteReasoningConfiguration.self, from: JSONEncoder().encode(configuration)
        )
        #expect(restored.thinkingOffMode == .betweenTools)
        #expect(ComposerProfileMenu.displayName(forServerLevel: "xhigh") == "X-High")
        #expect(ComposerProfileMenu.displayName(forServerLevel: "max") == "Max")
    }

    @Test("A model without capabilities decodes as supporting nothing")
    func missingCapabilitiesReadAsUnsupported() throws {
        let model = try JSONDecoder().decode(
            AnthropicModelDescriptor.self,
            from: Data(#"{"id": "bare"}"#.utf8)
        )

        #expect(model.displayName == "bare")
        #expect(model.effortLevels.isEmpty)
        #expect(!model.supportsAdaptiveThinking)
    }

    @Test("Endpoints resolve with or without a trailing /v1")
    func endpointResolution() {
        #expect(AnthropicAPI.endpoint("models", baseURL: "https://api.anthropic.com")?.absoluteString
            == "https://api.anthropic.com/v1/models")
        #expect(AnthropicAPI.endpoint("models", baseURL: "https://api.anthropic.com/v1/")?.absoluteString
            == "https://api.anthropic.com/v1/models")
    }

    @Test("Every page is fetched with the key and version headers")
    func pagesAreFollowed() async throws {
        let recorder = RequestRecorder()
        let client = AnthropicModelCatalogClient(baseURL: "https://api.anthropic.com", apiKey: "test-key") { request in
            await recorder.record(request)
            let isSecondPage = request.url?.query?.contains("after_id=example-a") == true
            let body = isSecondPage
                ? #"{"data": [{"id": "example-b"}], "has_more": false, "last_id": "example-b"}"#
                : #"{"data": [\#(Self.modelJSON)], "has_more": true, "last_id": "example-a"}"#
            return (Data(body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!)
        }

        let models = try await client.fetchModels()
        let requests = await recorder.requests

        #expect(models.map(\.id) == ["example-a", "example-b"])
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "x-api-key") == "test-key" })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "anthropic-version") == AnthropicAPI.version })
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
    }

    @Test("A rejected key surfaces as a readable error")
    func rejectedKeyIsReported() async {
        let client = AnthropicModelCatalogClient(baseURL: "https://api.anthropic.com", apiKey: "bad") { request in
            let body = #"{"type": "error", "error": {"type": "authentication_error", "message": "invalid x-api-key"}}"#
            return (Data(body.utf8), HTTPURLResponse(
                url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil
            )!)
        }

        await #expect(throws: AnthropicCatalogError.http(status: 401, message: "invalid x-api-key")) {
            try await client.fetchModels()
        }
    }

    @Test("Choosing a model rewrites only the record's model and name")
    func choosingAModelRewritesTheRecord() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnthropicCatalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = TurboCodeConfig(rootURL: root)
        let record = RemoteModelConfig(
            id: "anthropic", name: "Old", url: "https://api.anthropic.com",
            modelName: "old-model", temperature: 0.6, provider: .anthropic,
            role: .premium, contextWindowTokens: 300_000, credential: "anthropic"
        )
        try config.saveRemoteModels([RemoteModelConfig.fallbackLlama, record])

        let reasoning = RemoteReasoningConfiguration(
            mode: .requestEffortLevel, serverEffortLevels: ["low", "high"], thinkingOffMode: .disabled
        )
        let updated = try config.updateRemoteModelName(
            "example-a", displayName: "Example A", reasoningConfiguration: reasoning, for: "anthropic"
        )
        let reloaded = try config.loadRemoteModels()

        #expect(updated == reloaded)
        let saved = try #require(reloaded.first { $0.id == "anthropic" })
        #expect(saved.modelName == "example-a")
        #expect(saved.name == "Example A")
        #expect(saved.contextWindowTokens == 300_000)
        #expect(saved.reasoningConfiguration.declaredServerLevels == ["low", "high"])
        #expect(saved.reasoningConfiguration.thinkingOffMode == .disabled)
        // Budgets for other modes are not reset by the model's contract.
        #expect(saved.reasoningConfiguration.highTokenBudget == record.reasoningConfiguration.highTokenBudget)
        #expect(reloaded.first { $0.id == "llama" } == RemoteModelConfig.fallbackLlama)
    }

    @Test("Choosing a context window rewrites only the record's window")
    func choosingAContextWindowRewritesTheRecord() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnthropicWindow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = TurboCodeConfig(rootURL: root)
        let record = RemoteModelConfig(
            id: "anthropic", name: "Example", url: "https://api.anthropic.com",
            modelName: "example-a", temperature: 0.6, provider: .anthropic,
            role: .premium, contextWindowTokens: 200_000, credential: "anthropic"
        )
        try config.saveRemoteModels([RemoteModelConfig.fallbackLlama, record])
        // Decoding normalizes some fields, so compare against the saved form.
        let saved = try #require(try config.loadRemoteModels().first { $0.id == "anthropic" })

        let updated = try config.updateRemoteContextWindow(100_000, for: "anthropic")
        let reloaded = try config.loadRemoteModels()

        #expect(updated == reloaded)
        var expected = saved
        expected.contextWindowTokens = 100_000
        #expect(reloaded.first { $0.id == "anthropic" } == expected)
        #expect(reloaded.first { $0.id == "llama" } == RemoteModelConfig.fallbackLlama)
        #expect(throws: (any Error).self) {
            try config.updateRemoteContextWindow(0, for: "anthropic")
        }
    }

    @Test("Window choices stop at the model's limit and keep the saved value")
    func windowChoicesFollowTheModel() {
        #expect(SettingsStore.anthropicContextWindowChoices(current: 100_000, maxInputTokens: nil)
            == [50_000, 100_000, 150_000, 200_000])
        #expect(SettingsStore.anthropicContextWindowChoices(current: 100_000, maxInputTokens: 120_000)
            == [50_000, 100_000])
        #expect(SettingsStore.anthropicContextWindowChoices(current: 300_000, maxInputTokens: nil)
            == [50_000, 100_000, 150_000, 200_000, 300_000])
    }
}

private actor RequestRecorder {
    private(set) var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
}
