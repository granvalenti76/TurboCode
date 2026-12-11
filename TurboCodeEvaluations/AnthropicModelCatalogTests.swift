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

        let updated = try config.updateRemoteModelName("example-a", displayName: "Example A", for: "anthropic")
        let reloaded = try config.loadRemoteModels()

        #expect(updated == reloaded)
        let saved = try #require(reloaded.first { $0.id == "anthropic" })
        #expect(saved.modelName == "example-a")
        #expect(saved.name == "Example A")
        #expect(saved.contextWindowTokens == 300_000)
        #expect(reloaded.first { $0.id == "llama" } == RemoteModelConfig.fallbackLlama)
    }
}

private actor RequestRecorder {
    private(set) var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
}
