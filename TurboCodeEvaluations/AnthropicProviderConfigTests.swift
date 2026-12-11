import Foundation
import Testing
@testable import TurboCode

/// Covers the configuration half of the Anthropic provider: how a
/// `models.json` record decodes and where the key lives. The Keychain itself
/// is never touched here; tests must not write the user's credentials.
@MainActor
@Suite("Anthropic provider configuration")
struct AnthropicProviderConfigTests {
    @Test("A minimal Anthropic record decodes with hosted premium defaults")
    func minimalAnthropicRecordGetsHostedDefaults() throws {
        let json = """
        {"id": "anthropic", "name": "Claude", "url": "https://api.anthropic.com",
         "modelName": "example-model", "provider": "anthropic", "credential": "anthropic"}
        """
        let model = try JSONDecoder().decode(RemoteModelConfig.self, from: Data(json.utf8))

        #expect(model.provider == .anthropic)
        #expect(model.role == .premium)
        #expect(model.supportsGuidedGeneration == false)
        #expect(model.contextWindowTokens == 200_000)
        #expect(model.repositoryMap == .enhanced)
        #expect(model.credential == SettingsStore.anthropicCredentialAccount)
    }

    @Test("Explicit values in an Anthropic record win over the defaults")
    func explicitAnthropicValuesWin() throws {
        let json = """
        {"id": "anthropic", "name": "Claude", "url": "https://api.anthropic.com",
         "modelName": "example-model", "provider": "anthropic",
         "contextWindowTokens": 1000000, "role": "local"}
        """
        let model = try JSONDecoder().decode(RemoteModelConfig.self, from: Data(json.utf8))

        #expect(model.contextWindowTokens == 1_000_000)
        #expect(model.role == .local)
    }

    @Test("Existing DeepSeek and local records keep their previous defaults")
    func otherProvidersKeepTheirDefaults() throws {
        let deepseek = try JSONDecoder().decode(RemoteModelConfig.self, from: Data("""
        {"id": "deepseek", "name": "D", "url": "https://api.deepseek.com", "modelName": "m"}
        """.utf8))
        let local = try JSONDecoder().decode(RemoteModelConfig.self, from: Data("""
        {"id": "llama", "name": "L", "url": "http://127.0.0.1:8080/v1", "modelName": "m"}
        """.utf8))

        #expect(deepseek.provider == .deepseek)
        #expect(deepseek.role == .premium)
        #expect(deepseek.contextWindowTokens == 128_000)
        #expect(deepseek.supportsGuidedGeneration == false)
        #expect(local.provider == .openAICompatible)
        #expect(local.role == .local)
        #expect(local.contextWindowTokens == 32_768)
        #expect(local.supportsGuidedGeneration)
        #expect(local.repositoryMap == .compact)
    }

    @Test("The built-in Anthropic record uses Haiku with its Keychain account")
    func builtInAnthropicRecord() throws {
        let record = try #require(RemoteModelConfig.defaults.first { $0.provider == .anthropic })
        #expect(record.id == "anthropic")
        #expect(record.modelName == "claude-haiku-5-5")
        #expect(record.reasoningTransport == .anthropicThinking)
        #expect(record.credential == SettingsStore.anthropicCredentialAccount)
    }

    @Test("A record without a transport decodes to Anthropic thinking")
    func anthropicTransportDefault() throws {
        let json = """
        {"id": "anthropic", "name": "Claude", "url": "https://api.anthropic.com",
         "modelName": "example-model", "provider": "anthropic"}
        """
        let model = try JSONDecoder().decode(RemoteModelConfig.self, from: Data(json.utf8))
        #expect(model.reasoningTransport == .anthropicThinking)
    }

    @Test("The Providers pane is found by searching for Anthropic")
    func providersPaneMatchesAnthropic() {
        #expect(SettingsSection.providers.searchKeywords.contains("Anthropic"))
    }

    @Test("An Anthropic entry always keeps complete history, whatever transport it stores")
    func anthropicTransportIsNotConfigurable() throws {
        let json = #"{"id":"anthropic","name":"Claude","url":"https://api.anthropic.com","modelName":"m","provider":"anthropic","reasoningTransport":"contextOptions"}"#
        let record = try JSONDecoder().decode(RemoteModelConfig.self, from: Data(json.utf8))
        #expect(record.reasoningTransport == .anthropicThinking)
        #expect(!ModelHistoryPolicy.dropsCompletedToolCalls(
            backend: .premium, reasoningTransport: record.reasoningTransport
        ))
    }
}
